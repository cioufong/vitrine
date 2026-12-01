import XCTest
@testable import VitrineAgentProtocol
@testable import VitrineAgentHost
import VitrineCore

/// The control-socket ops (`exec`, `pushFile`, `pullFile`) as the VM's owner answers them.
@MainActor
final class AgentRemoteControlTests: XCTestCase {
    var tmp: URL!
    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    func testExecOpRoundTrips() async throws {
        let g = ScriptedGuest(capabilities: ["exec"])
        g.onMessage = { m in
            if case .execRequest(let r) = m {
                XCTAssertEqual(r.timeoutSeconds, 42)
                g.send(.execResult(ExecResult(id: r.id, exitCode: 1, stdout: Data("out\u{1}".utf8), stderr: Data([0xFF]),
                                              stdoutTruncated: true, stderrTruncated: false, timedOut: false, error: nil)))
            }
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .exec, command: "x", timeout: 42), ops: AgentRemoteOps(session: g.session))
        XCTAssertTrue(r.ok); XCTAssertEqual(r.exitCode, 1); XCTAssertEqual(r.stdout, "out\u{1}"); XCTAssertEqual(r.stderr, "\u{FFFD}")
        XCTAssertEqual(r.stdoutTruncated, true); XCTAssertEqual(r.stderrTruncated, false); XCTAssertEqual(r.via, "agent")
        XCTAssertNil(r.agentUnavailable)
    }

    func testGuestTimeoutIsAResultNotAnError() async throws {
        let g = ScriptedGuest(capabilities: ["exec"])
        g.onMessage = { m in
            if case .execRequest(let r) = m {
                g.send(.execResult(ExecResult(id: r.id, exitCode: nil, stdout: Data(), stderr: Data(),
                                              stdoutTruncated: false, stderrTruncated: false, timedOut: true, error: nil)))
            }
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .exec, command: "x", timeout: 1), ops: AgentRemoteOps(session: g.session))
        XCTAssertTrue(r.ok); XCTAssertEqual(r.timedOut, true); XCTAssertNil(r.exitCode)
    }

    func testRemoteOpsWithoutAgentAreUnavailable() async throws {
        for op in [VMControl.Request.Op.exec, .pushFile, .pullFile] {
            let req = VMControl.Request(op: op, command: "x", localPath: tmp.path, guestPath: "/x")
            let r = await AgentRemoteControl.handle(req, ops: nil)
            XCTAssertFalse(r.ok); XCTAssertEqual(r.agentUnavailable, true, "\(op)")
        }
        let g = ScriptedGuest(capabilities: ["coherence"])
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .exec, command: "x"), ops: AgentRemoteOps(session: g.session))
        XCTAssertFalse(r.ok); XCTAssertEqual(r.agentUnavailable, true)
    }

    func testGuestFailureIsNotUnavailable() async throws {
        let g = ScriptedGuest(capabilities: ["exec", "fileCopy"])
        g.onMessage = { m in
            if case .filePull(let p) = m { g.send(.fileResult(FileResult(id: p.id, ok: false, error: "no such file"))) }
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .pullFile, localPath: tmp.path, guestPath: "/nope"),
                                                ops: AgentRemoteOps(session: g.session))
        XCTAssertFalse(r.ok); XCTAssertNil(r.agentUnavailable); XCTAssertEqual(r.error, "no such file")
    }

    func testMissingArgumentsAreRefused() async throws {
        let g = ScriptedGuest(capabilities: ["exec", "fileCopy"])
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        for req in [VMControl.Request(op: .exec), VMControl.Request(op: .pushFile, guestPath: "/x"), VMControl.Request(op: .pullFile, localPath: tmp.path)] {
            let r = await AgentRemoteControl.handle(req, ops: ops)
            XCTAssertFalse(r.ok); XCTAssertNil(r.agentUnavailable)
        }
        XCTAssertEqual(g.received, [])
    }

    func testPullOpWritesIntoGivenFolder() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        g.onMessage = { m in
            if case .filePull(let p) = m {
                g.send(.fileHeader(FileHeader(id: p.id, name: "hosts", kind: .file, size: 2, mode: 0o644)))
                g.send(.fileChunk(FileChunk(id: p.id, seq: 0, last: true, data: Data("ok".utf8))))
            }
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .pullFile, localPath: tmp.path, guestPath: "/etc/hosts"),
                                                ops: AgentRemoteOps(session: g.session))
        XCTAssertTrue(r.ok, r.error ?? "")
        XCTAssertEqual(r.paths, [tmp.appendingPathComponent("hosts").path]); XCTAssertEqual(r.via, "agent")
        XCTAssertEqual(try String(contentsOf: tmp.appendingPathComponent("hosts"), encoding: .utf8), "ok")
    }

    func testPushOp() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        g.onMessage = { m in
            if case .fileChunk(let c) = m, c.last { g.send(.fileResult(FileResult(id: c.id, ok: true, error: nil, skipped: ["d/l"]))) }
        }
        try await g.waitReady()
        let src = tmp.appendingPathComponent("a.txt"); try Data("hi".utf8).write(to: src)
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .pushFile, localPath: src.path, guestPath: "~/"),
                                                ops: AgentRemoteOps(session: g.session))
        XCTAssertTrue(r.ok, r.error ?? ""); XCTAssertEqual(r.via, "agent")
        XCTAssertEqual(r.skipped, ["d/l"], "links the guest left out are reported")
    }

    func testPullOpReportsSkippedLinks() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        let tarData = TarFixture.archive([.init(name: "venv/", type: "5"),
                                          .init(name: "venv/python3", type: "2", link: "/usr/bin/python3")])
        g.onMessage = { m in
            if case .filePull(let p) = m {
                g.send(.fileHeader(FileHeader(id: p.id, name: "venv", kind: .tar, size: -1, mode: nil)))
                g.send(.fileChunk(FileChunk(id: p.id, seq: 0, last: true, data: tarData)))
            }
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .pullFile, localPath: tmp.path, guestPath: "~/venv"),
                                                ops: AgentRemoteOps(session: g.session))
        XCTAssertTrue(r.ok, r.error ?? "")
        XCTAssertEqual(r.skipped, ["venv/python3"])
    }
}
