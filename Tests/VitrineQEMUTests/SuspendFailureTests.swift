import XCTest
@testable import VitrineQEMU
import VitrineCore

/// A suspend that fails at its very first QMP command (the status query) must still go through
/// recovery, so the owner learns what state the backend is in instead of getting none at all.
final class SuspendFailureTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-suspend-\(UUID())")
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

    func testStatusQueryFailureStillReportsARecoveryState() async throws {
        var config = VMConfig(name: "q", guestOS: .linux, cpuCount: 2, memoryMiB: 2048)
        config.backend = .qemu
        let bundle = try VMBundle.create(at: root.appendingPathComponent("q.vitrinevm"), config: config)
        let machine = try QEMUMachine(bundle: bundle, config: config)

        do {
            try await machine.suspend() // no QMP connection: the status query itself fails
            XCTFail("suspend must fail")
        } catch {}

        XCTAssertEqual(machine.suspendFailureState, .unavailable,
                       "the controller must not get nil (which it can't tell from a successful recovery)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.qemuStateURL.path))
    }

    // MARK: Fake QMP

    private func machine(threeD: Bool) throws -> (QEMUMachine, VMBundle) {
        var config = VMConfig(name: "q", guestOS: .linux, cpuCount: 2, memoryMiB: 2048)
        config.backend = .qemu
        config.features.sound = false // no USB audio to unplug: the save goes straight to QEMU
        config.display.acceleration3D = threeD
        let bundle = try VMBundle.create(at: root.appendingPathComponent("q-\(UUID().uuidString.prefix(6)).vitrinevm"), config: config)
        try FileManager.default.createDirectory(at: bundle.socketDirectory, withIntermediateDirectories: true)
        return (try QEMUMachine(bundle: bundle, config: config), bundle)
    }

    /// A live stand-in for QEMU's process: recovery only runs while QEMU is alive.
    private func liveProcess() throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        return p
    }

    /// A QEMU that never started a migration answers query-migrate with `{}`: no "status" key at
    /// all (checked on the runtime's QEMU 10.0.12 and Homebrew's). Recovery must take that as
    /// settled, resume the VM and report it running, instead of cancelling a migration that
    /// doesn't exist and leaving the VM in .error with QEMU alive.
    func testRecoveryTakesAQueryMigrateWithoutStatusAsSettled() async throws {
        let (machine, bundle) = try machine(threeD: false)
        let qmpPath = QEMUSockets(directory: bundle.socketDirectory).qmp.path
        let server = try ScriptedQMPServer(path: qmpPath) { cmd in
            switch cmd {
            case "query-status": return #"{"return": {"status": "running", "running": true}}"#
            case "migrate": return #"{"error": {"class": "GenericError", "desc": "disk full"}}"#
            default: return #"{"return": {}}"# // query-migrate included: {} as a real QEMU answers
            }
        }
        defer { server.stop(); try? FileManager.default.removeItem(at: bundle.socketDirectory) }
        let process = try liveProcess()
        defer { process.terminate() }
        machine.adoptForTesting(process: process, control: try QMPClient(socketPath: qmpPath, timeout: 3, commandTimeout: 3))

        do {
            try await machine.suspend()
            XCTFail("the save fails")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("disk full"), error.localizedDescription)
            XCTAssertFalse(error.localizedDescription.contains("Could not confirm"), error.localizedDescription)
        }
        XCTAssertEqual(machine.suspendFailureState, .running)
        let recovery = server.commands.last ?? []
        XCTAssertFalse(recovery.contains("migrate_cancel"), "nothing to cancel: \(server.commands)")
        XCTAssertTrue(recovery.contains("cont"), "the VM is resumed: \(server.commands)")
    }

    func testMigrationSettled() {
        XCTAssertTrue(QEMUMachine.migrationSettled([:]), "no migration was ever started")
        for s in ["none", "completed", "failed", "cancelled"] { XCTAssertTrue(QEMUMachine.migrationSettled(["status": s]), s) }
        for s in ["active", "setup", "cancelling", "device"] { XCTAssertFalse(QEMUMachine.migrationSettled(["status": s]), s) }
        XCTAssertFalse(QEMUMachine.migrationSettled(nil))
    }

    /// QEMU may still hold the image for a moment after the guest gave the drive back.
    func testUnpluggedImageIsReleasedOnceQEMULetsGo() async throws {
        let (machine, bundle) = try machine(threeD: false)
        let qmpPath = QEMUSockets(directory: bundle.socketDirectory).qmp.path
        let tries = NSLock(); nonisolated(unsafe) var count = 0
        let server = try ScriptedQMPServer(path: qmpPath) { cmd in
            switch cmd {
            case "qom-list": return #"{"return": []}"#
            case "blockdev-del":
                return tries.withLock { count += 1; return count } < 3 ? #"{"error": {"class": "GenericError", "desc": "Node usb1-img is in use"}}"# : #"{"return": {}}"#
            default: return #"{"return": {}}"#
            }
        }
        defer { server.stop(); try? FileManager.default.removeItem(at: bundle.socketDirectory) }
        let process = try liveProcess()
        defer { process.terminate() }
        machine.adoptForTesting(process: process, control: try QMPClient(socketPath: qmpPath, timeout: 3, commandTimeout: 3))
        try await machine.detachUSB(.image(path: "/x.img", readOnly: true), id: "usb1")
        XCTAssertEqual(server.allCommands.filter { $0 == "blockdev-del" }.count, 3)
    }

    /// A 3D VM (virgl blocks migration) is refused before anything is touched: no device unplugged,
    /// not stopped, no migration, and the state it had is reported so the owner keeps it.
    func testThreeDRefusalChangesNothing() async throws {
        for status in ["running", "paused"] {
            let (machine, bundle) = try machine(threeD: true)
            let qmpPath = QEMUSockets(directory: bundle.socketDirectory).qmp.path
            let server = try ScriptedQMPServer(path: qmpPath) { cmd in
                cmd == "query-status" ? #"{"return": {"status": "\#(status)"}}"# : #"{"return": {}}"#
            }
            let process = try liveProcess()
            machine.adoptForTesting(process: process, control: try QMPClient(socketPath: qmpPath, timeout: 3, commandTimeout: 3))
            do {
                try await machine.suspend()
                XCTFail("a 3D VM can't be suspended")
            } catch {
                XCTAssertEqual(error as? VitrineError, .unsupported("this VM can't be suspended: \(QEMUMachine.suspendRefusal3D)"))
            }
            XCTAssertEqual(machine.suspendFailureState, status == "paused" ? .paused : .running)
            XCTAssertEqual(server.allCommands, ["qmp_capabilities", "query-status"], status)
            XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.url.appendingPathComponent("state.qemusave.partial").path))
            process.terminate(); server.stop()
            try? FileManager.default.removeItem(at: bundle.socketDirectory)
        }
    }

    /// Any other migration blocker (here a mounted 9p share) is refused the same way, before the
    /// USB audio device is unplugged.
    func testMigrationBlockerRefusalUnplugsNothing() async throws {
        let (machine, bundle) = try machine(threeD: false)
        let qmpPath = QEMUSockets(directory: bundle.socketDirectory).qmp.path
        let server = try ScriptedQMPServer(path: qmpPath) { cmd in
            switch cmd {
            case "query-status": return #"{"return": {"status": "running"}}"#
            case "query-migrate": return #"{"return": {"blocked-reasons": ["VirtFS export is mounted"]}}"#
            default: return #"{"return": {}}"#
            }
        }
        defer { server.stop(); try? FileManager.default.removeItem(at: bundle.socketDirectory) }
        let process = try liveProcess()
        defer { process.terminate() }
        machine.adoptForTesting(process: process, control: try QMPClient(socketPath: qmpPath, timeout: 3, commandTimeout: 3))
        do {
            try await machine.suspend()
            XCTFail("blocked")
        } catch {
            XCTAssertEqual(error as? VitrineError, .unsupported("this VM can't be suspended: VirtFS export is mounted"))
        }
        XCTAssertEqual(machine.suspendFailureState, .running)
        XCTAssertEqual(server.allCommands, ["qmp_capabilities", "query-status", "query-migrate"])
    }

    /// Closing a VM's window asks whether it can be suspended before anything is unplugged. QEMU
    /// then still lists the USB audio device a suspend removes first; counting it shut every
    /// Arm QEMU guest with sound down instead of suspending it.
    func testUSBAudioASuspendUnplugsIsNotABlocker() {
        let audio = "non-migratable device: 0000:00:02.0/3/usb-audio"
        let ninep = "Migration is disabled when VirtFS export path '/tmp' is mounted in the guest using mount_tag 'share'"
        XCTAssertEqual(QEMUMachine.suspendBlockers([audio], unplugsAudio: true), [])
        XCTAssertEqual(QEMUMachine.suspendBlockers([audio, ninep], unplugsAudio: true), [ninep])
        // Once the unplug was attempted, a device that is still there does block the save.
        XCTAssertEqual(QEMUMachine.suspendBlockers([audio], unplugsAudio: false), [audio])
    }
}
