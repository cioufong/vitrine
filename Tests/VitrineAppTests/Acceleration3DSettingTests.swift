import Foundation
import XCTest
@testable import VitrineApp
import VitrineCore

final class Acceleration3DSettingTests: XCTestCase {
    private func linux(qemu: Bool) -> VMConfig {
        var c = VMConfig(name: "l", guestOS: .linux)
        c.backend = qemu ? .qemu : .vz
        return c
    }

    private func windows() -> VMConfig {
        var c = VMConfig(name: "w", guestOS: .windows)
        c.backend = .qemu
        c.display.basicFramebuffer = false
        return c
    }

    func testToggleDisabledWithReasonOnVZLinux() {
        let c = linux(qemu: false)
        let s = acceleration3DToggleState(config: c)
        XCTAssertFalse(s.enabled)
        XCTAssertEqual(s.caption, c.acceleration3DUnavailableReason)
        XCTAssertNotNil(s.caption)
    }

    func testWindowsCaptionMentionsD3D12() {
        var c = windows()
        let off = acceleration3DToggleState(config: c)
        XCTAssertTrue(off.enabled)
        XCTAssertEqual(off.caption, "Experimental. Direct3D 11 and Vulkan; Direct3D 12 games won't run.")
        c.display.acceleration3D = true
        let on = acceleration3DToggleState(config: c)
        XCTAssertTrue(on.caption?.contains("Direct3D 12") == true)
        XCTAssertTrue(on.caption?.contains("Restart the VM, then install the 3D driver") == true)
    }

    func testLinuxQEMUToggleEnabledWithoutCaption() {
        let s = acceleration3DToggleState(config: linux(qemu: true))
        XCTAssertTrue(s.enabled)
        XCTAssertNil(s.caption)
    }

    func testCloseActionHelpOnlyWhen3DIsOn() {
        var c = linux(qemu: true)
        XCTAssertNil(closeActionHelp(config: c))
        c.display.acceleration3D = true
        XCTAssertEqual(closeActionHelp(config: c),
                       "VMs with 3D acceleration can't be suspended; closing the window shuts the VM down or keeps it running.")
    }

    // MARK: switch driver

    @MainActor func testTurnOnSuccessReportsProgressThenApplies() async {
        var applied = false
        let sw = Acceleration3DSwitch(install: { progress in progress(0.25); progress(1) })
        var seen: [Double] = []
        sw.onProgress = { seen.append($0) }
        await sw.turnOn { applied = true }
        XCTAssertTrue(applied)
        XCTAssertNil(sw.progress)
        XCTAssertNil(sw.errorMessage)
        XCTAssertFalse(sw.isInstalling)
        XCTAssertEqual(seen, [0.25, 1])
    }

    @MainActor func testTurnOnFailureDoesNotApplyAndShowsError() async {
        struct Boom: LocalizedError { var errorDescription: String? { "couldn't download" } }
        var applied = false
        let sw = Acceleration3DSwitch(install: { _ in throw Boom() })
        await sw.turnOn { applied = true }
        XCTAssertFalse(applied)
        XCTAssertEqual(sw.errorMessage, "couldn't download")
        XCTAssertFalse(sw.isInstalling)
        XCTAssertNil(sw.progress)
    }

    @MainActor func testCancellationIsSilent() async {
        var applied = false
        let sw = Acceleration3DSwitch(install: { _ in throw CancellationError() })
        await sw.turnOn { applied = true }
        XCTAssertFalse(applied)
        XCTAssertNil(sw.errorMessage)
    }

    @MainActor func testApplyFailureShowsError() async {
        struct Nope: LocalizedError { var errorDescription: String? { "can't save" } }
        let sw = Acceleration3DSwitch(install: { _ in })
        await sw.turnOn { throw Nope() }
        XCTAssertEqual(sw.errorMessage, "can't save")
    }
}
