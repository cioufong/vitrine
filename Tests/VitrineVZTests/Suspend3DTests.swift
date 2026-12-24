import XCTest
import VitrineCore
@testable import VitrineQEMU
@testable import VitrineVZ

/// QEMU's virgl (3D acceleration) blocks migration, so a 3D VM can never be suspended. Every way of
/// asking must say so at once and leave the VM running as it was, with nothing unplugged.
@MainActor
final class Suspend3DTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-suspend3d-\(UUID())")
        let fm = FileManager.default
        // A stand-in QEMU installation: QEMUEnvironment.detect only checks that the files exist.
        try fm.createDirectory(at: root.appendingPathComponent("qemu/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("qemu/share/qemu"), withIntermediateDirectories: true)
        let exe = root.appendingPathComponent("qemu/bin/qemu-system-aarch64")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try Data().write(to: root.appendingPathComponent("qemu/share/qemu/edk2-aarch64-code.fd"))
        setenv("VITRINE_QEMU_PREFIX", root.appendingPathComponent("qemu").path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("VITRINE_QEMU_PREFIX")
        try? FileManager.default.removeItem(at: root)
    }

    /// A controller running a QEMU machine with `threeD`, with a read-only USB image attached
    /// (which a suspend would unplug first), or a writable one (which blocks a suspend until ejected).
    private func runningController(threeD: Bool, writableDrive: Bool = false) throws -> VirtualMachineController {
        var config = VMConfig(name: "g", guestOS: .linux, cpuCount: 2, memoryMiB: 2048)
        config.backend = .qemu
        config.architecture = .aarch64
        config.disks = [.init(path: "disk.img")]
        config.display.acceleration3D = threeD
        let bundle = try VMBundle.create(at: root.appendingPathComponent("g-\(UUID().uuidString.prefix(6)).vitrinevm"), config: config)
        let controller = try VirtualMachineController(bundle: bundle)
        controller.qemu = try QEMUMachine(bundle: bundle, config: config)
        controller.state = .running
        controller.usbAttachments = [AttachedUSB(id: "usb1", attachment: .image(path: "/tmp/ro.img", readOnly: !writableDrive))]
        return controller
    }

    func testSuspendOfA3DVMIsRefusedAndKeepsItRunning() async throws {
        let c = try runningController(threeD: true)
        do {
            try await c.suspend()
            XCTFail("a 3D VM can't be suspended")
        } catch {
            XCTAssertEqual(error as? VitrineError, .unsupported("this VM can't be suspended: \(QEMUMachine.suspendRefusal3D)"))
        }
        XCTAssertEqual(c.state, .running)
        XCTAssertEqual(c.usbAttachments.map(\.id), ["usb1"], "nothing was unplugged")
        XCTAssertNil(c.lastError)
        XCTAssertFalse(c.bundle.hasSavedState)
    }

    /// Forced off while it is being suspended, the VM is free at once. What is left of the suspend must not end
    /// the run a second time: the lock may be an export's by then, in this same process.
    func testASuspendThatWasForcedOffLeavesTheLockToOthers() async throws {
        let c = try runningController(threeD: false)
        let bundle = c.bundle
        var taken = false
        let watch = c.$state.sink { state in
            guard state == .suspending, !taken else { return }
            taken = true
            c.qemu = nil // as `forceStop` leaves it
            do { try bundle.acquireRunLock(role: .operation) } catch { XCTFail("\(error)") }
        }
        defer { watch.cancel() }
        do { try await c.suspend(); XCTFail("there is no QEMU to suspend") } catch {}
        XCTAssertTrue(taken)
        XCTAssertTrue(bundle.holdsRunLock)
        XCTAssertNil(c.lastError)
        bundle.releaseRunLock()
    }

    /// A suspend that was forced off may fail late: then the files may be those of a run that came after it.
    func testAnUnfinishedSaveIsRemovedUnlessAnotherRunCameAfterIt() async throws {
        let c = try runningController(threeD: false)
        c.qemu = nil
        c.state = .stopped
        let files = [c.bundle.savedStateURL, c.bundle.savedStateUSBMarkerURL, c.bundle.savedStateSpiceMarkerURL, c.bundle.suspendedUSBURL,
                     c.bundle.suspendedGatewayURL]
        func write() throws { for file in files { try Data("x".utf8).write(to: file) } }
        func left() -> Int { files.filter { FileManager.default.fileExists(atPath: $0.path) }.count }

        try write()
        c.refreshSavedState()
        XCTAssertEqual(c.state, .suspended)
        c.removeUnfinishedSave(ofRun: c.runs)
        XCTAssertEqual(left(), 0)
        XCTAssertEqual(c.state, .stopped)
        XCTAssertFalse(c.bundle.holdsRunLock)

        // Somebody else has the VM now.
        try write()
        try c.bundle.acquireRunLock(role: .operation)
        c.removeUnfinishedSave(ofRun: c.runs)
        XCTAssertEqual(left(), files.count)
        c.bundle.releaseRunLock()
        for file in files { try FileManager.default.removeItem(at: file) }

        // Another run came and ended.
        let old = c.runs
        do { try await c.start(); XCTFail("the VM has no disk") } catch {}
        XCTAssertFalse(c.bundle.holdsRunLock)
        try write()
        c.removeUnfinishedSave(ofRun: old)
        XCTAssertEqual(left(), files.count)
    }

    func testControlSocketRefusesSuspendOfA3DVMAtOnce() async throws {
        let c = try runningController(threeD: true)
        var asked = false
        c.lifecycleRequestHandler = { _ in asked = true }
        let r = await c.handleControl(.init(op: .suspend))
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.refused, true, "vitrinectl reports a refusal at once instead of waiting for a stop")
        XCTAssertEqual(r.error, QEMUMachine.suspendRefusal3D)
        XCTAssertFalse(asked, "the suspend was never started")
        XCTAssertEqual(c.state, .running)
    }

    /// With a writable drive attached, a 3D VM is still told about 3D: ejecting wouldn't help.
    func testThreeDReasonComesBeforeTheDriveCheck() async throws {
        let c = try runningController(threeD: true, writableDrive: true)
        let r = await c.handleControl(.init(op: .suspend))
        XCTAssertEqual(r.error, QEMUMachine.suspendRefusal3D)
        do { try await c.suspend(); XCTFail("refused") } catch {
            XCTAssertEqual(error as? VitrineError, .unsupported("this VM can't be suspended: \(QEMUMachine.suspendRefusal3D)"))
        }
    }

    func testQuittingShutsA3DVMDown() throws {
        XCTAssertTrue(try runningController(threeD: true).shutsDownOnQuit)
        XCTAssertNotNil(try runningController(threeD: true).suspendUnsupportedReason)
    }

    func testA2DVMIsNotRefusedFor3D() throws {
        let c = try runningController(threeD: false)
        XCTAssertNil(c.suspendUnsupportedReason)
        XCTAssertFalse(c.shutsDownOnQuit)
    }

    /// The run decides, not the saved toggle: a VM started without 3D whose config now says 3D
    /// (toggled while running elsewhere) can still be suspended.
    func testRunConfigWinsOverSavedToggle() throws {
        let c = try runningController(threeD: false)
        _ = try c.updateConfig(validating: false) { $0.display.acceleration3D = true }
        XCTAssertNil(c.suspendUnsupportedReason)
    }
}
