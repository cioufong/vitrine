import XCTest
import VitrineCore
@testable import VitrineVZ

/// macOS guests: commands and copies through an agent without Full Disk Access can stall on a
/// privacy prompt in the guest, so results that may have run into one say how to allow it.
final class FullDiskAccessHintTests: XCTestCase {
    typealias C = VirtualMachineController
    let withExec = ["coherence", "input", "permissions", "exec", "fileCopy"]

    func testLacksFullDiskOnlyForMacGuestsWithExec() {
        XCTAssertTrue(C.lacksFullDiskAccess(guestOS: .macOS, capabilities: withExec))
        XCTAssertFalse(C.lacksFullDiskAccess(guestOS: .macOS, capabilities: withExec + ["fullDisk"]))
        XCTAssertFalse(C.lacksFullDiskAccess(guestOS: .macOS, capabilities: ["coherence", "input"]), "too old for exec: nothing to ask")
        XCTAssertFalse(C.lacksFullDiskAccess(guestOS: .linux, capabilities: ["exec", "fileCopy"]))
        XCTAssertFalse(C.lacksFullDiskAccess(guestOS: .windows, capabilities: ["exec", "fileCopy"]))
        XCTAssertFalse(C.lacksFullDiskAccess(guestOS: .macOS, capabilities: nil))
    }

    func testHintOnlyForMacGuestsWithoutFullDisk() {
        let timedOut = VMControl.Response(ok: true, via: "agent", stdout: "", stderr: "", timedOut: true)
        let hinted = C.addingFullDiskHint(timedOut, op: .exec, lacksFullDisk: true, name: "mac")
        XCTAssertEqual(hinted.hint, C.fullDiskHint(name: "mac"))
        XCTAssertTrue(hinted.hint!.contains("vitrinectl agent permissions mac"))
        XCTAssertTrue(hinted.hint!.contains("Allow Vitrine Agent Control"))
        XCTAssertNil(C.addingFullDiskHint(timedOut, op: .exec, lacksFullDisk: false, name: "mac").hint)

        let finished = VMControl.Response(ok: true, via: "agent", exitCode: 1, stdout: "", stderr: "x")
        XCTAssertNil(C.addingFullDiskHint(finished, op: .exec, lacksFullDisk: true, name: "mac").hint, "only for a timeout")

        let failedCopy = VMControl.Response(ok: false, error: "Operation not permitted", via: "agent")
        XCTAssertNotNil(C.addingFullDiskHint(failedCopy, op: .pullFile, lacksFullDisk: true, name: "mac").hint)
        XCTAssertNotNil(C.addingFullDiskHint(failedCopy, op: .pushFile, lacksFullDisk: true, name: "mac").hint)
        let ownerTimeout = VMControl.Response(ok: false, error: "late", via: "agent", timedOut: true)
        XCTAssertNotNil(C.addingFullDiskHint(ownerTimeout, op: .exec, lacksFullDisk: true, name: "mac").hint)
        let unavailable = VMControl.Response(ok: false, error: "not connected", agentUnavailable: true)
        XCTAssertNil(C.addingFullDiskHint(unavailable, op: .pullFile, lacksFullDisk: true, name: "mac").hint, "SSH will be used")
    }

    func testRequestPermissionsProceedsWhenOnlyFullDiskMissing() {
        XCTAssertTrue(C.shouldRequestPermissions(guestOS: .macOS, capabilities: withExec))
        XCTAssertFalse(C.shouldRequestPermissions(guestOS: .macOS, capabilities: withExec + ["fullDisk"]))
        XCTAssertTrue(C.shouldRequestPermissions(guestOS: .macOS, capabilities: ["permissions", "input"]))
        // Banner logic (Screen Recording and Accessibility only) is unchanged.
        XCTAssertFalse(C.lacksSeamlessPermissions(guestOS: .macOS, capabilities: withExec))
    }

    func testLinuxAgentWithoutADesktop() {
        XCTAssertTrue(C.lacksDesktop(guestOS: .linux, capabilities: ["exec", "files", "network"]))
        XCTAssertFalse(C.lacksDesktop(guestOS: .linux, capabilities: ["coherence", "exec"]))
        XCTAssertFalse(C.lacksDesktop(guestOS: .linux, capabilities: nil), "not connected")
        // Theirs is a missing permission, or an agent too old.
        XCTAssertFalse(C.lacksDesktop(guestOS: .macOS, capabilities: ["exec"]))
        XCTAssertFalse(C.lacksDesktop(guestOS: .windows, capabilities: ["exec"]))
    }
}
