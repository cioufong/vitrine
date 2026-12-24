import XCTest
import VitrineCore
@testable import vitrinectl

final class JobCommandsTests: XCTestCase {
    func testParse() throws {
        let start = try Jobs.parse(["start", "vm", "--", "make", "--wait", "3"])
        XCTAssertEqual(start.vm, "vm"); XCTAssertEqual(start.call.command, "make --wait 3", "the command's own options stay")
        XCTAssertNoThrow(try Jobs.checkedID(XCTUnwrap(start.call.id)))
        let read = try Jobs.parse(["read", "vm", "0A1B2C3D", "--wait", "20", "--from", "7"]).call
        XCTAssertEqual(read, VMControl.JobCall(action: .read, id: "0a1b2c3d", offset: 7, wait: 20))
        XCTAssertEqual(try Jobs.parse(["list", "vm"]).call, VMControl.JobCall(action: .list))
        for bad in [[], ["list"], ["start", "vm"], ["start", "vm", "--"], ["read", "vm"], ["read", "vm", "../../x"], ["stop", "vm", "123"],
                    ["read", "vm", "0a1b2c3d", "--wait"], ["read", "vm", "0a1b2c3d", "--wait", "51"], ["read", "vm", "0a1b2c3d", "--from", "-1"],
                    ["stop", "vm", "0a1b2c3d", "--wait", "1"], ["restart", "vm", "0a1b2c3d"]] as [[String]] {
            XCTAssertThrowsError(try Jobs.parse(bad[...]), "\(bad)")
        }
    }

    func testFormats() {
        let now = Date(timeIntervalSince1970: 1000)
        let running = VMControl.Job(id: "00000001", command: "make\nmake install", state: "running", started: Date(timeIntervalSince1970: 875))
        let failed = VMControl.Job(id: "00000002", command: "false", state: "ended", started: Date(timeIntervalSince1970: 990), ended: now, exitCode: 1)
        let stopped = VMControl.Job(id: "00000003", command: "x", state: "ended", started: now, ended: now, reason: "stopped")
        XCTAssertEqual(Jobs.formatList([running, failed, stopped], now: now), """
            00000001  running for 2 min 5 s  make …
            00000002  ended after 10 s, exit code 1  false
            00000003  ended after 0 s: stopped  x
            """)
        XCTAssertEqual(Jobs.formatRead(.init(jobs: [running], output: "a\n", offset: 4, nextOffset: 6, size: 6), now: now),
                       "job 00000001 running for 2 min 5 s\noutput bytes 4–6 of 6; next offset 6\na\n")
        XCTAssertEqual(Jobs.formatRead(.init(jobs: [failed]), now: now), "job 00000002 ended after 10 s, exit code 1\nno output")
    }
}
