import XCTest
@testable import VitrineQEMU
@testable import VitrineCore

final class Runtime3DTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rt3d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    /// Writes a fake runtime under `root`: an executable `bin/qemu-system-aarch64`, optionally the marker.
    @discardableResult
    private func makeRuntime(_ root: URL, binary: Bool = true, marker: Bool = false) throws -> URL {
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        if binary {
            let q = bin.appendingPathComponent("qemu-system-aarch64")
            try Data("#!/bin/sh\n".utf8).write(to: q)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: q.path)
        }
        if marker { try Data().write(to: root.appendingPathComponent(".complete")) }
        return root
    }

    func testLocatePrefersOverride() throws {
        let base = tmp.appendingPathComponent("base")
        try makeRuntime(Runtime3D.installDirectory(base: base), marker: true)   // valid install too
        let override = try makeRuntime(tmp.appendingPathComponent("override"))   // no marker needed
        let found = Runtime3D.locate(environment: ["VITRINE_QEMU3D_PREFIX": override.path], installBase: base)
        XCTAssertEqual(found?.root.standardizedFileURL.path, override.standardizedFileURL.path)
        XCTAssertEqual(found?.qemu.lastPathComponent, "qemu-system-aarch64")
    }

    func testInvalidOverrideDoesNotFallBackToInstall() throws {
        let base = tmp.appendingPathComponent("base")
        try makeRuntime(Runtime3D.installDirectory(base: base), marker: true)
        let bad = try makeRuntime(tmp.appendingPathComponent("bad"), binary: false)
        XCTAssertNil(Runtime3D.locate(environment: ["VITRINE_QEMU3D_PREFIX": bad.path], installBase: base))
    }

    func testLocateNeedsCompleteMarker() throws {
        let base = tmp.appendingPathComponent("base")
        let dir = Runtime3D.installDirectory(base: base)
        XCTAssertEqual(dir, base.appendingPathComponent(Runtime3D.version))
        try makeRuntime(dir)
        // Installed but without the marker: not usable.
        XCTAssertNil(Runtime3D.locate(environment: [:], installBase: base))
        try Data().write(to: dir.appendingPathComponent(Runtime3D.completeMarker))
        XCTAssertEqual(Runtime3D.locate(environment: [:], installBase: base)?.root.standardizedFileURL.path,
                       dir.standardizedFileURL.path)
    }

    func testLocateRejectsMissingBinary() throws {
        let base = tmp.appendingPathComponent("base")
        let override = try makeRuntime(tmp.appendingPathComponent("o"), binary: false, marker: true)
        let env = ["VITRINE_QEMU3D_PREFIX": override.path]
        XCTAssertNil(Runtime3D.locate(environment: env, installBase: base))
        // A non-executable file is no better.
        let q = override.appendingPathComponent("bin/qemu-system-aarch64")
        try Data("x".utf8).write(to: q)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: q.path)
        XCTAssertNil(Runtime3D.locate(environment: env, installBase: base))
    }

    private let root = URL(fileURLWithPath: "/R")
    private var rt: Runtime3D { Runtime3D(root: root) }
    private let dxmt = "/R/Frameworks/dxmt-native.framework/Versions/A/dxmt-native"

    func testPaths() {
        XCTAssertEqual(rt.qemu.path, "/R/bin/qemu-system-aarch64")
        XCTAssertEqual(rt.renderServer.path, "/R/bin/virgl_render_server")
        XCTAssertEqual(rt.frameworks.path, "/R/Frameworks")
        XCTAssertEqual(rt.moltenVKICD.path, "/R/share/vulkan/icd.d/MoltenVK_icd.json")
        XCTAssertEqual(rt.dxmtNative.path, dxmt)
    }

    func testLinuxEnvironmentHasNoNeptune() {
        let env = rt.processEnvironment(guest: .linux, base: [:])
        XCTAssertEqual(env["ANGLE_DEFAULT_PLATFORM"], "metal")
        XCTAssertEqual(env["VK_DRIVER_FILES"], "/R/share/vulkan/icd.d/MoltenVK_icd.json")
        XCTAssertEqual(env["RENDER_SERVER_EXEC_PATH"], "/R/bin/virgl_render_server")
        XCTAssertTrue(env.keys.filter { $0.hasPrefix("NPT_") }.isEmpty)
    }

    func testWindowsEnvironmentPointsAllNPTPathsAtDXMT() {
        let env = rt.processEnvironment(guest: .windows, base: [:])
        XCTAssertEqual(env["NPT_BACKEND"], "dxmt")
        XCTAssertEqual(env["NPT_D3D11_LIBRARY_PATH"], dxmt)
        XCTAssertEqual(env["NPT_D3D12_LIBRARY_PATH"], dxmt)
        XCTAssertEqual(env["NPT_DXGI_LIBRARY_PATH"], dxmt)
        XCTAssertEqual(env["RENDER_SERVER_EXEC_PATH"], "/R/bin/virgl_render_server")
        XCTAssertEqual(env["ANGLE_DEFAULT_PLATFORM"], "metal")
    }

    /// DXMT writes `<exe>_dxmt.log` into DXMT_LOG_PATH, else into the working directory (wherever
    /// `vitrinectl run` was typed): Windows guests point it at the VM's folder, or turn it off.
    func testWindowsDXMTLogGoesToTheVMFolder() {
        let vm = URL(fileURLWithPath: "/VMs/w.vitrinevm", isDirectory: true)
        XCTAssertEqual(rt.processEnvironment(guest: .windows, base: [:], logDirectory: vm)["DXMT_LOG_PATH"], "/VMs/w.vitrinevm/")
        XCTAssertEqual(rt.processEnvironment(guest: .windows, base: [:], logDirectory: nil)["DXMT_LOG_PATH"], "none")
        XCTAssertEqual(rt.processEnvironment(guest: .windows, base: ["DXMT_LOG_PATH": "/elsewhere"], logDirectory: vm)["DXMT_LOG_PATH"],
                       "/VMs/w.vitrinevm/")
        XCTAssertNil(rt.processEnvironment(guest: .linux, base: [:], logDirectory: vm)["DXMT_LOG_PATH"])
    }

    func testEnvironmentKeepsBase() {
        let env = rt.processEnvironment(guest: .linux, base: ["PATH": "/usr/bin", "HOME": "/h"])
        XCTAssertEqual(env["PATH"], "/usr/bin")
        XCTAssertEqual(env["HOME"], "/h")
    }

    func testConstants() {
        XCTAssertEqual(Runtime3D.version, "0.1.1")
        XCTAssertEqual(Runtime3D.archiveSHA256, "92d136eb5755bdbda2fda7f747f7030e65af67aef1a3c3ceda0d60a0b5b980b6")
        XCTAssertEqual(Runtime3D.downloadURL.absoluteString,
                       "https://github.com/cioufong/vitrine/releases/download/runtime3d-0.1.1/vitrine-runtime3d-0.1.1-arm64.tar.gz")
    }
}
