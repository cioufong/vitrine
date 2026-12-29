import XCTest
import Virtualization
import VitrineCore
@testable import VitrineQEMU
@testable import VitrineVZ

/// Force Stop while a VM is still starting: the start gives up, whatever it had begun is ended
/// before the VM counts as stopped, and it is no error.
@MainActor
final class ForceStopWhileStartingTests: XCTestCase {
    private var root: URL!
    private var spawned: URL { root.appendingPathComponent("qemu-pids") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-startstop-\(UUID())")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("qemu/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("qemu/share/qemu"), withIntermediateDirectories: true)
        // A QEMU that runs but never opens its control socket: the start stays waiting for it.
        let exe = root.appendingPathComponent("qemu/bin/qemu-system-aarch64")
        try Data("#!/bin/sh\necho $$ >> '\(spawned.path)'\nexec sleep 60\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        for f in ["edk2-aarch64-code.fd", "edk2-aarch64-vars.fd"] {
            try Data().write(to: root.appendingPathComponent("qemu/share/qemu/\(f)"))
        }
        setenv("VITRINE_QEMU_PREFIX", root.appendingPathComponent("qemu").path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("VITRINE_QEMU_PREFIX")
        for pid in pids { kill(pid, SIGKILL) }
        try? FileManager.default.removeItem(at: root)
    }

    private var pids: [pid_t] {
        ((try? String(contentsOf: spawned, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }

    private func controller(_ backend: VMConfig.Backend, disposable: Bool = false) throws -> VirtualMachineController {
        var config = VMConfig(name: "vm", guestOS: .linux, cpuCount: 2, memoryMiB: 2048)
        config.backend = backend
        config.disks = [.init(path: "disk.img")]
        config.features.disposable = disposable
        let bundle = try VMBundle.create(at: root.appendingPathComponent("vm-\(UUID().uuidString.prefix(6)).vitrinevm"), config: config)
        try Data(count: 1 << 20).write(to: bundle.resolve("disk.img"))
        return try VirtualMachineController(bundle: bundle)
    }

    private func wait(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out: \(what)") }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func assertFree(_ c: VirtualMachineController, _ state: VirtualMachineController.RunState = .stopped) throws {
        XCTAssertEqual(c.state, state)
        XCTAssertNil(c.lastError)
        XCTAssertFalse(c.hasLiveBackend)
        XCTAssertFalse(c.bundle.holdsRunLock)
        for pid in pids { XCTAssertNotEqual(kill(pid, 0), 0, "QEMU \(pid) still runs") }
    }

    func testForceStopWhileQEMUComesUp() async throws {
        let c = try controller(.qemu, disposable: true)
        let start = Task { try await c.start() }
        try await wait("QEMU spawned") { !pids.isEmpty }
        let began = Date()
        await c.forceStop()
        XCTAssertLessThan(Date().timeIntervalSince(began), 8, "must not sit out the connection timeout")
        try assertFree(c)
        try await start.value // no error: the user asked for it
        try assertFree(c)
        XCTAssertFalse(DisposableSession(bundle: c.bundle).isPending)
    }

    /// Stopped while the network is still being joined: nothing may be launched afterwards, and the
    /// VM stays taken until the start has let go.
    func testForceStopWhileJoiningTheNetwork() async throws {
        for backend in [VMConfig.Backend.qemu, .vz] {
            let c = try controller(backend)
            var release: CheckedContinuation<Void, Never>?
            c.networkOpener = { _, _, _ in
                await withCheckedContinuation { release = $0 }
                return nil
            }
            let start = Task { try await c.start() }
            try await wait("network") { release != nil }
            let stop = Task { await c.forceStop() }
            try await wait("stopping") { c.state == .stopping }
            XCTAssertTrue(c.bundle.holdsRunLock)
            try await c.start() // a second start meanwhile does nothing
            XCTAssertEqual(c.state, .stopping)
            release?.resume()
            await stop.value
            try await start.value
            try assertFree(c)
            XCTAssertEqual(pids, [], "\(backend)")
        }
    }

    /// The guest never ran, so its saved memory is still good.
    func testForceStopBeforeTheGuestRunsKeepsTheSavedState() async throws {
        let c = try controller(.qemu)
        try Data("ram".utf8).write(to: c.bundle.qemuStateURL)
        let again = try VirtualMachineController(bundle: c.bundle)
        XCTAssertEqual(again.state, .suspended)
        let start = Task { try await again.start() }
        try await wait("QEMU spawned") { !pids.isEmpty }
        await again.forceStop()
        try await start.value
        try assertFree(again, .suspended)
        XCTAssertTrue(FileManager.default.fileExists(atPath: c.bundle.qemuStateURL.path))
    }

    func testTheVMStartsAgainAfterwards() async throws {
        let c = try controller(.qemu)
        for run in 1...2 {
            let start = Task { try await c.start() }
            try await wait("QEMU spawned") { pids.count == run }
            await c.forceStop()
            try await start.value
            try assertFree(c)
        }
    }

    /// QEMU refusing to run is still an error, reported at once.
    func testAQEMUThatExitsIsReportedWithoutWaiting() async throws {
        let exe = root.appendingPathComponent("qemu/bin/qemu-system-aarch64")
        try Data("#!/bin/sh\necho 'qemu-system-aarch64: bad option' >&2\nexit 1\n".utf8).write(to: exe)
        let c = try controller(.qemu)
        let began = Date()
        do { try await c.start(); XCTFail("must fail") } catch {
            XCTAssertTrue(error.localizedDescription.contains("bad option"), error.localizedDescription)
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 8)
        XCTAssertEqual(c.state, .error)
        XCTAssertFalse(c.bundle.holdsRunLock)
    }

    /// Virtualization.framework for real, stopped at varying moments of its start. Needs a test
    /// runner signed with the virtualization entitlement.
    func testForceStopWhileVirtualizationStarts() async throws {
        for delay in [0, 1, 5, 20, 60, 150] as [UInt64] {
            let c = try controller(.vz)
            c.networkOpener = { _, _, _ in nil }
            let start = Task { try await c.start() }
            try await Task.sleep(nanoseconds: delay * 1_000_000)
            if c.state == .error, c.lastError?.contains("com.apple.security.virtualization") == true { throw XCTSkip("no virtualization entitlement") }
            await c.forceStop()
            do { try await start.value } catch where "\(error)".contains("com.apple.security.virtualization") { throw XCTSkip("no virtualization entitlement") }
            if c.state == .running { await c.forceStop() } // stopped before the start had begun
            try assertFree(c)
        }
    }

    /// macOS doesn't turn the VM off: Force Stop returns, and the VM keeps its lock until it has ended.
    func testForceStopThatMacOSDoesNotAnswer() async throws {
        let c = try controller(.vz)
        c.networkOpener = { _, _, _ in nil }
        do { try await c.start() } catch where "\(error)".contains("com.apple.security.virtualization") { throw XCTSkip("no virtualization entitlement") }
        try await c.pause() // with an empty disk it would turn itself off at once
        let vm = try XCTUnwrap(c.virtualMachine), powerOff = c.powerOff
        c.forceStopTimeout = 0.5
        c.powerOff = { _ in while true { try await Task.sleep(nanoseconds: 100_000_000) } }
        for _ in 0..<2 {
            let began = Date()
            await c.forceStop()
            XCTAssertLessThan(Date().timeIntervalSince(began), 5)
            XCTAssertEqual(c.state, .error)
            XCTAssertEqual(c.runProblem, .didNotStop)
            XCTAssertTrue(c.hasLiveBackend)
            XCTAssertTrue(c.bundle.holdsRunLock)
        }
        do { try await c.start(); XCTFail("must not start a second time") } catch {}
        XCTAssertEqual(c.runProblem, .didNotStop)
        // It ends after all, by itself.
        try await powerOff(vm)
        try await wait("the end") { c.state == .stopped }
        XCTAssertNil(c.lastError)
        XCTAssertFalse(c.bundle.holdsRunLock)
        XCTAssertFalse(c.hasLiveBackend)
        c.powerOff = powerOff
        c.forceStopTimeout = 30
        try await c.start()
        XCTAssertNil(c.lastError)
        await c.forceStop()
        try assertFree(c)
    }

    func testWhatTakesTooLongIsNotWaitedFor() async {
        let slow = await VirtualMachineController.finishes(within: 0.1) { try? await Task.sleep(nanoseconds: 2_000_000_000); return true }
        XCTAssertFalse(slow)
        for answer in [true, false] {
            let quick = await VirtualMachineController.finishes(within: 60) { answer }
            XCTAssertEqual(quick, answer)
        }
    }

    /// The same while restoring a suspended VM: the saved state is kept, or used up, never half of each.
    func testForceStopWhileVirtualizationRestores() async throws {
        var kept = 0
        for delay in [0, 10, 30, 60, 100, 200, 400] as [UInt64] {
            let c = try controller(.vz)
            c.networkOpener = { _, _, _ in nil }
            do { try await c.start() } catch where "\(error)".contains("com.apple.security.virtualization") {
                throw XCTSkip("no virtualization entitlement")
            }
            try await c.suspend()
            XCTAssertEqual(c.state, .suspended)
            let start = Task { try await c.start() }
            while c.state == .suspended { await Task.yield() }
            try await Task.sleep(nanoseconds: delay * 1_000_000)
            await c.forceStop()
            try await start.value
            if c.hasSavedState { kept += 1 }
            try assertFree(c, c.hasSavedState ? .suspended : .stopped)
        }
        XCTAssertGreaterThan(kept, 0)
    }
}
