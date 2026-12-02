import Foundation
import XCTest
@testable import VitrineCore

final class Acceleration3DConfigTests: XCTestCase {
    private func config(_ os: VMConfig.GuestOS, backend: VMConfig.Backend? = nil,
                        arch: VMConfig.Architecture? = nil, media: String? = nil) -> VMConfig {
        var c = VMConfig(name: "T", guestOS: os, cpuCount: 1, memoryMiB: 4096)
        c.disks = [.init(path: "disk.img")]
        c.backend = backend
        c.architecture = arch
        c.installMedia = media
        return c
    }

    func testDefaultsOff() {
        XCTAssertFalse(VMConfig.DisplayConfig().acceleration3D)
    }

    func testMissingKeyDecodesOff() throws {
        let d = try JSONDecoder().decode(VMConfig.DisplayConfig.self, from: Data(#"{"widthPixels":1920}"#.utf8))
        XCTAssertFalse(d.acceleration3D)
    }

    func testRoundTrip() throws {
        var d = VMConfig.DisplayConfig()
        d.acceleration3D = true
        let back = try JSONDecoder().decode(VMConfig.DisplayConfig.self, from: JSONEncoder().encode(d))
        XCTAssertTrue(back.acceleration3D)
        XCTAssertEqual(back, d)
    }

    func testReasons() {
        XCTAssertEqual(config(.macOS).acceleration3DUnavailableReason, "macOS guests already have Metal acceleration")
        XCTAssertEqual(config(.linux, backend: .qemu, arch: .x86_64).acceleration3DUnavailableReason,
                       "3D acceleration needs an Arm (aarch64) guest")
        XCTAssertEqual(config(.linux, backend: .vz).acceleration3DUnavailableReason,
                       "3D needs the QEMU backend; create the VM on QEMU")
        XCTAssertEqual(config(.windows, backend: .qemu, media: "win.iso").acceleration3DUnavailability(windows3D: true),
                       .windowsSetup)
        XCTAssertEqual(VMConfig.Acceleration3DUnavailability.windowsSetup.message, "turn 3D on after Windows setup has finished")
        XCTAssertNil(config(.linux, backend: .qemu, arch: .aarch64).acceleration3DUnavailableReason)
        XCTAssertNil(config(.windows, backend: .qemu, arch: .aarch64).acceleration3DUnavailability(windows3D: true))
    }

    /// Windows 3D waits for the driver installer (Task 12); VITRINE_3D_WINDOWS=1 is the developer override.
    func testWindowsUnavailableWithoutOverride() throws {
        unsetenv("VITRINE_3D_WINDOWS")
        let w = config(.windows, backend: .qemu, arch: .aarch64)
        XCTAssertFalse(VMConfig.windows3DEnabled)
        XCTAssertEqual(w.acceleration3DUnavailability, .windowsNotYet)
        XCTAssertEqual(w.acceleration3DUnavailableReason, "Windows 3D acceleration arrives with the 3D driver installer.")
        XCTAssertEqual(config(.windows, backend: .qemu, media: "win.iso").acceleration3DUnavailability, .windowsNotYet)
        // Architecture still comes first.
        XCTAssertEqual(config(.windows, backend: .qemu, arch: .x86_64).acceleration3DUnavailability, .x86Guest)
        var on = w
        on.display.acceleration3D = true
        XCTAssertThrowsError(try on.validate()) {
            XCTAssertEqual($0 as? VitrineError, .invalidConfig("Windows 3D acceleration arrives with the 3D driver installer."))
        }

        setenv("VITRINE_3D_WINDOWS", "1", 1)
        defer { unsetenv("VITRINE_3D_WINDOWS") }
        XCTAssertTrue(VMConfig.windows3DEnabled)
        XCTAssertNil(w.acceleration3DUnavailability)
        XCTAssertNoThrow(try on.validate())
    }

    func testBasicDisplayWindowsRejects3D() throws {
        var c = config(.windows, backend: .qemu, arch: .aarch64)
        c.display.basicFramebuffer = true
        XCTAssertEqual(c.acceleration3DUnavailability(windows3D: true), .windowsBasicDisplay)
        XCTAssertEqual(VMConfig.Acceleration3DUnavailability.windowsBasicDisplay.message,
                       "turn off Basic display after installing the virtio drivers")
        // Linux has no such driver issue.
        var l = config(.linux, backend: .qemu, arch: .aarch64)
        l.display.basicFramebuffer = true
        XCTAssertNil(l.acceleration3DUnavailableReason)
    }

    func testValidateRejectsWhenUnavailable() throws {
        var c = config(.linux, backend: .vz)
        XCTAssertNoThrow(try c.validate())
        c.display.acceleration3D = true
        XCTAssertThrowsError(try c.validate()) {
            XCTAssertEqual($0 as? VitrineError, .invalidConfig("3D needs the QEMU backend; create the VM on QEMU"))
        }
        var ok = config(.linux, backend: .qemu, arch: .aarch64)
        ok.display.acceleration3D = true
        XCTAssertNoThrow(try ok.validate())
    }
}
