import XCTest
import CryptoKit
@testable import VitrineVZ
import VitrineCore
import VitrineAgentHost

/// Installing viogpu3d in a Windows guest: the pinned download, the commands it runs in the guest,
/// and the driver disc when nothing reaches the guest.
final class Windows3DDriverTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("w3d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    /// Records what the install asks of the guest; answers exec with `exitCodes` in turn.
    private final class StubGuest: @unchecked Sendable {
        var commands: [String] = []
        var pushes: [(local: URL, guest: String)] = []
        var exitCodes: [Int]
        var unavailable = false
        init(exitCodes: [Int] = []) { self.exitCodes = exitCodes }

        var access: Windows3DDriver.GuestAccess {
            Windows3DDriver.GuestAccess(
                exec: { command, _ in
                    if self.unavailable { throw RemoteOpsError.unavailable("the guest agent isn't connected") }
                    self.commands.append(command)
                    return .init(exitCode: self.exitCodes.isEmpty ? 0 : self.exitCodes.removeFirst(), output: "pnputil said so")
                },
                push: { local, guest in
                    if self.unavailable { throw RemoteOpsError.unavailable("the guest agent isn't connected") }
                    self.pushes.append((local, guest))
                })
        }
    }

    private func driverFolder() throws -> URL {
        let d = tmp.appendingPathComponent("drivers/viogpu3d")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("inf".utf8).write(to: d.appendingPathComponent("viogpu3d.inf"))
        return d
    }

    private func install(_ guest: StubGuest, disc: @escaping @Sendable (URL) async throws -> Void = { _ in XCTFail("no disc expected") })
        async throws -> Windows3DDriver.InstallOutcome {
        try await Windows3DDriver.install(driver: try driverFolder(), guest: guest.access, addToDriverDisc: disc)
    }

    func testInstallCommandLine() async throws {
        XCTAssertEqual(Windows3DDriver.installCommand,
                       #"pnputil /add-driver C:\Windows\Temp\vitrine-viogpu3d\viogpu3d.inf /install"#)
        let guest = StubGuest()
        let outcome = try await install(guest)
        XCTAssertEqual(outcome, .installed(needsRestart: false))
        // The folder lands exactly at the path the command names (cleared first, so a second
        // install doesn't nest it one level deeper), and the command runs after the copy.
        XCTAssertEqual(guest.pushes.map(\.guest), [#"C:\Windows\Temp\vitrine-viogpu3d"#])
        XCTAssertEqual(guest.pushes.first?.local.lastPathComponent, "viogpu3d")
        XCTAssertEqual(guest.commands.last, Windows3DDriver.installCommand)
        XCTAssertEqual(guest.commands.count, 2)
        XCTAssertTrue(guest.commands[0].contains(#"rmdir /s /q "C:\Windows\Temp\vitrine-viogpu3d""#), guest.commands[0])
    }

    /// The driver goes into a running guest: a VM that isn't running is told to start, not handed
    /// the driver disc (with a virtio-win download) and "shut Windows down and start it again".
    func testInstallNeedsTheVMRunning() {
        let c = windows3D()
        XCTAssertNoThrow(try Windows3DDriver.checkCanInstall(c, running: true))
        XCTAssertThrowsError(try Windows3DDriver.checkCanInstall(c, running: false)) {
            XCTAssertEqual($0 as? VitrineError, .invalidConfig("start w first: the 3D driver is installed in the running guest"))
        }
        // Why it can't be installed at all comes first.
        var off = c
        off.display.acceleration3D = false
        XCTAssertThrowsError(try Windows3DDriver.checkCanInstall(off, running: false)) {
            XCTAssertEqual($0 as? VitrineError, .invalidConfig("turn 3D acceleration on first"))
        }
    }

    func testChecksumPinned() {
        XCTAssertEqual(Windows3DDriver.version, "0.6")
        XCTAssertEqual(Windows3DDriver.url.absoluteString,
                       "https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip")
        XCTAssertEqual(Windows3DDriver.sha256, "723131a1d0a8b7f01037b7efe3b6ac7b90f034734460885fba0edd7d8c75425f")
        XCTAssertEqual(Windows3DDriver.cacheDirectory(base: tmp).path, tmp.appendingPathComponent("windows/viogpu3d-0.6").path)
    }

    func testFallsBackToDriverDisc() async throws {
        let guest = StubGuest()
        guest.unavailable = true
        let added = Box<URL?>(nil)
        let outcome = try await install(guest, disc: { added.value = $0 })
        XCTAssertEqual(outcome, .addedToDriverDisc)
        XCTAssertEqual(added.value?.lastPathComponent, "viogpu3d")
        XCTAssertTrue(guest.commands.isEmpty)
    }

    func testRestartNeededOn3010() async throws {
        let outcome = try await install(StubGuest(exitCodes: [0, 3010]))
        XCTAssertEqual(outcome, .installed(needsRestart: true))
    }

    /// pnputil's output is in the guest's console code page (CP950 on zh-TW Windows arrives as
    /// mojibake), so messages carry only the exit code.
    func testOtherExitCodeFailsWithTheCodeOnly() async throws {
        do {
            _ = try await install(StubGuest(exitCodes: [0, 5]))
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("exit code 5"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("pnputil said so"), error.localizedDescription)
        }
    }

    /// pnputil exit codes: 0 installed, 3010 installed but wants a restart, 259 ("no devices
    /// updated") when the guest already has this driver, anything else an error.
    func testInstallExitCodeMapping() async throws {
        let expected: [(Int, Windows3DDriver.InstallOutcome?)] = [
            (0, .installed(needsRestart: false)), (3010, .installed(needsRestart: true)), (259, .alreadyInstalled),
            (1, nil), (5, nil),
        ]
        for (code, outcome) in expected {
            let got = try? await install(StubGuest(exitCodes: [0, code]))
            XCTAssertEqual(got, outcome, "exit code \(code)")
        }
    }

    // MARK: Turning 3D off

    private func windows3D() -> VMConfig {
        var c = VMConfig(name: "w", guestOS: .windows)
        c.backend = .qemu
        c.architecture = .aarch64
        c.display.basicFramebuffer = false
        c.display.acceleration3D = true
        return c
    }

    /// viogpu3d on the plain virtio-gpu device shows nothing (Step 0(c)): the next start uses
    /// Basic display, and the owner removes the driver once the agent connects, then turns Basic
    /// display off again for the start after that.
    func testTurningThreeDOffPlansUninstallAndBasicDisplay() async throws {
        var c = windows3D()
        c.setAcceleration3D(false)
        XCTAssertFalse(c.display.acceleration3D)
        XCTAssertTrue(c.display.basicFramebuffer)
        XCTAssertEqual(c.windows3DDriverRemovalPending, true)

        let guest = StubGuest()
        let saved = Box(c)
        let removed = try await Windows3DDriver.removeIfPending(c, exec: guest.access.exec) { change in try change(&saved.value) }
        XCTAssertTrue(removed)
        XCTAssertEqual(guest.commands, [Windows3DDriver.uninstallCommand])
        XCTAssertNil(saved.value.windows3DDriverRemovalPending)
        XCTAssertFalse(saved.value.display.acceleration3D)
        // The running VM was started with Basic display: it stays on until a stop that leaves no
        // saved state (see the next test), and the removal is recorded as done.
        XCTAssertTrue(saved.value.display.basicFramebuffer)
        XCTAssertEqual(saved.value.windows3DDriverRemoved, true)
    }

    /// A suspended VM keeps its devices (the saved state expects Basic display's ramfb), so Basic
    /// display only goes off at a stop that leaves no saved state, as ejecting media does.
    func testBasicDisplayGoesOffOnlyAtAStopWithoutASavedState() async throws {
        var c = windows3D()
        c.setAcceleration3D(false)
        let saved = Box(c)
        _ = try await Windows3DDriver.removeIfPending(c, exec: StubGuest().access.exec) { change in try change(&saved.value) }

        var suspended = saved.value
        XCTAssertFalse(suspended.finishWindows3DDriverRemovalAtStop(hasSavedState: true))
        XCTAssertEqual(suspended, saved.value, "a stop with a saved state changes nothing")

        var shutDown = saved.value
        XCTAssertTrue(shutDown.finishWindows3DDriverRemovalAtStop(hasSavedState: false))
        XCTAssertFalse(shutDown.display.basicFramebuffer)
        XCTAssertNil(shutDown.windows3DDriverRemoved)
        XCTAssertNil(shutDown.windows3DDriverRemovalPending)
        // Nothing left for later stops, and nothing for a removal still pending.
        XCTAssertFalse(shutDown.finishWindows3DDriverRemovalAtStop(hasSavedState: false))
        var pending = c
        XCTAssertFalse(pending.finishWindows3DDriverRemovalAtStop(hasSavedState: false))
        XCTAssertEqual(pending, c)
    }

    func testRemovalStateSurvivesSavingTheConfig() throws {
        var c = windows3D()
        c.setAcceleration3D(false)
        c.windows3DDriverRemoved = true
        c.windows3DDriverRemovalFailure = "the guest agent is too old"
        let back = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.windows3DDriverRemoved, true)
        XCTAssertEqual(back.windows3DDriverRemovalFailure, "the guest agent is too old")
        XCTAssertEqual(back, c)
    }

    /// Basic display that Vitrine turned on for the removal is not the user's: 3D can be turned on
    /// again directly (the driver is still installed, or Windows' plain display driver works with 3D).
    func testThreeDCanBeTurnedBackOnWhileBasicDisplayIsForcedForTheRemoval() async throws {
        var pending = windows3D()
        pending.setAcceleration3D(false)
        XCTAssertNil(pending.acceleration3DUnavailability)
        pending.setAcceleration3D(true)
        XCTAssertTrue(pending.display.acceleration3D)
        XCTAssertFalse(pending.display.basicFramebuffer)
        XCTAssertNil(pending.windows3DDriverRemovalPending)
        XCTAssertNil(pending.acceleration3DUnavailability)

        var removed = windows3D()
        removed.setAcceleration3D(false)
        let saved = Box(removed)
        _ = try await Windows3DDriver.removeIfPending(removed, exec: StubGuest().access.exec) { change in try change(&saved.value) }
        removed = saved.value
        XCTAssertNil(removed.acceleration3DUnavailability)
        removed.setAcceleration3D(true)
        XCTAssertTrue(removed.display.acceleration3D)
        XCTAssertFalse(removed.display.basicFramebuffer)
        XCTAssertNil(removed.windows3DDriverRemoved)

        // Basic display the user turned on still keeps 3D off.
        var users = windows3D()
        users.display.acceleration3D = false
        users.setBasicFramebuffer(true)
        XCTAssertEqual(users.acceleration3DUnavailability, .windowsBasicDisplay)
    }

    func testFailedUninstallKeepsBasicDisplayAndTheFlag() async throws {
        var c = windows3D()
        c.setAcceleration3D(false)
        let saved = Box(c)
        do {
            _ = try await Windows3DDriver.removeIfPending(c, exec: StubGuest(exitCodes: [1]).access.exec) { change in try change(&saved.value) }
            XCTFail("expected an error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("exit code 1"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("pnputil said so"), error.localizedDescription)
        }
        // Only the reason is kept, for Configuration's note.
        XCTAssertTrue(saved.value.windows3DDriverRemovalFailure?.contains("exit code 1") == true,
                      saved.value.windows3DDriverRemovalFailure ?? "nil")
        var expected = saved.value
        expected.windows3DDriverRemovalFailure = nil
        XCTAssertEqual(expected, c)
        // Unreachable: the flag and Basic display stay too; the next connection tries again.
        let away = StubGuest()
        away.unavailable = true
        do { _ = try await Windows3DDriver.removeIfPending(c, exec: away.access.exec) { change in try change(&saved.value) } } catch {}
        XCTAssertEqual(saved.value.windows3DDriverRemovalFailure, "the guest agent isn't connected")
        expected = saved.value
        expected.windows3DDriverRemovalFailure = nil
        XCTAssertEqual(expected, c)
        // A later success forgets the failure.
        _ = try await Windows3DDriver.removeIfPending(saved.value, exec: StubGuest().access.exec) { change in try change(&saved.value) }
        XCTAssertNil(saved.value.windows3DDriverRemovalFailure)
        XCTAssertNil(saved.value.windows3DDriverRemovalPending)
    }

    func testNothingPlannedUnlessAWindowsVMHad3DOn() async throws {
        var off = windows3D()
        off.display.acceleration3D = false
        off.setAcceleration3D(false)
        XCTAssertFalse(off.display.basicFramebuffer)
        XCTAssertNil(off.windows3DDriverRemovalPending)

        var linux = VMConfig(name: "l", guestOS: .linux)
        linux.display.acceleration3D = true
        linux.setAcceleration3D(false)
        XCTAssertFalse(linux.display.basicFramebuffer)
        XCTAssertNil(linux.windows3DDriverRemovalPending)

        let guest = StubGuest()
        let removed = try await Windows3DDriver.removeIfPending(off, exec: guest.access.exec) { _ in XCTFail("no change") }
        XCTAssertFalse(removed)
        XCTAssertTrue(guest.commands.isEmpty)

        // Turning 3D back on keeps the driver.
        var again = windows3D()
        again.setAcceleration3D(false)
        again.display.basicFramebuffer = false
        again.setAcceleration3D(true)
        XCTAssertNil(again.windows3DDriverRemovalPending)
    }

    /// The driver disc may carry viogpu3d (the fallback when nothing reached the guest), and the
    /// Basic display caption sends the user to its install.cmd: the off-path ejects it.
    func testTurningThreeDOffEjectsTheGeneratedDriverDisc() throws {
        let bundle = VMBundle(url: tmp.appendingPathComponent("w.vitrinevm"))
        try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
        let disc = bundle.resolve(VMConfig.driverDiscFileName)
        try Data("iso".utf8).write(to: disc)
        var c = windows3D()
        c.driverMedia = VMConfig.driverDiscFileName
        XCTAssertEqual(c.setAcceleration3D(false, in: bundle), VMConfig.driverDiscFileName)
        XCTAssertNil(c.driverMedia)
        XCTAssertFalse(FileManager.default.fileExists(atPath: disc.path))
        XCTAssertEqual(c.windows3DDriverRemovalPending, true)

        // Without a bundle (vitrinectl deletes the file once the config is saved): detached only.
        try Data("iso".utf8).write(to: disc)
        var detached = windows3D()
        detached.driverMedia = VMConfig.driverDiscFileName
        XCTAssertEqual(detached.setAcceleration3D(false, in: nil), VMConfig.driverDiscFileName)
        XCTAssertNil(detached.driverMedia)
        XCTAssertTrue(FileManager.default.fileExists(atPath: disc.path))

        // Nothing else is touched: no off-path (3D wasn't on), or a disc that isn't Vitrine's.
        var wasOff = windows3D()
        wasOff.display.acceleration3D = false
        wasOff.driverMedia = VMConfig.driverDiscFileName
        XCTAssertNil(wasOff.setAcceleration3D(false, in: bundle))
        XCTAssertEqual(wasOff.driverMedia, VMConfig.driverDiscFileName)
        var on = windows3D()
        on.display.acceleration3D = false
        on.driverMedia = VMConfig.driverDiscFileName
        XCTAssertNil(on.setAcceleration3D(true, in: bundle))
        XCTAssertEqual(on.driverMedia, VMConfig.driverDiscFileName)
        var own = windows3D()
        own.driverMedia = "/Users/x/my-drivers.iso"
        XCTAssertNil(own.setAcceleration3D(false, in: bundle))
        XCTAssertEqual(own.driverMedia, "/Users/x/my-drivers.iso")
        XCTAssertTrue(FileManager.default.fileExists(atPath: disc.path))

        // Turning 3D off again while the removal is still pending doesn't start the off-path: a
        // driver disc attached since (built without 3D) stays.
        var again = windows3D()
        again.setAcceleration3D(false)
        again.driverMedia = VMConfig.driverDiscFileName
        XCTAssertNil(again.setAcceleration3D(false, in: bundle))
        XCTAssertEqual(again.driverMedia, VMConfig.driverDiscFileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: disc.path))
        XCTAssertNil(again.setAcceleration3D(false, in: nil))
        XCTAssertEqual(again.driverMedia, VMConfig.driverDiscFileName)
        XCTAssertEqual(again.windows3DDriverRemovalPending, true)
    }

    /// `vitrinectl set --basic-display off` warns of a black screen while the removal is pending,
    /// but not when the same command turns 3D on again (the driver is wanted then).
    func testBasicDisplayOffWarningSkippedWhenThreeDGoesOn() {
        var c = windows3D()
        XCTAssertFalse(c.warnsTurningBasicDisplayOff(turning3DOn: false))
        c.setAcceleration3D(false)
        XCTAssertTrue(c.warnsTurningBasicDisplayOff(turning3DOn: false))
        XCTAssertFalse(c.warnsTurningBasicDisplayOff(turning3DOn: true))
    }

    /// Basic display the user turns on after the driver was removed is theirs: the next shutdown
    /// leaves it on. A removal still pending (or failed) is kept: viogpu3d is still installed.
    func testTurningBasicDisplayOnAfterTheRemovalKeepsItAtTheNextShutdown() async throws {
        var c = windows3D()
        c.setAcceleration3D(false)
        let saved = Box(c)
        _ = try await Windows3DDriver.removeIfPending(c, exec: StubGuest().access.exec) { change in try change(&saved.value) }
        var removed = saved.value
        XCTAssertEqual(removed.windows3DDriverRemoved, true)
        removed.setBasicFramebuffer(true)
        XCTAssertNil(removed.windows3DDriverRemoved)
        let before = removed
        XCTAssertFalse(removed.finishWindows3DDriverRemovalAtStop(hasSavedState: false))
        XCTAssertEqual(removed, before)
        XCTAssertTrue(removed.display.basicFramebuffer)

        var failed = windows3D()
        failed.setAcceleration3D(false)
        failed.windows3DDriverRemovalFailure = "the guest agent isn't connected"
        failed.setBasicFramebuffer(true)
        XCTAssertEqual(failed.windows3DDriverRemovalPending, true)
        XCTAssertEqual(failed.windows3DDriverRemovalFailure, "the guest agent isn't connected")
        XCTAssertTrue(failed.display.basicFramebuffer)
    }

    /// Discarding the saved state means the next start boots from disk: a finished removal turns
    /// Basic display off as a shutdown would (`vitrinectl discard-state`).
    func testDiscardingTheSavedStateFinishesTheRemoval() async throws {
        let bundle = VMBundle(url: tmp.appendingPathComponent("d.vitrinevm"))
        try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
        var c = windows3D()
        c.setAcceleration3D(false)
        let saved = Box(c)
        _ = try await Windows3DDriver.removeIfPending(c, exec: StubGuest().access.exec) { change in try change(&saved.value) }
        try bundle.saveConfig(saved.value)
        try Data("ram".utf8).write(to: bundle.qemuStateURL)
        XCTAssertTrue(bundle.hasSavedState)

        XCTAssertTrue(try bundle.discardSavedStateFinishingWindows3DDriverRemoval())
        XCTAssertFalse(bundle.hasSavedState)
        let after = try bundle.loadConfig()
        XCTAssertFalse(after.display.basicFramebuffer)
        XCTAssertNil(after.windows3DDriverRemoved)
        // A removal still pending stays (the driver is still there).
        var pending = windows3D()
        pending.setAcceleration3D(false)
        try bundle.saveConfig(pending)
        try Data("ram".utf8).write(to: bundle.qemuStateURL)
        XCTAssertFalse(try bundle.discardSavedStateFinishingWindows3DDriverRemoval())
        XCTAssertFalse(bundle.hasSavedState)
        XCTAssertEqual(try bundle.loadConfig().windows3DDriverRemovalPending, true)
        XCTAssertTrue(try bundle.loadConfig().display.basicFramebuffer)
    }

    /// A state file that survives the delete still expects Basic display's devices: the finished
    /// removal waits, as it does at a suspend.
    func testDiscardingKeepsBasicDisplayWhenTheStateSurvives() async throws {
        let bundle = VMBundle(url: tmp.appendingPathComponent("s.vitrinevm"))
        try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
        var c = windows3D()
        c.setAcceleration3D(false)
        let saved = Box(c)
        _ = try await Windows3DDriver.removeIfPending(c, exec: StubGuest().access.exec) { change in try change(&saved.value) }
        try bundle.saveConfig(saved.value)
        try Data("ram".utf8).write(to: bundle.qemuStateURL)
        // An immutable file can't be deleted.
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: bundle.qemuStateURL.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: bundle.qemuStateURL.path) }

        XCTAssertThrowsError(try bundle.discardSavedStateFinishingWindows3DDriverRemoval())
        XCTAssertTrue(bundle.hasSavedState)
        let after = try bundle.loadConfig()
        XCTAssertTrue(after.display.basicFramebuffer)
        XCTAssertEqual(after.windows3DDriverRemoved, true)
    }

    /// A guest reachable only by SSH never gets an agent: 120 s after a start without one, the
    /// owner tries the removal anyway (routed agent → SSH), once, in the same run only.
    func testRemovalWithoutAnAgentIsTriedLateInTheSameRun() {
        XCTAssertEqual(Windows3DDriver.removalWithoutAgentDelay, 120)
        var c = windows3D()
        c.setAcceleration3D(false)
        let tries = { (config: VMConfig, sameRun: Bool, running: Bool, agent: Bool) in
            Windows3DDriver.triesRemovalWithoutAgent(config, sameRun: sameRun, running: running, agentReadyThisRun: agent)
        }
        XCTAssertTrue(tries(c, true, true, false))
        XCTAssertFalse(tries(c, true, true, true), "the agent's own connection already tried")
        XCTAssertFalse(tries(c, false, true, false), "a later run arms its own")
        XCTAssertFalse(tries(c, true, false, false), "not running any more")
        XCTAssertFalse(tries(windows3D(), true, true, false), "nothing pending")
        var linux = c
        linux.guestOS = .linux
        XCTAssertFalse(tries(linux, true, true, false))
    }

    /// A removal that succeeds after the VM stopped finishes at once (the stop already ran);
    /// anything still live finishes at its own stop.
    func testLateRemovalFinishesOnlyOnceStopped() {
        typealias S = VirtualMachineController.RunState
        XCTAssertTrue(VirtualMachineController.finishesWindows3DDriverRemovalNow(state: S.stopped))
        XCTAssertTrue(VirtualMachineController.finishesWindows3DDriverRemovalNow(state: S.error))
        for live in [S.starting, .running, .paused, .suspending, .stopping, .suspended] {
            XCTAssertFalse(VirtualMachineController.finishesWindows3DDriverRemovalNow(state: live), live.rawValue)
        }
    }

    /// Turning Basic display off by hand while removal is pending means the user removed the
    /// driver themselves (as Configuration tells them to): the flag goes with it.
    func testTurningBasicDisplayOffByHandClearsThePendingRemoval() {
        var c = windows3D()
        c.setAcceleration3D(false)
        c.setBasicFramebuffer(false)
        XCTAssertFalse(c.display.basicFramebuffer)
        XCTAssertNil(c.windows3DDriverRemovalPending)
    }

    func testTurningBasicDisplayOnLeavesThePendingRemoval() {
        var c = windows3D()
        c.setAcceleration3D(false)
        c.setBasicFramebuffer(true)
        XCTAssertTrue(c.display.basicFramebuffer)
        XCTAssertEqual(c.windows3DDriverRemovalPending, true)
        // And without a pending removal, the switch is just the switch.
        var plain = windows3D()
        plain.display.acceleration3D = false
        plain.setBasicFramebuffer(true)
        XCTAssertTrue(plain.display.basicFramebuffer)
        XCTAssertNil(plain.windows3DDriverRemovalPending)
        plain.setBasicFramebuffer(false)
        XCTAssertFalse(plain.display.basicFramebuffer)
    }

    /// The verified removal (pnputil needs the published oemN.inf name, so it is looked up), sent
    /// encoded so cmd.exe's quoting can't touch it. Any error stops it with a non-zero exit: a
    /// non-terminating one would otherwise end in exit 0 with the driver still there.
    func testUninstallCommandRunsTheVerifiedScript() throws {
        XCTAssertEqual(Windows3DDriver.uninstallScript, #"""
            $ErrorActionPreference = 'Stop'
            $ProgressPreference = 'SilentlyContinue'
            Get-WindowsDriver -Online | ? OriginalFileName -like '*\viogpu3d.inf' | % { pnputil /delete-driver $_.Driver /uninstall /force }
            if (Get-WindowsDriver -Online | ? OriginalFileName -like '*\viogpu3d.inf') { exit 1 }
            """#)
        let prefix = "powershell -NoProfile -NonInteractive -EncodedCommand "
        XCTAssertTrue(Windows3DDriver.uninstallCommand.hasPrefix(prefix))
        let b64 = String(Windows3DDriver.uninstallCommand.dropFirst(prefix.count))
        let decoded = try XCTUnwrap(Data(base64Encoded: b64).flatMap { String(data: $0, encoding: .utf16LittleEndian) })
        XCTAssertEqual(decoded, Windows3DDriver.uninstallScript)
    }

    // MARK: Routing (agent, then SSH)

    /// A stand-in for the owner's control socket and for SSH, recording what each was asked.
    private final class StubRoute: @unchecked Sendable {
        var agent: VMControl.Response
        var sshAnswer: Result<(status: Int32, output: String), Error>
        var agentRequests: [VMControl.Request] = []
        var sshCommands: [String] = []
        var sshPushes: [String] = []
        init(agent: VMControl.Response, ssh: Result<(status: Int32, output: String), Error> = .success((0, ""))) {
            self.agent = agent; self.sshAnswer = ssh
        }
        func access(_ bundle: VMBundle) -> Windows3DDriver.GuestAccess {
            Windows3DDriver.GuestAccess.routed(bundle: bundle, send: { request, _ in
                self.agentRequests.append(request)
                return self.agent
            }, ssh: .init(run: { command, _ in
                self.sshCommands.append(command)
                return try self.sshAnswer.get()
            }, push: { _, guestPath in
                self.sshPushes.append(guestPath)
                if case .failure(let e) = self.sshAnswer { throw e }
            }))
        }
    }

    private var bundle: VMBundle { VMBundle(url: tmp.appendingPathComponent("w.vitrinevm")) }
    private static let noAgent = VMControl.Response(ok: false, error: "the guest agent is too old for this (no \"exec\")",
                                                    agentUnavailable: true)

    func testRoutedUsesTheAgentWhenItAnswers() async throws {
        let route = StubRoute(agent: .init(ok: true, via: "agent", exitCode: 3010, stdout: "out", stderr: "err"))
        let r = try await route.access(bundle).exec("pnputil x", 600)
        XCTAssertEqual(r, .init(exitCode: 3010, output: "outerr"))
        XCTAssertEqual(route.agentRequests.map(\.command), ["pnputil x"])
        XCTAssertEqual(route.agentRequests.first?.op, .exec)
        XCTAssertTrue(route.sshCommands.isEmpty)
    }

    /// Something reached the guest through the agent and failed: that is the answer, not SSH.
    func testRoutedAgentFailureAndTimeoutAreNotRetriedOverSSH() async throws {
        let failed = StubRoute(agent: .init(ok: false, error: "access denied", via: "agent"))
        do { _ = try await failed.access(bundle).exec("x", 60); XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("access denied"), error.localizedDescription)
        }
        let late = StubRoute(agent: .init(ok: true, via: "agent", exitCode: nil, timedOut: true))
        do { _ = try await late.access(bundle).exec("x", 60); XCTFail("expected an error") } catch {
            XCTAssertTrue(error.localizedDescription.contains("didn't finish in time"), error.localizedDescription)
        }
        XCTAssertTrue(failed.sshCommands.isEmpty)
        XCTAssertTrue(late.sshCommands.isEmpty)
    }

    /// ssh's own status keeps only 8 bits (3010 would read 194, 259 would read 3): over SSH the
    /// command prints its exit code on a last line, and that is what counts.
    func testSSHCommandPrintsItsExitCode() {
        XCTAssertEqual(Windows3DDriver.GuestAccess.sshCommand(Windows3DDriver.installCommand),
                       #"cmd /v:on /c "(pnputil /add-driver C:\Windows\Temp\vitrine-viogpu3d\viogpu3d.inf /install) & set "VITRINE_RC=!errorlevel!" & echo.& echo VITRINE_EXIT=!VITRINE_RC!""#)
        XCTAssertEqual(Windows3DDriver.GuestAccess.sshCommand(Windows3DDriver.clearCommand),
                       #"cmd /v:on /c "(if exist "C:\Windows\Temp\vitrine-viogpu3d" rmdir /s /q "C:\Windows\Temp\vitrine-viogpu3d") & set "VITRINE_RC=!errorlevel!" & echo.& echo VITRINE_EXIT=!VITRINE_RC!""#)
        XCTAssertEqual(Windows3DDriver.GuestAccess.sshCommand(Windows3DDriver.uninstallCommand),
                       #"cmd /v:on /c "("# + Windows3DDriver.uninstallCommand + #") & set "VITRINE_RC=!errorlevel!" & echo.& echo VITRINE_EXIT=!VITRINE_RC!""#)
    }

    /// Captured from a Windows 11 guest over SSH: powershell's CLIXML progress records on stderr
    /// end without a line break, so the marker followed them on the same line. It still counts.
    func testSSHResultReadsAMarkerAfterOutputWithoutALineBreak() throws {
        let captured = Data(base64Encoded:
            "IzwgQ0xJWE1MDQo8T2JqcyBWZXJzaW9uPSIxLjEuMC4xIiB4bWxucz0iaHR0cDovL3NjaGVtYXMubWljcm9zb2Z0LmNvbS9wb3dl"
            + "cnNoZWxsLzIwMDQvMDQiPjxPYmogUz0icHJvZ3Jlc3MiIFJlZklkPSIwIj48VE4gUmVmSWQ9IjAiPjxUPlN5c3RlbS5NYW5hZ2Vt"
            + "ZW50LkF1dG9tYXRpb24uUFNDdXN0b21PYmplY3Q8L1Q+PFQ+U3lzdGVtLk9iamVjdDwvVD48L1ROPjxNUz48STY0IE49IlNvdXJj"
            + "ZUlkIj4xPC9JNjQ+PFBSIE49IlJlY29yZCI+PEFWPu+/ve+/ve+/vWLvv73Hs8a80rLVpUjvv71L77+9xKRA77+977+977+9z6XO"
            + "oUM8L0FWPjxBST4wPC9BST48TmlsIC8+PFBJPi0xPC9QST48UEM+LTE8L1BDPjxUPkNvbXBsZXRlZDwvVD48U1I+LTE8L1NSPjxT"
            + "RD4gPC9TRD48L1BSPjwvTVM+PC9PYmo+PE9iaiBTPSJwcm9ncmVzcyIgUmVmSWQ9IjEiPjxUTlJlZiBSZWZJZD0iMCIgLz48TVM+"
            + "PEk2NCBOPSJTb3VyY2VJZCI+MjwvSTY0PjxQUiBOPSJSZWNvcmQiPjxBVj7vv73vv73vv71i77+9x7PGvNKy1aVI77+9S++/vcSk"
            + "QO+/ve+/ve+/vc+lzqFDPC9BVj48QUk+MDwvQUk+PE5pbCAvPjxQST4tMTwvUEk+PFBDPi0xPC9QQz48VD5Db21wbGV0ZWQ8L1Q+"
            + "PFNSPi0xPC9TUj48U0Q+IDwvU0Q+PC9QUj48L01TPjwvT2JqPjwvT2Jqcz5WSVRSSU5FX0VYSVQ9MA0K")!
        let output = String(decoding: captured, as: UTF8.self)
        XCTAssertTrue(output.hasSuffix("</Objs>VITRINE_EXIT=0\r\n"))
        let r = try Windows3DDriver.GuestAccess.sshResult(status: 0, output: output)
        XCTAssertEqual(r.exitCode, 0)
        XCTAssertTrue(r.output.hasSuffix("</Objs>"), String(r.output.suffix(40)))
        XCTAssertFalse(r.output.contains("VITRINE_EXIT="))

        let inline = try Windows3DDriver.GuestAccess.sshResult(status: 0, output: "progress</Objs>VITRINE_EXIT=3010 \r\n\r\n")
        XCTAssertEqual(inline, .init(exitCode: 3010, output: "progress</Objs>"))
        // Anything but whitespace after the number: not the wrapper's marker.
        let trailing = try Windows3DDriver.GuestAccess.sshResult(status: 0, output: "x VITRINE_EXIT=0 and more\r\n")
        XCTAssertNil(trailing.exitCode)
        let laterLine = try Windows3DDriver.GuestAccess.sshResult(status: 1, output: "VITRINE_EXIT=0\r\nmore\r\n")
        XCTAssertEqual(laterLine.exitCode, 1)
        XCTAssertThrowsError(try Windows3DDriver.GuestAccess.sshResult(status: 255, output: "echo VITRINE_EXIT=0 here"))
    }

    /// The `cmd /v:on` wrapper only suits commands without `!` or `^`, with balanced parentheses
    /// and an even number of `"` (see `sshCommand`).
    func testFixedCommandsSuitTheSSHWrapper() {
        for command in [Windows3DDriver.installCommand, Windows3DDriver.clearCommand, Windows3DDriver.uninstallCommand] {
            XCTAssertFalse(command.contains("!"), command)
            XCTAssertFalse(command.contains("^"), command)
            XCTAssertEqual(command.filter { $0 == "\"" }.count % 2, 0, command)
            var depth = 0
            for ch in command {
                if ch == "(" { depth += 1 }
                if ch == ")" { depth -= 1; XCTAssertGreaterThanOrEqual(depth, 0, command) }
            }
            XCTAssertEqual(depth, 0, command)
        }
    }

    func testRoutedFallsBackToSSHAndReadsThePrintedExitCode() async throws {
        let route = StubRoute(agent: Self.noAgent, ssh: .success((194, "pnputil says hi\r\nVITRINE_EXIT=3010\r\n")))
        let r = try await route.access(bundle).exec(Windows3DDriver.installCommand, 600)
        XCTAssertEqual(r, .init(exitCode: 3010, output: "pnputil says hi\r\n"))
        XCTAssertEqual(route.sshCommands, [Windows3DDriver.GuestAccess.sshCommand(Windows3DDriver.installCommand)])

        route.sshAnswer = .success((3, "VITRINE_EXIT=259\r\n"))
        let got1 = try await route.access(bundle).exec("x", 60).exitCode
        XCTAssertEqual(got1, 259)
        // A remote code whose low byte is 255 is the command's, not "ssh couldn't connect".
        route.sshAnswer = .success((255, "VITRINE_EXIT=255\r\n"))
        let got2 = try await route.access(bundle).exec("x", 60).exitCode
        XCTAssertEqual(got2, 255)
        route.sshAnswer = .success((255, "VITRINE_EXIT=511\r\n"))
        let got3 = try await route.access(bundle).exec("x", 60).exitCode
        XCTAssertEqual(got3, 511)
    }

    /// No printed code: 255 is ssh's own failure (nothing reached the guest), anything else is a
    /// failure with no code, never a success.
    func testSSHWithoutThePrintedCode() async throws {
        let route = StubRoute(agent: Self.noAgent, ssh: .success((255, "Connection refused")))
        do { _ = try await route.access(bundle).exec("x", 60); XCTFail("expected unavailable") } catch {
            guard case RemoteOpsError.unavailable(let m) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(m.contains("too old"), m)
            XCTAssertTrue(m.contains("Connection refused"), m)
        }
        route.sshAnswer = .success((0, "no marker"))
        let got4 = try await route.access(bundle).exec("x", 60)
        XCTAssertEqual(got4, .init(exitCode: nil, output: "no marker"))
        route.sshAnswer = .success((15, ""))
        let got5 = try await route.access(bundle).exec("x", 60).exitCode
        XCTAssertEqual(got5, 15)
    }

    /// SSH that never connected (no account, refused) means nothing reached the guest: the install
    /// goes to the driver disc; a copy that failed over SSH is SSH's answer.
    func testUnavailableOrFailureMapping() async throws {
        let none = StubRoute(agent: Self.noAgent, ssh: .failure(VitrineError.invalidConfig("no guest account")))
        do { _ = try await none.access(bundle).exec("x", 60); XCTFail("expected unavailable") } catch {
            guard case RemoteOpsError.unavailable = error else { return XCTFail("\(error)") }
        }
        let outcome = try await Windows3DDriver.install(driver: try driverFolder(), guest: none.access(bundle),
                                                        addToDriverDisc: { _ in })
        XCTAssertEqual(outcome, .addedToDriverDisc)

        let copy = StubRoute(agent: Self.noAgent, ssh: .failure(AgentInstaller.SSHError.commandFailed("scp: permission denied")))
        do { try await copy.access(bundle).push(tmp, "C:\\x"); XCTFail("expected a failure") } catch {
            XCTAssertTrue(error is RemoteRouting.Failure, "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("permission denied"), error.localizedDescription)
        }
        XCTAssertEqual(copy.sshPushes, ["C:\\x"])
    }

    /// The removal goes the install's way: agent first, SSH when the agent can't take it; when
    /// neither reaches the guest, the reason is kept for Configuration's note.
    func testRemovalUsesSSHWhenTheAgentIsTooOld() async throws {
        var c = windows3D()
        c.setAcceleration3D(false)
        let saved = Box(c)
        let route = StubRoute(agent: Self.noAgent, ssh: .success((0, "VITRINE_EXIT=0\r\n")))
        let removed = try await Windows3DDriver.removeIfPending(c, exec: route.access(bundle).exec) { change in try change(&saved.value) }
        XCTAssertTrue(removed)
        XCTAssertEqual(route.sshCommands, [Windows3DDriver.GuestAccess.sshCommand(Windows3DDriver.uninstallCommand)])
        XCTAssertEqual(saved.value.windows3DDriverRemoved, true)

        let neither = StubRoute(agent: Self.noAgent, ssh: .failure(AgentInstaller.SSHError.unreachable("no address")))
        let again = Box(c)
        do { _ = try await Windows3DDriver.removeIfPending(c, exec: neither.access(bundle).exec) { change in try change(&again.value) } } catch {}
        let reason = again.value.windows3DDriverRemovalFailure ?? ""
        XCTAssertTrue(reason.contains("too old") && reason.contains("no address"), reason)
        XCTAssertEqual(again.value.windows3DDriverRemovalPending, true)
    }

    // MARK: Download

    /// A tiny zip laid out like the release asset (`drivers/viogpu3d/viogpu3d.inf`).
    private func makeZip() throws -> (url: URL, sha: String) {
        let stage = tmp.appendingPathComponent("stage")
        let d = stage.appendingPathComponent("drivers/viogpu3d")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("[Version]\n".utf8).write(to: d.appendingPathComponent("viogpu3d.inf"))
        let zip = tmp.appendingPathComponent("viogpu3d.zip")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", stage.appendingPathComponent("drivers").path, zip.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let sha = SHA256.hash(data: try Data(contentsOf: zip)).map { String(format: "%02x", $0) }.joined()
        return (zip, sha)
    }

    func testDownloadIsVerifiedExtractedAndCached() async throws {
        let zip = try makeZip()
        let dir = tmp.appendingPathComponent("cache/viogpu3d-0.6")
        let driver = try await Windows3DDriver.ensureDownloaded(from: zip.url, sha256: zip.sha, into: dir, progress: { _ in })
        XCTAssertEqual(driver.path, dir.appendingPathComponent("drivers/viogpu3d").path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: driver.appendingPathComponent("viogpu3d.inf").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".complete").path))
        // Cached: the source is gone, yet the second call answers from the cache.
        try FileManager.default.removeItem(at: zip.url)
        let again = try await Windows3DDriver.ensureDownloaded(from: zip.url, sha256: zip.sha, into: dir, progress: { _ in })
        XCTAssertEqual(again, driver)
    }

    func testDamagedDownloadIsRefusedAndRemoved() async throws {
        let zip = try makeZip()
        let dir = tmp.appendingPathComponent("cache/viogpu3d-0.6")
        do {
            _ = try await Windows3DDriver.ensureDownloaded(from: zip.url, sha256: String(repeating: "0", count: 64),
                                                            into: dir, progress: { _ in })
            XCTFail("expected a checksum error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("checksum"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, [], "the .part and .tmp are removed too")
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
