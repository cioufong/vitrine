import XCTest
@testable import VitrineAgentProtocol
@testable import VitrineAgentHost

/// A guest agent scripted by the test, on the other end of a real host AgentSession.
@MainActor
final class ScriptedGuest {
    let session: AgentSession
    let channel: AgentChannel
    var received: [AgentMessage] = []
    var onMessage: ((AgentMessage) -> Void)?

    init(capabilities: [String]) {
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        channel = AgentChannel(fileDescriptor: fds[1])
        session = AgentSession(channel: AgentChannel(fileDescriptor: fds[0]))
        channel.start(callbackQueue: .main, onMessage: { [weak self] m in
            guard let self else { return }
            if case .hello = m {
                _ = self.channel.send(.hello(Hello(role: "guest", os: "Scripted", agentVersion: "t", capabilities: capabilities)))
                return
            }
            if case .ping(let n) = m { _ = self.channel.send(.pong(n)); return }
            self.received.append(m)
            self.onMessage?(m)
        }, onClose: { _ in })
        session.start()
    }

    func waitReady() async throws {
        for _ in 0..<200 where !session.isReady { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(session.isReady)
    }

    func send(_ m: AgentMessage) { _ = channel.send(m) }

    var chunks: [FileChunk] { received.compactMap { if case .fileChunk(let c) = $0 { return c } else { return nil } } }
}

@MainActor
final class AgentRemoteOpsTests: XCTestCase {
    var tmp: URL!
    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    func testExecReturnsGuestResult() async throws {
        let g = ScriptedGuest(capabilities: ["exec", "fileCopy"])
        g.onMessage = { m in
            if case .execRequest(let r) = m {
                XCTAssertEqual(r.command, "uname"); XCTAssertEqual(r.timeoutSeconds, 600)
                XCTAssertEqual(r.maxOutputBytes, AgentRemoteOps.maxOutputBytes)
                g.send(.execResult(ExecResult(id: r.id, exitCode: 2, stdout: Data("Linux\n".utf8), stderr: Data(),
                                              stdoutTruncated: false, stderrTruncated: false, timedOut: false, error: nil)))
            }
        }
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        let r = try await ops.exec("uname", timeout: 600)
        XCTAssertEqual(r.exitCode, 2); XCTAssertEqual(r.stdout, Data("Linux\n".utf8))
    }

    func testUnavailableWithoutCapability() async throws {
        let g = ScriptedGuest(capabilities: ["coherence", "files"])
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        do { _ = try await ops.exec("x", timeout: 5); XCTFail("no error") } catch RemoteOpsError.unavailable {}
        do { try await ops.push(tmp, to: "/tmp"); XCTFail("no error") } catch RemoteOpsError.unavailable {}
        do { _ = try await ops.pull("/x", into: tmp); XCTFail("no error") } catch RemoteOpsError.unavailable {}
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(g.received, [], "nothing may be sent when unavailable")
    }

    func testUnavailableWhenNotReady() async throws {
        var fds: [Int32] = [0, 0]
        socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        defer { close(fds[1]) }
        let session = AgentSession(channel: AgentChannel(fileDescriptor: fds[0]))
        let ops = AgentRemoteOps(session: session)
        do { _ = try await ops.exec("x", timeout: 5); XCTFail("no error") } catch RemoteOpsError.unavailable {}
    }

    func testDisconnectFailsPendingOps() async throws {
        let g = ScriptedGuest(capabilities: ["exec", "fileCopy"])
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        g.onMessage = { m in if case .execRequest = m { g.channel.close() } }
        let start = Date()
        do { _ = try await ops.exec("sleep 100", timeout: 100); XCTFail("no error") } catch RemoteOpsError.disconnected {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// On QEMU's serial port the connection outlives the agent that had the command.
    func testAnotherAgentFailsPendingOps() async throws {
        let g = ScriptedGuest(capabilities: ["exec"])
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        let again = Hello(role: "guest", os: "Scripted", agentVersion: "t", capabilities: ["exec"])
        g.onMessage = { m in
            guard case .execRequest(let r) = m else { return }
            g.send(.hello(again)) // the same agent
            if r.command == "quick" {
                g.send(.execResult(ExecResult(id: r.id, exitCode: 0, stdout: Data(), stderr: Data(), stdoutTruncated: false,
                                             stderrTruncated: false, timedOut: false, error: nil)))
            } else {
                g.send(.hello(Hello(role: "guest", os: "Scripted", agentVersion: "t", capabilities: ["coherence", "exec"])))
            }
        }
        _ = try await ops.exec("quick", timeout: 5)
        XCTAssertTrue(g.session.isReady)
        let start = Date()
        do { _ = try await ops.exec("sleep 100", timeout: 100); XCTFail("no error") } catch RemoteOpsError.disconnected {}
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertFalse(g.session.isReady, "the caller connects again")
    }

    func testExecDeadlineSendsCancel() async throws {
        let g = ScriptedGuest(capabilities: ["exec"])
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        ops.execSlack = 0.2
        do { _ = try await ops.exec("hang", timeout: 0.3); XCTFail("no error") } catch RemoteOpsError.timedOut {}
        try await Task.sleep(nanoseconds: 200_000_000)
        guard case .execRequest(let req)? = g.received.first else { return XCTFail("no request") }
        XCTAssertTrue(g.received.contains(.remoteCancel(RemoteCancel(id: req.id))))
    }

    func testPushRespectsAckWindow() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        try await g.waitReady()
        let src = tmp.appendingPathComponent("big.bin")
        let data = Data((0..<(6 * FileChunk.maxData + 3)).map { UInt8(truncatingIfNeeded: $0) })
        try data.write(to: src)
        let ops = AgentRemoteOps(session: g.session)
        let push = Task { try await ops.push(src, to: "~/in") }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(Int64(g.chunks.count), AgentRemoteOps.window, "sent past the ack window")
        guard case .filePush(let p)? = g.received.first else { return XCTFail("no push header") }
        XCTAssertEqual(p.path, "~/in"); XCTAssertEqual(p.name, "big.bin"); XCTAssertEqual(p.kind, .file)
        XCTAssertEqual(p.size, Int64(data.count))
        g.onMessage = { m in
            if case .fileChunk(let c) = m {
                g.send(.fileAck(FileAck(id: c.id, seq: c.seq)))
                if c.last { g.send(.fileResult(FileResult(id: c.id, ok: true, error: nil))) }
            }
        }
        for c in g.chunks { g.send(.fileAck(FileAck(id: c.id, seq: c.seq))) }
        try await push.value
        XCTAssertEqual(g.chunks.reduce(Data()) { $0 + $1.data }, data)
    }

    func testPushReportsGuestFailure() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        g.onMessage = { m in
            if case .filePush(let p) = m { g.send(.fileResult(FileResult(id: p.id, ok: false, error: "no such folder"))) }
        }
        try await g.waitReady()
        let src = tmp.appendingPathComponent("f"); try Data("x".utf8).write(to: src)
        let ops = AgentRemoteOps(session: g.session)
        do { try await ops.push(src, to: "/missing/x"); XCTFail("no error") } catch RemoteOpsError.guest(let m) {
            XCTAssertEqual(m, "no such folder")
        }
    }

    /// A push that fails on the Mac side (here: an unreadable file in the folder) tells the guest to
    /// stop, so it drops its partial copy and frees the transfer.
    func testPushFailureOnHostCancelsGuest() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        g.onMessage = { m in if case .fileChunk(let c) = m { g.send(.fileAck(FileAck(id: c.id, seq: c.seq))) } }
        try await g.waitReady()
        let dir = tmp.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let locked = dir.appendingPathComponent("locked")
        try Data("secret".utf8).write(to: locked)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
        let ops = AgentRemoteOps(session: g.session)
        do { try await ops.push(dir, to: "/tmp"); XCTFail("no error") } catch {}
        try await Task.sleep(nanoseconds: 200_000_000)
        guard case .filePush(let p)? = g.received.first else { return XCTFail("no push") }
        XCTAssertTrue(g.received.contains(.remoteCancel(RemoteCancel(id: p.id))), "guest not told to stop")
    }

    func testPullWritesIntoFolder() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        let src = tmp.appendingPathComponent("guest-file.txt")
        let data = Data((0..<(FileChunk.maxData + 10)).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try data.write(to: src)
        var sender: FileSender?
        var acks: [UInt32] = []
        g.onMessage = { m in
            switch m {
            case .filePull(let p):
                let s = try! FileSender(item: src, id: p.id)
                sender = s
                g.send(.fileHeader(FileHeader(id: p.id, name: s.header.name, kind: s.header.kind, size: s.header.size, mode: s.header.mode)))
                while let c = try! s.nextChunk() { g.send(.fileChunk(c)); if c.last { break } }
            case .fileAck(let a): acks.append(a.seq)
            default: break
            }
        }
        try await g.waitReady()
        let out = tmp.appendingPathComponent("staging")
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let ops = AgentRemoteOps(session: g.session)
        let got = try await ops.pull("~/guest-file.txt", into: out).url
        XCTAssertEqual(got, out.appendingPathComponent("guest-file.txt"))
        XCTAssertEqual(try Data(contentsOf: got), data)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(acks, [0, 1])
        sender?.close()
    }

    func testPullReportsGuestFailure() async throws {
        let g = ScriptedGuest(capabilities: ["fileCopy"])
        g.onMessage = { m in
            if case .filePull(let p) = m { g.send(.fileResult(FileResult(id: p.id, ok: false, error: "no such file"))) }
        }
        try await g.waitReady()
        let ops = AgentRemoteOps(session: g.session)
        do { _ = try await ops.pull("/nope", into: tmp); XCTFail("no error") } catch RemoteOpsError.guest(let m) {
            XCTAssertEqual(m, "no such file")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path), [])
    }
}
