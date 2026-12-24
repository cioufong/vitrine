import Foundation
import XCTest
@testable import VitrineApp
import VitrineCore
import VitrineVZ

private final class Flag: @unchecked Sendable { var value = false }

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
        XCTAssertEqual(s.caption, "3D needs the QEMU backend; move the VM to QEMU first.")
    }

    /// A running VM that can't have 3D at all is told why, not "shut down to change it".
    func testUnavailableReasonWinsOverLockedCaption() {
        let s = acceleration3DToggleState(config: linux(qemu: false), locked: true)
        XCTAssertFalse(s.enabled)
        XCTAssertEqual(s.caption, "3D needs the QEMU backend; move the VM to QEMU first.")
        var mac = VMConfig(name: "m", guestOS: .macOS)
        mac.backend = .vz
        XCTAssertEqual(acceleration3DToggleState(config: mac, locked: true).caption, "macOS guests already have Metal acceleration.")
        // An eligible VM that is running gets the locked caption.
        let locked = acceleration3DToggleState(config: linux(qemu: true), locked: true)
        XCTAssertFalse(locked.enabled)
        XCTAssertEqual(locked.caption, "Shut down the VM to change 3D acceleration.")
    }

    /// A VM that has 3D on but no longer qualifies can turn it off, once shut down.
    func testUnavailableButOnCanTurnOffWhenShutDown() {
        var c = linux(qemu: false)
        c.display.acceleration3D = true
        XCTAssertTrue(acceleration3DToggleState(config: c).enabled)
        XCTAssertFalse(acceleration3DToggleState(config: c, locked: true).enabled)
    }

    /// Windows on QEMU arm64 can turn 3D on, with no developer override.
    func testWindowsIsEligible() {
        XCTAssertTrue(acceleration3DToggleState(config: windows()).enabled)
    }

    /// Every reason has a sentence of its own in the app (translated in Localizable.xcstrings).
    func testEveryReasonHasALocalizedSentence() {
        for r in VMConfig.Acceleration3DUnavailability.allCases {
            XCTAssertTrue(r.localizedMessage.hasSuffix("."), "\(r)")
        }
    }

    /// The new 3D sentences are in the catalog in every shipped language, with full-width punctuation in Chinese.
    func testNew3DStringsAreTranslated() throws {
        let catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/VitrineApp/Resources/Localizable.xcstrings")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any])
        let strings = try XCTUnwrap(json["strings"] as? [String: [String: Any]])
        let keys = VMConfig.Acceleration3DUnavailability.allCases.map(\.localizedMessage) + [
            "For the display to follow the window size, install spice-vdagent in the guest.",
            "VMs with 3D acceleration can't be suspended. Shut the VM down instead.",
            "VMs with 3D acceleration can't be suspended; closing the window shuts the VM down or keeps it running.",
            windows3DDriverPendingNote,
            windows3DWindowFollowNote,
            "Experimental. Direct3D 11; Direct3D 12 games won't run.",
            "Vitrine couldn't remove it yet: %@. If the guest agent in Windows is old, update it (vitrinectl agent install %@), or remove the driver by hand as above.",
            "Vitrine removed the 3D driver. Basic display turns off when the VM is next shut down (not suspended).",
        ]
        for key in keys {
            let locs = try XCTUnwrap(strings[key]?["localizations"] as? [String: [String: [String: String]]], key)
            for l in ["ja", "zh-Hans", "zh-Hant"] {
                let value = try XCTUnwrap(locs[l]?["stringUnit"]?["value"], "\(l): \(key)")
                for pause in ["一時停止", "暂停", "暫停"] { XCTAssertFalse(value.contains(pause), "\(l): \(value)") }
                if l.hasPrefix("zh") { XCTAssertFalse(value.contains(",") || value.contains(";"), "\(l): \(value)") }
            }
        }
    }

    /// Under Basic display while it is on for the 3D driver's removal: what Vitrine will do, what it
    /// did, and why it couldn't yet (with the agent hint).
    func testWindows3DDriverRemovalNote() {
        var c = windows()
        XCTAssertNil(windows3DDriverRemovalNote(config: c))
        c.display.acceleration3D = true
        c.setAcceleration3D(false)
        let pending = try? XCTUnwrap(windows3DDriverRemovalNote(config: c))
        XCTAssertTrue(pending?.contains("once the VM is shut down (not suspended)") == true, pending ?? "nil")
        XCTAssertFalse(pending?.contains("couldn't remove it yet") == true)
        // Not only through the agent: a guest reachable by SSH alone is tried too.
        XCTAssertTrue(pending?.contains("once the running guest is reachable (through its guest agent, or over SSH)") == true, pending ?? "nil")
        XCTAssertFalse(pending?.contains("next connects") == true, pending ?? "nil")

        c.windows3DDriverRemovalFailure = "the guest agent is too old for this (no \"exec\")"
        let failed = windows3DDriverRemovalNote(config: c) ?? ""
        XCTAssertTrue(failed.contains("Vitrine couldn't remove it yet: the guest agent is too old for this (no \"exec\")."), failed)
        XCTAssertTrue(failed.contains("vitrinectl agent install w"), failed)

        c.windows3DDriverRemovalPending = nil
        c.windows3DDriverRemovalFailure = nil
        c.windows3DDriverRemoved = true
        XCTAssertEqual(windows3DDriverRemovalNote(config: c),
                       "Vitrine removed the 3D driver. Basic display turns off when the VM is next shut down (not suspended).")
    }

    func testWindowsCaptionMentionsD3D12AndAgent() {
        var c = windows()
        let off = acceleration3DToggleState(config: c)
        XCTAssertTrue(off.enabled)
        XCTAssertEqual(off.caption, "Experimental. Direct3D 11; Direct3D 12 games won't run. "
            + windows3DWindowFollowNote)
        XCTAssertTrue(windows3DWindowFollowNote.contains("Vitrine agent 0.5 or later"), windows3DWindowFollowNote)
        c.display.acceleration3D = true
        let on = acceleration3DToggleState(config: c)
        XCTAssertEqual(on.caption, off.caption, "the driver has its own button now")
    }

    /// The driver button sits outside the locked 3D switch: it needs the VM running in this app.
    func testWindows3DDriverButtonOnlyForRunningWindowsWith3D() {
        var c = windows()
        XCTAssertFalse(windows3DDriverButtonState(config: c, state: .running, runsElsewhere: false).shown)
        c.display.acceleration3D = true
        let running = windows3DDriverButtonState(config: c, state: .running, runsElsewhere: false)
        XCTAssertTrue(running.shown && running.enabled)
        for (state, elsewhere) in [(VirtualMachineController.RunState.stopped, false), (.stopped, true), (.paused, false)] {
            let s = windows3DDriverButtonState(config: c, state: state, runsElsewhere: elsewhere)
            XCTAssertTrue(s.shown)
            XCTAssertFalse(s.enabled, "\(state) elsewhere=\(elsewhere)")
        }
        var linux = linux(qemu: true)
        linux.display.acceleration3D = true
        XCTAssertFalse(windows3DDriverButtonState(config: linux, state: .running, runsElsewhere: false).shown)
    }

    @MainActor
    func testWindows3DDriverButtonReportsOutcomeOrError() async {
        let button = Windows3DDriverButton()
        await button.install { .installed(needsRestart: true) }
        XCTAssertEqual(button.message, "The 3D driver is installed. Restart Windows to finish.")
        XCTAssertNil(button.errorMessage)
        await button.install { .alreadyInstalled }
        XCTAssertEqual(button.message, "The 3D driver is already installed.")
        await button.install { .addedToDriverDisc }
        XCTAssertTrue(button.message?.contains("install.cmd") == true)
        await button.install { throw VitrineError.backend("pnputil said no") }
        XCTAssertNil(button.message)
        XCTAssertEqual(button.errorMessage, "Virtual machine error: pnputil said no")
        XCTAssertFalse(button.isInstalling)
    }

    func testLinuxQEMUToggleEnabledWithVdagentNote() {
        let s = acceleration3DToggleState(config: linux(qemu: true))
        XCTAssertTrue(s.enabled)
        XCTAssertEqual(s.caption, "For the display to follow the window size, install spice-vdagent in the guest.")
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
        await sw.turnOn(isBlocked: { false }) { applied = true }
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
        await sw.turnOn(isBlocked: { false }) { applied = true }
        XCTAssertFalse(applied)
        XCTAssertEqual(sw.errorMessage, "couldn't download")
        XCTAssertFalse(sw.isInstalling)
        XCTAssertNil(sw.progress)
    }

    @MainActor func testCancellationIsSilent() async {
        var applied = false
        let sw = Acceleration3DSwitch(install: { _ in throw CancellationError() })
        await sw.turnOn(isBlocked: { false }) { applied = true }
        XCTAssertFalse(applied)
        XCTAssertNil(sw.errorMessage)
    }

    @MainActor func testApplyFailureShowsError() async {
        struct Nope: LocalizedError { var errorDescription: String? { "can't save" } }
        let sw = Acceleration3DSwitch(install: { _ in })
        await sw.turnOn(isBlocked: { false }) { throw Nope() }
        XCTAssertEqual(sw.errorMessage, "can't save")
    }

    // MARK: only while the VM is shut down

    func testToggleDisabledWithShutDownCaptionWhenLocked() {
        for config in [linux(qemu: true), windows()] {
            let s = acceleration3DToggleState(config: config, locked: true)
            XCTAssertFalse(s.enabled)
            XCTAssertEqual(s.caption, "Shut down the VM to change 3D acceleration.")
        }
    }

    func testChangeBlockedStates() {
        typealias S = VirtualMachineController.RunState
        for state in [S.running, .paused, .starting, .stopping, .suspending, .suspended] {
            XCTAssertTrue(acceleration3DChangeBlocked(state: state, hasSavedState: false, runsElsewhere: false), "\(state)")
        }
        XCTAssertTrue(acceleration3DChangeBlocked(state: .stopped, hasSavedState: true, runsElsewhere: false))
        XCTAssertTrue(acceleration3DChangeBlocked(state: .stopped, hasSavedState: false, runsElsewhere: true))
        XCTAssertFalse(acceleration3DChangeBlocked(state: .stopped, hasSavedState: false, runsElsewhere: false))
        XCTAssertFalse(acceleration3DChangeBlocked(state: .error, hasSavedState: false, runsElsewhere: false))
    }

    @MainActor func testApplyRefusedWhenVMStartedDuringDownload() async {
        let blocked = Flag()
        var applied = false
        let sw = Acceleration3DSwitch(install: { _ in blocked.value = true })  // the VM starts while downloading
        await sw.turnOn(isBlocked: { blocked.value }) { applied = true }
        XCTAssertFalse(applied)
        XCTAssertEqual(sw.errorMessage, "Shut down the VM to change 3D acceleration.")
        XCTAssertFalse(sw.isInstalling)
    }

    @MainActor func testBlockedBeforeStartDownloadsNothing() async {
        let installed = Flag()
        let sw = Acceleration3DSwitch(install: { _ in installed.value = true })
        await sw.turnOn(isBlocked: { true }) {}
        XCTAssertFalse(installed.value)
        XCTAssertEqual(sw.errorMessage, "Shut down the VM to change 3D acceleration.")
    }

    /// Quitting stops a move and waits for it; the window that started it doesn't matter.
    @MainActor func testCancellingAMoveToQEMUWaitsForIt() async throws {
        let ended = expectation(description: "cleaned up")
        let moves = QEMUConversions { _, cancellation, progress in
            progress(0.5)
            while !cancellation.isCancelled { usleep(1000) }
            ended.fulfill()
            throw VitrineError.cancelled
        }
        let vm = VMBundle(url: URL(fileURLWithPath: "/tmp/vitrine-none/box.vitrinevm"))
        let run = Task { try await moves.run(vm) }
        while moves.progress[vm.url.path] != 0.5 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(moves.isBusy && moves.isMoving(vm))
        try await moves.run(vm) // a second click does nothing
        await moves.cancelAndWait()
        await fulfillment(of: [ended], timeout: 0)
        try await run.value // cancelled: nothing to report
        XCTAssertFalse(moves.isBusy)
        XCTAssertEqual(moves.progress, [:])
    }

    @MainActor func testAFailedMoveToQEMUIsReported() async {
        let moves = QEMUConversions { _, _, _ in throw VitrineError.io("no") }
        do {
            try await moves.run(VMBundle(url: URL(fileURLWithPath: "/tmp/vitrine-none/box.vitrinevm")))
            XCTFail("no error")
        } catch { XCTAssertEqual(error as? VitrineError, .io("no")) }
        XCTAssertFalse(moves.isBusy)
    }
}
