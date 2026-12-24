import XCTest
import VitrineAgentProtocol
@testable import vitrine_agent

/// Jobs of the macOS agent, supervised by the agent's real program (built next to the tests).
final class MacJobsTests: XCTestCase {
    var tmp: URL!
    var jobs: Jobs!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mj-\(UUID().uuidString)")
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("vitrine-agent")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: program.path), program.path)
        jobs = Jobs(folder: tmp, program: program.path)
    }
    override func tearDownWithError() throws {
        for j in jobs.list() where j.state == JobInfo.running { _ = jobs.handle(JobRequest(id: 0, action: "stop", job: j.job)) }
        try? FileManager.default.removeItem(at: tmp)
    }

    func start(_ id: String, _ command: String) { XCTAssertNil(jobs.handle(JobRequest(id: 1, action: "start", job: id, command: command)).error) }
    func read(_ id: String, wait: Int = 20, offset: Int64? = nil, max: Int = Jobs.maxRead) -> JobResult {
        jobs.handle(JobRequest(id: 2, action: "read", job: id, offset: offset, maxBytes: max, waitSeconds: wait))
    }

    func testOutputExitCodeAndOffsets() throws {
        start("00000001", "pwd; echo err >&2; echo out; exit 3")
        let r = read("00000001")
        XCTAssertNil(r.error)
        XCTAssertEqual(r.jobs.first?.state, JobInfo.ended); XCTAssertEqual(r.jobs.first?.exitCode, 3); XCTAssertNil(r.jobs.first?.reason)
        XCTAssertEqual(String(decoding: r.output, as: UTF8.self), NSHomeDirectory() + "\nerr\nout\n")
        XCTAssertEqual(read("00000001", offset: r.outputSize - 4, max: 2).output, Data("ou".utf8))
        XCTAssertEqual(read("00000001", offset: 1 << 40).output, Data())
        let mode = try FileManager.default.attributesOfItem(atPath: tmp.appendingPathComponent("00000001").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o700)
    }

    func testReadWhileRunningGivesTheEnd() {
        start("00000002", "head -c 40000 /dev/zero | tr '\\0' a; echo end; sleep 60")
        usleep(500_000)
        let r = read("00000002", wait: 0)
        XCTAssertEqual(r.jobs.first?.state, JobInfo.running)
        XCTAssertEqual(r.output.count, Jobs.tailBytes); XCTAssertEqual(r.output.suffix(4), Data("end\n".utf8))
        let wait = Jobs.Wait(), begun = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { wait.cancel() }
        _ = jobs.handle(JobRequest(id: 3, action: "read", job: "00000002", maxBytes: 1, waitSeconds: 30), wait: wait)
        XCTAssertLessThan(Date().timeIntervalSince(begun), 3)
        XCTAssertEqual(read("00000002", wait: 0).jobs.first?.state, JobInfo.running, "the end of a session doesn't end a job")
    }

    func testStopReachesWhatIgnoresTheFirstSignal() throws {
        let pid = tmp.appendingPathComponent("pid")
        start("00000003", "(trap '' TERM; sleep 60) & echo $! > '\(pid.path)'; wait")
        usleep(500_000)
        let r = jobs.handle(JobRequest(id: 1, action: "stop", job: "00000003"))
        XCTAssertNil(r.error); XCTAssertEqual(r.jobs.first?.reason, "stopped"); XCTAssertNil(r.jobs.first?.exitCode)
        let child = try XCTUnwrap(Int32(String(contentsOf: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        usleep(200_000)
        XCTAssertEqual(kill(child, 0), -1)
    }

    func testStopGivesChildrenTheirTimeWhenTheShellGoesFirst() {
        start("00000009", "sh -c 'trap \"sleep 2; echo cleaned up; exit\" TERM; echo ready; while :; do sleep 0.1; done'; echo not reached")
        while read("00000009", wait: 0).output.isEmpty { usleep(50_000) }
        XCTAssertEqual(jobs.handle(JobRequest(id: 1, action: "stop", job: "00000009")).jobs.first?.reason, "stopped")
        XCTAssertTrue(String(decoding: read("00000009").output, as: UTF8.self).hasSuffix("cleaned up\n"))
    }

    func testTheCommandEndsWithASupervisorThatIsToldTo() throws {
        start("0000000a", "echo $PPID $$; exec sleep 60")
        while read("0000000a", wait: 0).output.isEmpty { usleep(50_000) }
        let pids = String(decoding: read("0000000a", wait: 0).output, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        XCTAssertEqual(pids.count, 2)
        kill(pids[0], SIGTERM)
        let job = read("0000000a").jobs.first
        XCTAssertEqual(job?.state, JobInfo.ended); XCTAssertNotNil(job?.reason)
        XCTAssertEqual(kill(pids[1], 0), -1)
    }

    /// launchd ends the agent's process group with the agent: the supervisor and command are in others.
    func testRunsOutsideTheAgentsSessionAndIsInterruptedWithItsSupervisor() throws {
        start("00000004", "echo $PPID; sleep 60")
        usleep(500_000)
        let supervisor = try XCTUnwrap(Int32(String(decoding: read("00000004", wait: 0).output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThan(supervisor, 1)
        XCTAssertEqual(getsid(supervisor), supervisor); XCTAssertNotEqual(getsid(supervisor), getsid(0))
        let children = Process(), out = Pipe()
        children.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); children.arguments = ["-P", "\(supervisor)"]; children.standardOutput = out
        try children.run(); children.waitUntilExit()
        let shell = Int32(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        kill(supervisor, SIGKILL)
        if let shell, shell > 1 { kill(-shell, SIGKILL) }
        usleep(300_000)
        XCTAssertEqual(read("00000004", wait: 0).jobs.first?.state, JobInfo.interrupted)
    }

    func testRefusals() {
        start("00000005", "true")
        for r in [JobRequest(id: 1, action: "start", job: "00000005", command: "true"), JobRequest(id: 1, action: "start", job: "../00000", command: "true"),
                  JobRequest(id: 1, action: "start", job: "00000006"), JobRequest(id: 1, action: "read", job: "00000007"),
                  JobRequest(id: 1, action: "restart", job: "00000005")] {
            XCTAssertNotNil(jobs.handle(r).error, "\(r)")
        }
        _ = read("00000005")
        XCTAssertEqual(jobs.list().count, 1)
    }

    func testOldEndedJobsGo() throws {
        let now = Date()
        func made(_ id: String, age: TimeInterval) throws {
            let f = tmp.appendingPathComponent(id)
            try FileManager.default.createDirectory(at: f, withIntermediateDirectories: true)
            let ended = Int64(now.timeIntervalSince1970 - age), started = ended - 30 * 24 * 3600
            try Data(#"{"command":"x","started":\#(started)}"#.utf8).write(to: f.appendingPathComponent("job.json"))
            try Data(#"{"ended":\#(ended),"exitCode":0}"#.utf8).write(to: f.appendingPathComponent("end.json"))
        }
        try made("bbbbbbbb", age: 8 * 24 * 3600)
        for i in 0..<(Jobs.keepEnded + 3) { try made(String(format: "%08x", i), age: TimeInterval(i + 1) * 60) }
        XCTAssertEqual(jobs.prune(now: now), 0)
        let left = Set(jobs.list().map(\.job))
        XCTAssertEqual(left.count, Jobs.keepEnded); XCTAssertTrue(left.contains("00000000")); XCTAssertFalse(left.contains("bbbbbbbb"))
    }

    func testOutputIsCapped() throws {
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let file = tmp.appendingPathComponent("out")
        let fd = open(file.path, O_CREAT | O_WRONLY, 0o600)
        defer { close(fd) }
        var cuts = 0
        let copy = Jobs.OutputCopy(to: fd, limit: 6) { cuts += 1 }
        copy.append(ArraySlice("abc".utf8)); copy.append(ArraySlice("def".utf8))
        XCTAssertEqual(cuts, 0, "exactly the limit is not cut")
        copy.append(ArraySlice("ghi".utf8)); copy.append(ArraySlice("j".utf8))
        XCTAssertEqual(cuts, 1); XCTAssertEqual(try Data(contentsOf: file), Data("abcdef".utf8))
    }
}
