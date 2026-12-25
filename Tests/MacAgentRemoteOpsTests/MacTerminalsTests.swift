import XCTest
import VitrineAgentProtocol
@testable import vitrine_agent

/// Terminals of the macOS agent, supervised by the agent's real program.
final class MacTerminalsTests: XCTestCase {
    var tmp: URL!
    var jobs: Jobs!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("vitrine-agent")
        jobs = Jobs(folder: tmp, program: program.path)
    }
    override func tearDownWithError() throws {
        for j in jobs.list() where j.state == JobInfo.running { _ = jobs.handle(JobRequest(id: 0, action: "stop", job: j.job)) }
        try? FileManager.default.removeItem(at: tmp)
    }

    func start(_ id: String, _ command: String?) {
        let r = jobs.handle(JobRequest(id: 1, action: "start", job: id, command: command, terminal: true, cols: 80, rows: 24))
        XCTAssertNil(r.error); XCTAssertEqual(r.jobs.first?.terminal, true)
    }
    func type(_ id: String, _ text: String) {
        XCTAssertNil(jobs.handle(JobRequest(id: 1, action: "write", job: id, input: Data(text.utf8))).error)
    }
    /// Waits for `text` in the output, `times` over, and returns all of that.
    @discardableResult
    func shows(_ id: String, _ text: String, times: Int = 1, line: UInt = #line) -> String {
        var all = Data(), from: Int64 = 0
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let r = jobs.handle(JobRequest(id: 2, action: "read", job: id, offset: from, maxBytes: Jobs.maxRead, waitSeconds: 1, waitForOutput: true))
            all += r.output
            from = r.offset + Int64(r.output.count)
            let s = String(decoding: all, as: UTF8.self)
            if s.components(separatedBy: text).count > times { return s }
        }
        XCTFail("no \(text) in \(String(decoding: all, as: UTF8.self).debugDescription)", line: line)
        return ""
    }
    func end(_ id: String) -> JobInfo? { jobs.handle(JobRequest(id: 2, action: "read", job: id, maxBytes: 1, waitSeconds: 20)).jobs.first }

    func testTakesInputAndEndsWithItsCode() throws {
        start("00000001", "test -t 0 && test -t 1 && echo \"on a terminal, $TERM\"; : </dev/tty && echo controlling; stty -echo; printf 'Password: '; read p; stty echo; echo \"got ${#p}\"; exit 7")
        shows("00000001", "Password: ")
        type("00000001", "hunter2\r")
        let all = shows("00000001", "got 7")
        XCTAssertTrue(all.contains("on a terminal, xterm-256color") && all.contains("controlling"), all)
        XCTAssertEqual(end("00000001")?.exitCode, 7)
        let job = tmp.appendingPathComponent("00000001")
        for name in try FileManager.default.contentsOfDirectory(atPath: job.path) where name != "input" {
            XCTAssertNil(try Data(contentsOf: job.appendingPathComponent(name)).range(of: Data("hunter2".utf8)), name)
        }
        XCTAssertNotNil(jobs.handle(JobRequest(id: 1, action: "write", job: "00000001", input: Data("x".utf8))).error)
    }

    func testIsAShellWithoutACommand() {
        start("00000002", nil)
        type("00000002", "echo $((40+2)) $0; exit 3\r")
        shows("00000002", "42 -")
        XCTAssertEqual(end("00000002")?.exitCode, 3)
    }

    /// zsh, the usual shell, doesn't take the terminal itself, as sh does: Ctrl-C would reach nothing.
    func testTheShellHasTheTerminalAndCtrlC() {
        let shell = ProcessInfo.processInfo.environment["SHELL"]
        setenv("SHELL", "/bin/zsh", 1)
        defer { if let shell { setenv("SHELL", shell, 1) } else { unsetenv("SHELL") } }
        start("00000009", nil)
        type("00000009", "(: </dev/tty) && echo controlling$((1+1))\r")
        shows("00000009", "controlling2")
        type("00000009", "sleep 60\r")
        usleep(700_000)
        type("00000009", "\u{3}")
        usleep(200_000)
        type("00000009", "echo after$((1+1)); exit 4\r")
        shows("00000009", "after2")
        XCTAssertEqual(end("00000009")?.exitCode, 4)
    }

    func testCtrlCReachesOnlyTheProgram() {
        start("00000003", "trap 'echo caught' INT; echo ready; sleep 60; echo after; exit 0")
        shows("00000003", "ready")
        usleep(200_000)
        type("00000003", "\u{3}")
        shows("00000003", "after")
        XCTAssertEqual(end("00000003")?.exitCode, 0)
    }

    func testSizeIsSetAndSetAgain() {
        start("00000004", "stty size; trap 'stty size' WINCH; echo ready; while :; do sleep 0.05; done")
        XCTAssertTrue(shows("00000004", "ready").contains("24 80"))
        usleep(300_000)
        func size(_ cols: Int, _ rows: Int) -> String? {
            jobs.handle(JobRequest(id: 1, action: "write", job: "00000004", cols: cols, rows: rows)).error
        }
        XCTAssertNil(size(100, 30))
        shows("00000004", "30 100")
        XCTAssertNil(size(100, 30)) // the program hears of it all the same
        shows("00000004", "30 100", times: 2)
        XCTAssertNotNil(size(0, 5)); XCTAssertNotNil(size(1, 30)); XCTAssertNotNil(size(5000, 30))
    }

    func testStopEndsWhatHasAProcessGroupOfItsOwn() throws {
        let pid = tmp.appendingPathComponent("pid")
        start("00000005", "set -m; (trap '' HUP; echo x >/dev/null; exec sleep 60) & echo $! > '\(pid.path)'; echo ready; wait")
        shows("00000005", "ready")
        XCTAssertEqual(jobs.handle(JobRequest(id: 1, action: "stop", job: "00000005")).jobs.first?.reason, "stopped")
        let child = try XCTUnwrap(Int32(String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(200_000)
        XCTAssertEqual(kill(child, 0), -1)
    }

    func testRefusals() {
        XCTAssertNil(jobs.handle(JobRequest(id: 1, action: "start", job: "00000006", command: "sleep 60")).error)
        XCTAssertNotNil(jobs.handle(JobRequest(id: 1, action: "write", job: "00000006", input: Data("x".utf8))).error)
        XCTAssertNotNil(jobs.handle(JobRequest(id: 1, action: "start", job: "00000007", command: "true", terminal: true)).error)
    }

    func testInputThatIsntReadIsRefusedInTime() {
        start("00000008", "stty raw -echo; echo ready; sleep 60")
        shows("00000008", "ready")
        let began = Date(), much = Data(repeating: 0x78, count: Jobs.maxInput)
        for _ in 0..<20 where jobs.handle(JobRequest(id: 1, action: "write", job: "00000008", input: much)).error != nil {
            return XCTAssertLessThan(Date().timeIntervalSince(began), Jobs.inputWait + 3)
        }
        XCTFail("took it all")
    }

    func testPartsRollAndOffsetsStay() throws {
        let writer = try Jobs.PartWriter(tmp, limit: 1000)
        var all = Data()
        for i in 0..<500 {
            let line = Array(String(format: "line %03d\r\n", i).utf8)
            all += line
            writer.append(line[...])
        }
        let kept = Jobs.parts(tmp)
        XCTAssertEqual(kept.count, 2); XCTAssertEqual(kept.last?.end, Int64(all.count))
        func read(_ offset: Int64?, _ n: Int = Jobs.maxRead) throws -> JobResult {
            var r = JobResult(id: 0)
            try Jobs.readTerminal(tmp, JobRequest(id: 0, action: "read", offset: offset, maxBytes: n), &r)
            return r
        }
        let whole = try read(0)
        XCTAssertEqual(whole.offset, kept[0].start); XCTAssertEqual(whole.output, all[Int(kept[0].start)...]); XCTAssertTrue(whole.outputTruncated)
        let over = kept[1].start - 5
        XCTAssertEqual(try read(over, 10).output, all[Int(over)..<Int(over + 10)])
        XCTAssertEqual(String(decoding: try read(nil, 25).output, as: UTF8.self), "line 498\r\nline 499\r\n")
    }

    func testModes() {
        for (data, want) in ["plain": "", "\u{1B}[?1049h\u{1B}[?1h\u{1B}=\u{1B}[?25l": "\u{1B}[?1049h\u{1B}[?1h\u{1B}[?25l\u{1B}=",
                             "\u{1B}[?1049h..\u{1B}[?1049l\u{1B}=\u{1B}>": "", "\u{1B}[?1000;1006h\u{1B}[31m\u{1B}[?9999h": "\u{1B}[?1000h\u{1B}[?1006h",
                             "\u{1B}[?7l\u{1B}[?25l\u{1B}[?25h": "\u{1B}[?7l", "\u{1B}[?2004h\u{1B}c": "", "\u{1B}[?1": "", "\u{1B}": ""] {
            XCTAssertEqual(String(decoding: Jobs.modes(Array(data.utf8)[...]), as: UTF8.self), want, data.debugDescription)
        }
    }
}
