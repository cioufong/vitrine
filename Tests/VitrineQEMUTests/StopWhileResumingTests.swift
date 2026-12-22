import XCTest
@testable import VitrineQEMU
import VitrineCore

/// Forcing QEMU off while it loads a saved state: the state is kept only if the guest never ran.
final class StopWhileResumingTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-resume-\(UUID())")
        let fm = FileManager.default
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

    private func resuming(_ reply: @escaping @Sendable (_ command: String, _ qemuRuns: () -> Bool) -> String) throws -> (QEMUMachine, ScriptedQMPServer, Process) {
        var config = VMConfig(name: "q", guestOS: .linux, cpuCount: 2, memoryMiB: 2048)
        config.backend = .qemu
        let bundle = try VMBundle.create(at: root.appendingPathComponent("q-\(UUID().uuidString.prefix(6)).vitrinevm"), config: config)
        try FileManager.default.createDirectory(at: bundle.socketDirectory, withIntermediateDirectories: true)
        try Data("ram".utf8).write(to: bundle.qemuStateURL)
        let path = QEMUSockets(directory: bundle.socketDirectory).qmp.path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["30"]
        try p.run()
        let server = try ScriptedQMPServer(path: path) { reply($0) { p.isRunning } }
        let machine = try QEMUMachine(bundle: bundle, config: config)
        machine.adoptForTesting(process: p, control: try QMPClient(socketPath: path, timeout: 3, commandTimeout: 3))
        return (machine, server, p)
    }

    func testStoppedWhileLoadingNeverRunsTheGuest() async throws {
        let (machine, server, process) = try resuming { _, _ in #"{"return": {"status": "inmigrate"}}"# }
        defer { server.stop(); process.terminate() }
        let resume = Task { try await machine.resumeSavedState() }
        try await Task.sleep(nanoseconds: 300_000_000)
        await machine.forceStop()
        let stopped = Date()
        do { try await resume.value; XCTFail("must give up") } catch {}
        XCTAssertLessThan(Date().timeIntervalSince(stopped), 3)
        XCTAssertFalse(server.allCommands.contains("cont"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: machine.bundle.qemuStateURL.path))
        XCTAssertFalse(process.isRunning)
    }

    /// Stopped while `cont` is under way: the guest runs, so its old memory must not outlive this.
    func testStoppedWhileTheGuestIsLetGoDropsTheState() async throws {
        let (machine, server, process) = try resuming { cmd, qemuRuns in
            if cmd == "cont" {
                usleep(600_000)
                return qemuRuns() ? #"{"return": {}}"# : #"{"error": {"desc": "gone"}}"#
            }
            return #"{"return": {"status": "paused"}}"#
        }
        defer { server.stop(); process.terminate() }
        let resume = Task { try await machine.resumeSavedState() }
        while !server.allCommands.contains("cont") { try await Task.sleep(nanoseconds: 10_000_000) }
        await machine.forceStop()
        try await resume.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: machine.bundle.qemuStateURL.path))
        XCTAssertFalse(process.isRunning)
    }
}
