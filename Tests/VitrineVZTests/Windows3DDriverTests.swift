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
        XCTAssertFalse(saved.value.display.basicFramebuffer)
        XCTAssertNil(saved.value.windows3DDriverRemovalPending)
        XCTAssertFalse(saved.value.display.acceleration3D)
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
        XCTAssertEqual(saved.value, c)
        // Unreachable: nothing changes either; the next connection tries again.
        let away = StubGuest()
        away.unavailable = true
        do { _ = try await Windows3DDriver.removeIfPending(c, exec: away.access.exec) { change in try change(&saved.value) } } catch {}
        XCTAssertEqual(saved.value, c)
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
            Get-WindowsDriver -Online | ? OriginalFileName -like '*\viogpu3d.inf' | % { pnputil /delete-driver $_.Driver /uninstall /force }
            if (Get-WindowsDriver -Online | ? OriginalFileName -like '*\viogpu3d.inf') { exit 1 }
            """#)
        let prefix = "powershell -NoProfile -NonInteractive -EncodedCommand "
        XCTAssertTrue(Windows3DDriver.uninstallCommand.hasPrefix(prefix))
        let b64 = String(Windows3DDriver.uninstallCommand.dropFirst(prefix.count))
        let decoded = try XCTUnwrap(Data(base64Encoded: b64).flatMap { String(data: $0, encoding: .utf16LittleEndian) })
        XCTAssertEqual(decoded, Windows3DDriver.uninstallScript)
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
