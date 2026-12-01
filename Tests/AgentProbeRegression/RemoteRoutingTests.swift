import XCTest
@testable import vitrinectl
import VitrineCore
import VitrineVZ

/// exec, push_file and pull_file go through the guest agent and fall back to SSH only when
/// nothing reached the guest.
final class RemoteRoutingTests: XCTestCase {
    let req = VMControl.Request(op: .exec, command: "x", timeout: 5)

    func outcome(_ send: (VMControl.Request, TimeInterval) throws -> VMControl.Response) throws -> RemoteRouting.Outcome {
        try RemoteRouting.ask(req, timeout: 35, send: send)
    }

    func testFallsBackWhenNoControlSocket() throws {
        let o = try outcome { _, _ in throw VMControl.OwnerUnreachable(message: "win isn't running in Vitrine or vitrinectl (no control socket)") }
        guard case .ssh(let why) = o else { return XCTFail("\(o)") }
        XCTAssertTrue(why.contains("no control socket"))
    }

    func testFallsBackWhenAgentUnavailable() throws {
        let o = try outcome { _, _ in VMControl.Response(ok: false, error: "not logged in", agentUnavailable: true) }
        guard case .ssh(let why) = o else { return XCTFail("\(o)") }
        XCTAssertEqual(why, "not logged in")
    }

    func testOldOwnerCountsAsUnavailable() throws {
        // An owner that predates these ops can't decode the request and answers with its decoder's
        // (localized) message, without `via`.
        let o = try outcome { _, _ in VMControl.Response(ok: false, error: "Die Daten konnten nicht gelesen werden.") }
        guard case .ssh = o else { return XCTFail("\(o)") }
    }

    func testNoFallbackAfterAgentFailure() throws {
        for r in [VMControl.Response(ok: false, error: "the guest agent didn't finish in time", via: "agent", timedOut: true),
                  VMControl.Response(ok: false, error: "no such folder", via: "agent")] {
            XCTAssertThrowsError(try outcome { _, _ in r }) { e in
                XCTAssertTrue(e.localizedDescription.contains(r.error!), "\(e)")
            }
        }
        // Timing out on the socket means the owner may still be running it.
        XCTAssertThrowsError(try outcome { _, _ in throw VitrineError.io("the VM's owner didn't answer in time") })
    }

    func testAgentSuccessAndTimeoutPassThrough() throws {
        let o = try outcome { r, t in
            XCTAssertEqual(r.command, "x"); XCTAssertEqual(t, 35)
            return VMControl.Response(ok: true, via: "agent", exitCode: 3, stdout: "o", stderr: "")
        }
        guard case .agent(let r) = o else { return XCTFail("\(o)") }
        XCTAssertEqual(r.exitCode, 3)
    }

    func testExecResultFormatting() {
        let text = RemoteRouting.formatExec(VMControl.Response(ok: true, via: "agent", exitCode: 2, stdout: "hello\n", stderr: "oops",
                                                               stdoutTruncated: true, stderrTruncated: false, timedOut: false))
        XCTAssertEqual(text, "via agent · exit code 2\nstdout (truncated to 256 KiB):\nhello\n\nstderr:\noops")
        let timedOut = RemoteRouting.formatExec(VMControl.Response(ok: true, via: "agent", stdout: "", stderr: "", timedOut: true,
                                                                   hint: "allow Full Disk Access"))
        XCTAssertEqual(timedOut, "via agent · timed out (the command was stopped)\n(no output)\nallow Full Disk Access")
        XCTAssertEqual(RemoteRouting.formatExec(VMControl.Response(ok: true, via: "agent", exitCode: 0, stdout: "", stderr: "")),
                       "via agent · exit code 0\n(no output)")
    }

    func testSkippedLinksNote() {
        XCTAssertEqual(RemoteRouting.skippedNote(nil), "")
        XCTAssertEqual(RemoteRouting.skippedNote(["venv/bin/python3"]),
                       "\nLeft out 1 link that points outside the folder: venv/bin/python3")
        let many = (1...12).map { "d/l\($0)" }
        XCTAssertEqual(RemoteRouting.skippedNote(many),
                       "\nLeft out 12 links that point outside the folder: " + many.prefix(10).joined(separator: ", ") + ", …")
    }

    /// Over SSH a non-zero exit means the command ran: say so, not that both ways failed.
    func testSSHCommandFailureIsNotBothFailed() {
        let e = RemoteRouting.bothFailed(agent: "not connected", ssh: AgentInstaller.SSHError.commandFailed("ssh vitrine@h failed (4): out"))
        XCTAssertEqual(e.localizedDescription, "via SSH · ssh vitrine@h failed (4): out")
    }

    func testSSHFallbackErrorNamesBoth() {
        let e = RemoteRouting.bothFailed(agent: "not logged in", ssh: VitrineError.invalidConfig("no guest account"))
        XCTAssertTrue(e.localizedDescription.contains("not logged in"))
        XCTAssertTrue(e.localizedDescription.contains("no guest account"))
    }
}
