import XCTest
@testable import VitrineCore

final class IsolationTests: XCTestCase {
    private typealias Gateway = VMConfig.NetworkConfig.Gateway

    private func shared() -> VMConfig {
        var c = VMConfig(name: "vm", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        c.disks = [.init(path: "disk.img")]
        c.shares = [.init(hostPath: "/Users/ann/work", name: "work")]
        c.features.microphone = true
        c.features.usbConnect = .connect
        c.features.startWithVitrine = true
        c.features.gdbPort = 1234
        c.network.portForwards = [.init(hostPort: 2222, guestPort: 22)]
        return c
    }

    func testARunOfAnIsolatedVMSharesNothingAndTheSettingsStay() throws {
        let open = shared()
        var c = open
        XCTAssertEqual(c.forRun, c)
        c.features.isolated = true
        let run = c.forRun
        XCTAssertEqual(run.shares, [])
        XCTAssertFalse(run.features.clipboard || run.features.coherence || run.features.microphone)
        XCTAssertEqual(run.features.usbConnect, .keepOnMac)
        XCTAssertEqual(run.network, c.network, "the network is a setting of its own")

        let saved = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(saved, c)
        c.features.isolated = false
        XCTAssertEqual(c, open)
    }

    func testSettingsWithoutTheSwitchAreNotIsolated() throws {
        XCTAssertEqual(try JSONDecoder().decode(VMConfig.Features.self, from: Data("{}".utf8)).isolated, false)
    }

    func testASandboxIsOfflineOrHasItsSites() throws {
        var c = shared()
        try c.becomeSandbox(sites: nil)
        XCTAssertEqual(c.network.mode, .gateway)
        XCTAssertEqual(c.network.gateway, Gateway(route: .offline))
        XCTAssertEqual(c.network.portForwards, [])
        XCTAssertEqual(c.shares, [], "not even once isolation is off")
        XCTAssertTrue(c.features.isolated && c.features.sandbox)
        XCTAssertFalse(c.features.startWithVitrine)
        XCTAssertNil(c.features.gdbPort)
        XCTAssertThrowsError(try c.becomeSandbox(sites: ["example.com"]), "a sandbox of an offline VM is offline")

        var online = shared()
        try online.becomeSandbox(sites: ["example.com"])
        XCTAssertEqual(online.network.gateway, Gateway(route: .allowlist, allow: ["example.com"]))
        online.features.isolated = false
        XCTAssertFalse(online.features.sandbox, "the user took it over: no agent may delete it any more")
    }

    func testASandboxGetsNoMoreNetworkThanItsVM() throws {
        func sandbox(of gateway: Gateway?, _ sites: [String]?, _ mode: VMConfig.NetworkConfig.Mode = .gateway) throws {
            var c = shared()
            c.network.mode = mode
            c.network.gateway = gateway
            try c.becomeSandbox(sites: sites)
        }
        let list = Gateway(route: .allowlist, allow: ["example.com", "*.example.org"])
        for sites in [["example.com"], ["a.example.org"], ["*.a.example.org"], ["*.example.org"], nil] {
            XCTAssertNoThrow(try sandbox(of: list, sites), "\(sites ?? [])")
        }
        for site in ["example.org", "other.com", "a.example.com", "*.example.com", "badexample.org", "*.org"] {
            XCTAssertThrowsError(try sandbox(of: list, ["example.com", site]), site)
        }
        // A tunnel's keys aren't copied, and going around it would tell where the Mac is.
        let vpn = Gateway(socks5: .init(server: "proxy.example.com:1080"))
        XCTAssertThrowsError(try sandbox(of: vpn, ["example.com"]))
        XCTAssertNoThrow(try sandbox(of: vpn, nil))
        for mode in [VMConfig.NetworkConfig.Mode.none, .hostOnly, .bridged] {
            XCTAssertThrowsError(try sandbox(of: nil, ["example.com"], mode), mode.rawValue)
        }
    }

    private func makeVM(_ c: VMConfig) throws -> VMBundle {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-isolation-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let vm = try VMBundle.create(at: root.appendingPathComponent("vm.vitrinevm"), config: c)
        try Data("disk".utf8).write(to: vm.resolve("disk.img"))
        return vm
    }

    private func close(_ c: inout VMConfig) {
        c.network.mode = .gateway
        c.network.gateway = .init(route: .offline)
        c.network.portForwards = []
        c.shares = []
        c.features.clipboard = false
        c.features.coherence = false
        c.features.microphone = false
        c.features.usbConnect = .keepOnMac
        c.features.gdbPort = nil
        c.features.timeZone = "Asia/Tokyo"
    }

    func testAnAgentsRestoreKeepsTheAccessOfNow() throws {
        for isolated in [false, true] {
            var c = shared()
            c.features.isolated = isolated
            c.features.sandbox = isolated
            let vm = try makeVM(c), store = SnapshotStore(bundle: vm), snap = try store.create(name: "open")
            try vm.updateConfig { self.close(&$0); $0.features.sandbox = false; $0.notes = "later" }
            try store.restore(snap.id, access: .asNow)
            var expected = c
            close(&expected)
            expected.features.sandbox = false
            XCTAssertEqual(try vm.loadConfig(), expected)
            // The user's own restore brings them back.
            try store.restore(snap.id)
            c.features.sandbox = false
            XCTAssertEqual(try vm.loadConfig(), c)
        }
    }

    func testAnAgentsRestoreAttachesNoOtherFileOfTheMac() throws {
        var c = shared()
        c.installMedia = "/Users/ann/private.iso"
        let vm = try makeVM(c), store = SnapshotStore(bundle: vm), snap = try store.create(name: "with")
        try store.restore(snap.id, access: .asNow)
        try vm.updateConfig { $0.installMedia = nil }
        XCTAssertThrowsError(try store.restore(snap.id, access: .asNow))
        XCTAssertNil(try vm.loadConfig().installMedia)
        try store.restore(snap.id)
        XCTAssertNotNil(try vm.loadConfig().installMedia)
    }

    func testNoRestoreTurnsIsolationOff() throws {
        let vm = try makeVM(shared()), store = SnapshotStore(bundle: vm)
        let cold = try store.create(name: "cold")
        try Data("memory".utf8).write(to: vm.savedStateURL)
        let warm = try store.create(name: "warm")
        XCTAssertTrue(warm.includesMemory)
        try store.restore(warm.id, access: .asNow)
        try vm.discardSavedState()
        try vm.updateConfig { $0.features.isolated = true }
        for access in [SnapshotStore.Access.asInSnapshot, .asNow] {
            XCTAssertThrowsError(try store.restore(warm.id, access: access), "its memory has what the guest was given")
            try store.restore(cold.id, access: access)
            XCTAssertTrue(try vm.loadConfig().features.isolated)
        }
        try vm.updateConfig { $0.features.isolated = false }
        try store.restore(warm.id)
        XCTAssertFalse(try vm.loadConfig().features.isolated)
    }

    func testCopiesAreNoSandboxesAndAFailedChangeLeavesNothing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-isolation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        var c = shared()
        c.features.isolated = true
        c.features.sandbox = true
        let vm = try VMBundle.create(at: root.appendingPathComponent("vm.vitrinevm"), config: c)
        try Data("disk".utf8).write(to: vm.resolve("disk.img"))
        let copy = try VMCloner.clone(vm, to: root.appendingPathComponent("copy.vitrinevm"), newName: "copy").loadConfig()
        XCTAssertTrue(copy.features.isolated)
        XCTAssertFalse(copy.features.sandbox)
        let sandbox = try VMCloner.clone(vm, to: root.appendingPathComponent("box.vitrinevm"), newName: "box") { try $0.becomeSandbox(sites: nil) }.loadConfig()
        XCTAssertTrue(sandbox.features.sandbox)
        XCTAssertNotEqual(sandbox.id, c.id)
        let failed = root.appendingPathComponent("failed.vitrinevm")
        XCTAssertThrowsError(try VMCloner.clone(vm, to: failed, newName: "failed") { _ in throw VitrineError.invalidConfig("no") })
        XCTAssertFalse(FileManager.default.fileExists(atPath: failed.path))
    }

    /// The next start, which an agent can make, discards a run that crashed. What the user closed since stays closed.
    func testDiscardingACrashedRunKeepsTheAccessOfNow() throws {
        var c = shared()
        c.features.disposable = true
        let vm = try makeVM(c)
        try vm.withExclusiveLock { try DisposableSession(bundle: vm).begin() }
        try vm.updateConfig { self.close(&$0); $0.features.isolated = true; $0.notes = "of the run" }
        try vm.withExclusiveLock { XCTAssertTrue(try DisposableSession(bundle: vm).end()) }
        close(&c)
        c.features.isolated = true
        XCTAssertEqual(try vm.loadConfig(), c)
    }

    func testAnAgentsRestorePlugsNoImageBackIn() throws {
        let vm = try makeVM(shared()), store = SnapshotStore(bundle: vm)
        try Data("memory".utf8).write(to: vm.savedStateURL)
        try JSONEncoder().encode([USBAttachment.image(path: "/Users/ann/private.iso", readOnly: true)]).write(to: vm.suspendedUSBURL)
        let snap = try store.create(name: "plugged in")
        try store.restore(snap.id, access: .asNow) // It is still suspended with it.
        try vm.updateConfig { $0.features.timeZone = "Asia/Tokyo" }
        try store.restore(snap.id, access: .asNow)
        XCTAssertEqual(try vm.loadConfig().features.timeZone, "Asia/Tokyo")
        try vm.discardSavedState()
        try? FileManager.default.removeItem(at: vm.suspendedUSBURL)
        XCTAssertThrowsError(try store.restore(snap.id, access: .asNow))
        XCTAssertFalse(FileManager.default.fileExists(atPath: vm.suspendedUSBURL.path))
        try store.restore(snap.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: vm.suspendedUSBURL.path))
    }

    /// The app saves settings while another process restores a snapshot: that waits, so its change isn't lost.
    func testAChangeDuringARestoreIsNotLost() throws {
        let vm = try makeVM(shared())
        let snap = try SnapshotStore(bundle: vm).create(name: "open")
        let done = expectation(description: "changed")
        final class Slow: FileManager, @unchecked Sendable {
            var began: (() -> Void)?
            override func moveItem(at a: URL, to b: URL) throws {
                began?(); began = nil
                usleep(50_000)
                try super.moveItem(at: a, to: b)
            }
        }
        let fm = Slow()
        fm.began = {
            DispatchQueue.global().async {
                try? vm.updateConfig { $0.features.clipboard = false }
                done.fulfill()
            }
        }
        try SnapshotStore(bundle: vm, fileManagerFactory: { fm }).restore(snap.id, access: .asNow)
        wait(for: [done], timeout: 10)
        XCTAssertFalse(try vm.loadConfig().features.clipboard)
    }

    func testAKeptRunIsTheNewBaseline() throws {
        var c = shared()
        c.features.disposable = true
        let vm = try makeVM(c)
        try vm.withExclusiveLock {
            let run = DisposableSession(bundle: vm)
            try run.begin()
            try Data("installed".utf8).write(to: vm.resolve("disk.img"))
            try run.keep()
            XCTAssertFalse(run.isPending)
            XCTAssertFalse(try run.end())
            try run.begin()
            try Data("used".utf8).write(to: vm.resolve("disk.img"))
            XCTAssertTrue(try run.end())
        }
        XCTAssertEqual(try Data(contentsOf: vm.resolve("disk.img")), Data("installed".utf8))
    }

    func testARemovedDiscDoesNotKeepARunFromBeingDiscarded() throws {
        var c = shared()
        c.features.disposable = true
        c.installMedia = "/Users/ann/private.iso"
        c.extraMedia = ["seed.iso", "/Users/ann/extra.iso"]
        c.disks.append(.init(path: "/Users/ann/data.img", readOnly: true))
        let vm = try makeVM(c)
        try vm.withExclusiveLock { try DisposableSession(bundle: vm).begin() }
        try vm.updateConfig { $0.installMedia = nil; $0.extraMedia = ["seed.iso"]; $0.disks.removeLast() }
        try Data("changed".utf8).write(to: vm.resolve("disk.img"))
        try vm.withExclusiveLock { XCTAssertTrue(try DisposableSession(bundle: vm).end()) }
        XCTAssertNil(try vm.loadConfig().installMedia)
        XCTAssertEqual(try vm.loadConfig().disks.map(\.path), ["disk.img"])
        XCTAssertEqual(try vm.loadConfig().extraMedia, ["seed.iso"])
        XCTAssertEqual(try Data(contentsOf: vm.resolve("disk.img")), Data("disk".utf8))
    }

    func testDiscardingACrashedRunGivesNoAgentTheVMBack() throws {
        var c = shared()
        try c.becomeSandbox(sites: nil)
        c.features.disposable = true
        let vm = try makeVM(c)
        try vm.withExclusiveLock { try DisposableSession(bundle: vm).begin() }
        try vm.updateConfig { $0.features.isolated = false }
        try vm.withExclusiveLock { _ = try DisposableSession(bundle: vm).end() }
        XCTAssertFalse(try vm.loadConfig().features.isolated)
        XCTAssertFalse(try vm.loadConfig().features.sandbox)
    }
}
