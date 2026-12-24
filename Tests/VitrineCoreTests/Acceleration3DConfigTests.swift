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
                       "3D needs the QEMU backend; move the VM to QEMU first (vitrinectl convert)")
        XCTAssertEqual(config(.windows, backend: .qemu, media: "win.iso").acceleration3DUnavailability,
                       .windowsSetup)
        XCTAssertEqual(VMConfig.Acceleration3DUnavailability.windowsSetup.message, "turn 3D on after Windows setup has finished")
        XCTAssertNil(config(.linux, backend: .qemu, arch: .aarch64).acceleration3DUnavailableReason)
        XCTAssertNil(config(.windows, backend: .qemu, arch: .aarch64).acceleration3DUnavailability)
    }

    /// Windows on QEMU arm64 may have 3D like Linux, still after setup and without Basic display.
    func testWindowsOnQEMUArmIsEligible() throws {
        let w = config(.windows, backend: .qemu, arch: .aarch64)
        XCTAssertNil(w.acceleration3DUnavailability)
        XCTAssertNil(w.acceleration3DUnavailableReason)
        XCTAssertEqual(config(.windows, backend: .qemu, media: "win.iso").acceleration3DUnavailability, .windowsSetup)
        // Architecture still comes first.
        XCTAssertEqual(config(.windows, backend: .qemu, arch: .x86_64).acceleration3DUnavailability, .x86Guest)
        var on = w
        on.display.acceleration3D = true
        XCTAssertNoThrow(try on.validate())
    }

    func testBasicDisplayWindowsRejects3D() throws {
        var c = config(.windows, backend: .qemu, arch: .aarch64)
        c.display.basicFramebuffer = true
        XCTAssertEqual(c.acceleration3DUnavailability, .windowsBasicDisplay)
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
            XCTAssertEqual($0 as? VitrineError, .invalidConfig("3D needs the QEMU backend; move the VM to QEMU first (vitrinectl convert)"))
        }
        var ok = config(.linux, backend: .qemu, arch: .aarch64)
        ok.display.acceleration3D = true
        XCTAssertNoThrow(try ok.validate())
    }
}
