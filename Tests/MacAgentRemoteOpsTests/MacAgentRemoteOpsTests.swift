import XCTest
import VitrineAgentProtocol
@testable import vitrine_agent

/// The macOS guest agent's side of exec and file copy, driven directly (no host session).
final class MacAgentRemoteOpsTests: XCTestCase {
    var sent: [AgentMessage] = []
    var onSend: ((AgentMessage) -> Void)?
    lazy var ops = MacRemoteOps(send: { [unowned self] m in
        XCTAssertTrue(Thread.isMainThread)
        sent.append(m); onSend?(m)
    })
    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mro-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        ops.closeAll()
        try? FileManager.default.removeItem(at: tmp)
    }

    func result(_ id: UInt32, timeout: TimeInterval = 10) -> ExecResult? {
        guard case .execResult(let r)? = waitFor("result \(id)", timeout: timeout, {
            if case .execResult(let r) = $0 { return r.id == id } else { return false }
        }) else { return nil }
        return r
    }

    func req(_ id: UInt32, _ command: String, timeout: Int = 10, max: Int = 256 << 10) -> ExecRequest {
        ExecRequest(id: id, command: command, timeoutSeconds: timeout, maxOutputBytes: max)
    }

    func testExecExitCodeAndStreams() throws {
        ops.exec(req(1, "pwd; echo err >&2; exit 3"))
        let r = try XCTUnwrap(result(1))
        XCTAssertEqual(r.exitCode, 3)
        XCTAssertEqual(String(decoding: r.stdout, as: UTF8.self), NSHomeDirectory() + "\n", "runs in the home folder")
        XCTAssertEqual(r.stderr, Data("err\n".utf8))
        XCTAssertFalse(r.timedOut); XCTAssertNil(r.error)
    }

    func testExecOutputCap() throws {
        ops.exec(req(2, "head -c 300000 /dev/zero", max: 1000))
        let r = try XCTUnwrap(result(2))
        XCTAssertEqual(r.stdout.count, 1000); XCTAssertTrue(r.stdoutTruncated); XCTAssertEqual(r.exitCode, 0)
    }

    func testExecTimeoutKillsTree() throws {
        let pidFile = tmp.appendingPathComponent("pid")
        let start = Date()
        ops.exec(req(3, "sleep 30 & echo $! > '\(pidFile.path)'; wait", timeout: 1))
        let r = try XCTUnwrap(result(3))
        XCTAssertTrue(r.timedOut); XCTAssertNil(r.exitCode)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(100_000)
        XCTAssertEqual(kill(pid, 0), -1, "the background child was killed too")
    }

    /// A child left running in the background with the output pipe open doesn't hold the result.
    func testBackgroundChildDoesNotHoldResult() throws {
        let start = Date()
        ops.exec(req(4, "sleep 30 & echo $!"))
        let r = try XCTUnwrap(result(4))
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        if let pid = Int32(String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
            XCTAssertEqual(kill(pid, 0), 0, "a background child outlives a normal exit")
            kill(pid, SIGKILL)
        } else { XCTFail("no pid: \(r)") }
    }

    func testExecLimit() throws {
        for id in UInt32(10)..<14 { ops.exec(req(id, "sleep 20")) }
        ops.exec(req(14, "true"))
        let refused = try XCTUnwrap(result(14))
        XCTAssertEqual(refused.error, "too many commands at once"); XCTAssertNil(refused.exitCode)
        ops.cancel(10)
        XCTAssertEqual(try XCTUnwrap(result(10)).error, "cancelled")
        ops.closeAll()
        for id in UInt32(11)..<14 { XCTAssertEqual(try XCTUnwrap(result(id)).error, "cancelled") }
        ops.exec(req(15, "true"))
        XCTAssertEqual(try XCTUnwrap(result(15)).error, "the host disconnected")
    }

    /// Only the host (CID 2) may connect over vsock, not a process inside the guest (CID 1).
    func testOnlyHostPeerAccepted() {
        XCTAssertTrue(Listener.fromHost(cid: 2))
        for cid: UInt32 in [0, 1, 3, 0xFFFF_FFFF] { XCTAssertFalse(Listener.fromHost(cid: cid), "\(cid)") }
    }

    func testResolveGuestPathMacOS() throws {
        let home = NSHomeDirectory()
        XCTAssertEqual(try MacRemoteOps.resolveGuestPath("~").path, home)
        XCTAssertEqual(try MacRemoteOps.resolveGuestPath("~/下載 a").path, home + "/下載 a")
        XCTAssertEqual(try MacRemoteOps.resolveGuestPath("rel/x").path, home + "/rel/x")
        XCTAssertEqual(try MacRemoteOps.resolveGuestPath("/tmp/a/../b").path, "/tmp/b")
        XCTAssertThrowsError(try MacRemoteOps.resolveGuestPath(""))
    }

    func waitFor(_ what: String, timeout: TimeInterval = 10, _ match: @escaping (AgentMessage) -> Bool) -> AgentMessage? {
        if let m = sent.first(where: match) { return m }
        let done = expectation(description: what)
        var got: AgentMessage?
        onSend = { m in if got == nil, match(m) { got = m; done.fulfill() } }
        wait(for: [done], timeout: timeout)
        onSend = nil
        return got
    }

    func testPushIntoFolder() throws {
        let src = tmp.appendingPathComponent("src.bin")
        let data = Data((0..<(FileChunk.maxData + 5)).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        try data.write(to: src)
        let dest = tmp.appendingPathComponent("in")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        let sender = try FileSender(item: src, id: 20)
        defer { sender.close() }
        let h = sender.header
        ops.push(FilePush(id: 20, path: dest.path, name: h.name, kind: h.kind, size: h.size, mode: h.mode))
        while let c = try sender.nextChunk() { ops.chunk(c); if c.last { break } }
        guard case .fileResult(let r)? = waitFor("result", { if case .fileResult = $0 { return true } else { return false } }) else {
            return XCTFail("no result")
        }
        XCTAssertTrue(r.ok, r.error ?? "")
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("src.bin")), data)
        XCTAssertEqual(sent.filter { if case .fileAck = $0 { return true } else { return false } }.count, 2)
    }

    /// A cancelled push with no more data still ends (and frees its slot) and leaves no partial file.
    func testPushCancelFreesSlot() throws {
        ops.push(FilePush(id: 22, path: tmp.path, name: "f", kind: .file, size: 10, mode: nil))
        ops.chunk(FileChunk(id: 22, seq: 0, last: false, data: Data("hello".utf8)))
        _ = waitFor("ack", { if case .fileAck = $0 { return true } else { return false } })
        ops.cancel(22)
        guard case .fileResult(let r)? = waitFor("result", { if case .fileResult = $0 { return true } else { return false } }) else {
            return XCTFail("no result")
        }
        XCTAssertFalse(r.ok); XCTAssertEqual(r.error, "cancelled")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tmp.path), [])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        for id in UInt32(23)..<25 { ops.push(FilePush(id: id, path: tmp.path, name: "g\(id)", kind: .file, size: 1, mode: nil)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(sent.contains { if case .fileResult(let r) = $0 { return r.error == "too many transfers at once" } else { return false } })
    }

    func testPushToMissingFolderFails() throws {
        ops.push(FilePush(id: 21, path: tmp.appendingPathComponent("missing/x").path, name: "x", kind: .file, size: 1, mode: nil))
        guard case .fileResult(let r)? = waitFor("result", { if case .fileResult = $0 { return true } else { return false } }) else {
            return XCTFail("no result")
        }
        XCTAssertFalse(r.ok); XCTAssertNotNil(r.error)
    }

    func testPullRespectsWindowAndCancel() throws {
        let src = tmp.appendingPathComponent("big.bin")
        try Data(count: 10 * FileChunk.maxData).write(to: src)
        ops.pull(FilePull(id: 30, path: src.path))
        guard case .fileHeader(let h)? = waitFor("header", { if case .fileHeader = $0 { return true } else { return false } }) else {
            return XCTFail("no header")
        }
        XCTAssertEqual(h.name, "big.bin"); XCTAssertEqual(h.size, Int64(10 * FileChunk.maxData))
        _ = waitFor("window", { if case .fileChunk(let c) = $0 { return c.seq == 3 } else { return false } })
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        func chunks() -> [FileChunk] { sent.compactMap { if case .fileChunk(let c) = $0 { return c } else { return nil } } }
        XCTAssertEqual(chunks().count, 4, "sent past the window")
        ops.ack(FileAck(id: 30, seq: 1))
        _ = waitFor("more", { if case .fileChunk(let c) = $0 { return c.seq == 5 } else { return false } })
        ops.cancel(30)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        ops.ack(FileAck(id: 30, seq: 6))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(chunks().count, 6, "kept sending after cancel")
    }

    func testPullMissingFileFails() throws {
        ops.pull(FilePull(id: 31, path: tmp.appendingPathComponent("nope").path))
        guard case .fileResult(let r)? = waitFor("result", { if case .fileResult = $0 { return true } else { return false } }) else {
            return XCTFail("no result")
        }
        XCTAssertFalse(r.ok)
    }
}
