import XCTest
@testable import VitrineQEMU
@testable import VitrineCore

/// How a 3D VM is launched: which QEMU, with what environment, which display socket.
final class QEMUMachine3DTests: XCTestCase {
    let env = QEMUEnvironment(binDirectory: URL(fileURLWithPath: "/q/bin"), shareDirectory: URL(fileURLWithPath: "/q/share"))
    let runtime = Runtime3D(root: URL(fileURLWithPath: "/rt", isDirectory: true))
    let base = ["PATH": "/usr/bin", "HOME": "/Users/x"]
    let sockets = QEMUSockets(directory: URL(fileURLWithPath: "/tmp/s"))

    func config(_ os: VMConfig.GuestOS = .linux, threeD: Bool) -> VMConfig {
        var c = VMConfig(name: "vm", guestOS: os, cpuCount: 4, memoryMiB: 8192)
        c.backend = .qemu; c.architecture = .aarch64; c.disks = [.init(path: "disk.img")]
        c.display.acceleration3D = threeD
        return c
    }

    func testPlanWithout3DIsHomebrewQEMU() throws {
        // A runtime being installed changes nothing for a VM without 3D.
        let plan = try QEMUMachine.launchPlan(config: config(threeD: false), env: env, runtime: runtime, base: base)
        XCTAssertEqual(plan.executable, env.system(.aarch64))
        XCTAssertEqual(plan.environment, base)
        XCTAssertNil(plan.workingDirectory)
        XCTAssertEqual(try QEMUMachine.launchPlan(config: config(threeD: false), env: env, runtime: nil, base: base), plan)
    }

    func testPlanWith3DUsesRuntimeAndEnvironment() throws {
        let plan = try QEMUMachine.launchPlan(config: config(threeD: true), env: env, runtime: runtime, base: base)
        XCTAssertEqual(plan.executable, runtime.qemu)
        XCTAssertEqual(plan.executable.path, "/rt/bin/qemu-system-aarch64")
        XCTAssertEqual(plan.environment, runtime.processEnvironment(guest: .linux, base: base))
        XCTAssertEqual(plan.environment["PATH"], "/usr/bin")
        XCTAssertEqual(plan.environment["ANGLE_DEFAULT_PLATFORM"], "metal")
        XCTAssertNil(plan.environment["NPT_BACKEND"])
        // libepoxy and friends load through @rpath (Task 2): no working directory needed.
        XCTAssertNil(plan.workingDirectory)

        let folder = URL(fileURLWithPath: "/VMs/vm.vitrinevm", isDirectory: true)
        let win = try QEMUMachine.launchPlan(config: config(.windows, threeD: true), env: env, runtime: runtime, base: base,
                                             logDirectory: folder)
        XCTAssertEqual(win.environment["NPT_BACKEND"], "dxmt")
        XCTAssertEqual(win.environment["DXMT_LOG_PATH"], folder.path + "/")
        XCTAssertEqual(win.environment, runtime.processEnvironment(guest: .windows, base: base, logDirectory: folder))
    }

    func testPlanWith3DButNoRuntimeThrowsTheFix() {
        XCTAssertThrowsError(try QEMUMachine.launchPlan(config: config(threeD: true), env: env, runtime: nil, base: base)) {
            XCTAssertEqual($0 as? VitrineError, .unsupported(
                "the 3D runtime \(Runtime3D.version) isn't installed — turn 3D acceleration off and on again in Configuration ▸ Hardware ▸ Graphics, or run `vitrinectl set \"vm\" --3d on`, to download it (or set VITRINE_QEMU3D_PREFIX)"))
        }
    }

    func testStartupSocketsFor3D() {
        let s = QEMUMachine.startupSockets(config: config(threeD: true), sockets: sockets)
        XCTAssertEqual(s.display, sockets.spice)
        XCTAssertTrue(s.stale.contains(sockets.spice))
        XCTAssertTrue(s.stale.contains(sockets.spiceSurfaceIDFile))
        XCTAssertTrue(s.stale.contains(sockets.vnc))
        XCTAssertTrue(s.stale.contains(sockets.qmp))
    }

    func testStartupSocketsWithout3D() {
        let s = QEMUMachine.startupSockets(config: config(threeD: false), sockets: sockets)
        XCTAssertEqual(s.display, sockets.vnc)
        // A 3D run's leftovers go too: the next run may be either kind.
        XCTAssertTrue(s.stale.contains(sockets.spice))
        XCTAssertTrue(s.stale.contains(sockets.spiceSurfaceIDFile))
        for u in [sockets.qmp, sockets.qmpTools, sockets.vnc, sockets.agent, sockets.tpm, sockets.sshPortFile,
                  sockets.agentPortFile, sockets.serial] {
            XCTAssertTrue(s.stale.contains(u), u.lastPathComponent)
        }
    }

    func testSurfaceIDFileRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sid-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = QEMUSockets(directory: dir)
        XCTAssertEqual(s.spiceSurfaceIDFile.lastPathComponent, "spice-surface-id")
        XCTAssertNil(QEMUMachine.readSurfaceID(s))
        QEMUMachine.writeSurfaceID(0xDEAD_BEEF, s)
        XCTAssertEqual(QEMUMachine.readSurfaceID(s), 0xDEAD_BEEF)
        try Data("garbage".utf8).write(to: s.spiceSurfaceIDFile)
        XCTAssertNil(QEMUMachine.readSurfaceID(s))
    }

    /// spice-server takes one client and evicts the previous one: resizing a running 3D VM (its
    /// spice.sock exists) from outside must not open a display connection, only ask the owner.
    func testSetDisplaySizeOfARunning3DVMAsksOnlyTheOwner() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vm-\(UUID().uuidString).vitrinevm")
        let bundle = try VMBundle.create(at: dir, config: config(threeD: true))
        let sockets = QEMUSockets(directory: bundle.socketDirectory)
        try FileManager.default.createDirectory(at: bundle.socketDirectory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: sockets.spice.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: bundle.socketDirectory)
        }
        do {
            _ = try await QEMUMachine.setDisplaySize(bundle: bundle, width: 1280, height: 800)
            XCTFail("expected the missing owner to be reported")
        } catch {
            // No owner listening: the control socket is what failed, not a VNC or SPICE connection.
            XCTAssertTrue(error.localizedDescription.contains("no control socket"), error.localizedDescription)
        }
    }
}
