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

    // MARK: Jobs

    func testJobReadAnswersWithWholeCharacters() async throws {
        let g = ScriptedGuest(capabilities: ["jobs"])
        g.onMessage = { m in
            guard case .jobRequest(let r) = m else { return }
            XCTAssertEqual(r.action, "read"); XCTAssertEqual(r.job, "0a1b2c3d"); XCTAssertEqual(r.waitSeconds, 50)
            XCTAssertEqual(r.maxBytes, AgentRemoteOps.maxJobRead)
            // The last byte of a character before "ab", and the first two of one after it.
            g.send(.jobResult(JobResult(id: r.id, jobs: [JobInfo(job: "0a1b2c3d", command: "make", state: "running", started: 100)],
                                        offset: 10, output: Data([0x80, 0x61, 0x62, 0xE4, 0xB8]), outputSize: 15)))
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(VMControl.Request(op: .job, job: .init(action: .read, id: "0a1b2c3d", wait: 500)),
                                                ops: AgentRemoteOps(session: g.session))
        XCTAssertTrue(r.ok, r.error ?? "")
        XCTAssertEqual(r.job?.output, "ab"); XCTAssertEqual(r.job?.offset, 11); XCTAssertEqual(r.job?.nextOffset, 13)
        XCTAssertEqual(r.job?.jobs.first?.started, Date(timeIntervalSince1970: 100))
    }

    func testTerminalsNeedAnAgentThatHasThem() async throws {
        let calls: [VMControl.JobCall] = [.init(action: .start, id: "0a1b2c3d", terminal: true, cols: 80, rows: 24),
                                          .init(action: .write, id: "0a1b2c3d", input: Data("x".utf8)),
                                          .init(action: .read, id: "0a1b2c3d", offset: 3, wait: 1, waitForOutput: true)]
        for call in calls {
            for capable in [false, true] {
                let g = ScriptedGuest(capabilities: capable ? ["jobs", "terminals"] : ["jobs"])
                g.onMessage = { m in
                    guard case .jobRequest(let r) = m else { return }
                    XCTAssertEqual(r.terminal, call.terminal); XCTAssertEqual(r.cols, call.cols); XCTAssertEqual(r.input, call.input)
                    XCTAssertEqual(r.waitForOutput, call.waitForOutput)
                    let job = JobInfo(job: "0a1b2c3d", command: "", state: "running", started: 1, terminal: true)
                    g.send(.jobResult(JobResult(id: r.id, jobs: [job], offset: 3, outputSize: 3, terminalState: Data("\u{1B}=".utf8))))
                }
                try await g.waitReady()
                let r = await AgentRemoteControl.handle(VMControl.Request(op: .job, job: call), ops: AgentRemoteOps(session: g.session))
                XCTAssertEqual(r.ok, capable, "\(call.action)")
                if capable { XCTAssertEqual(r.job?.jobs.first?.terminal, true) } else { XCTAssertEqual(r.agentUnavailable, true) }
                if capable, call.action == .read { XCTAssertEqual(r.job?.terminalState, "\u{1B}=") }
            }
        }
    }

    func testImpossibleJobAnswersAreRefused() async throws {
        let read = VMControl.Request(op: .job, job: .init(action: .read, id: "0a1b2c3d"))
        for (offset, size) in [(Int64.max, Int64.max), (-1, 5), (Int64.min, 0), (4, 5), (0, -1)] {
            let g = ScriptedGuest(capabilities: ["jobs"])
            g.onMessage = { m in
                if case .jobRequest(let r) = m { g.send(.jobResult(JobResult(id: r.id, offset: offset, output: Data("ab".utf8), outputSize: size))) }
            }
            try await g.waitReady()
            let r = await AgentRemoteControl.handle(read, ops: AgentRemoteOps(session: g.session))
            XCTAssertFalse(r.ok, "\(offset) of \(size)")
        }
        let g = ScriptedGuest(capabilities: ["jobs"])
        g.onMessage = { m in
            guard case .jobRequest(let r) = m else { return }
            g.send(.jobResult(JobResult(id: r.id, jobs: [JobInfo(job: "x", command: "", state: "ended", started: .min, ended: .max)])))
        }
        try await g.waitReady()
        let r = await AgentRemoteControl.handle(read, ops: AgentRemoteOps(session: g.session))
        let job = try XCTUnwrap(r.job?.jobs.first)
        XCTAssertNotNil(Int(exactly: job.ended!.timeIntervalSince(job.started).rounded()))
    }

    func testWholeCharacters() {
        func cut(_ b: [UInt8], _ middle: Bool = false, _ more: Bool = true) -> [Int] {
            let r = AgentRemoteControl.wholeCharacters(Data(b), fromMiddle: middle, more: more)
            return [r.start, r.end]
        }
        XCTAssertEqual(cut([]), [0, 0])
        XCTAssertEqual(cut(Array("中文".utf8)), [0, 6])
        XCTAssertEqual(cut(Array("中文".utf8.dropLast())), [0, 3])
        XCTAssertEqual(cut(Array("中文".utf8.dropLast()), false, false), [0, 5], "nothing follows: shown as it is")
        XCTAssertEqual(cut(Array("中文".utf8.dropFirst()), true), [2, 5])
        XCTAssertEqual(cut(Array("a😀".utf8.dropLast())), [0, 1])
        XCTAssertEqual(cut([0x80, 0x80, 0x80, 0x80, 0x80]), [0, 5], "not UTF-8: a read must get on")
        XCTAssertEqual(cut([0xFF, 0xFF]).last, 1)
    }

    func testJobFailures() async throws {
        let start = VMControl.Request(op: .job, job: .init(action: .start, id: "0a1b2c3d", command: "make"))
        var r = await AgentRemoteControl.handle(start, ops: nil)
        XCTAssertEqual(r.agentUnavailable, true)
        let old = ScriptedGuest(capabilities: ["exec"])
        try await old.waitReady()
        r = await AgentRemoteControl.handle(start, ops: AgentRemoteOps(session: old.session))
        XCTAssertEqual(r.agentUnavailable, true); XCTAssertTrue(r.error?.contains("current Vitrine agent") == true, r.error ?? "")
        let g = ScriptedGuest(capabilities: ["jobs"])
        g.onMessage = { m in if case .jobRequest(let r) = m { g.send(.jobResult(JobResult(id: r.id, error: "16 jobs are running already"))) } }
        try await g.waitReady()
        r = await AgentRemoteControl.handle(start, ops: AgentRemoteOps(session: g.session))
        XCTAssertFalse(r.ok); XCTAssertEqual(r.error, "16 jobs are running already"); XCTAssertNil(r.agentUnavailable)
        // No answer: it may have started.
        let silent = ScriptedGuest(capabilities: ["jobs"])
        try await silent.waitReady()
        let ops = AgentRemoteOps(session: silent.session)
        ops.jobSlack = 0.2
        r = await AgentRemoteControl.handle(start, ops: ops)
        XCTAssertFalse(r.ok); XCTAssertTrue(r.error?.contains("0a1b2c3d may have started") == true, r.error ?? "")
    }
}
