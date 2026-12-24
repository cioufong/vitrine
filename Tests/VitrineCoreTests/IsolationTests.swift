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

    func testWhatOldSettingsWouldOpen() throws {
        var isolated = shared()
        isolated.features.isolated = true
        XCTAssertEqual(shared().opens(comparedTo: shared()), [])
        XCTAssertEqual(isolated.opens(comparedTo: shared()), [], "closing is fine")
        XCTAssertTrue(shared().opens(comparedTo: isolated).contains("no isolation"))

        var sandbox = shared()
        try sandbox.becomeSandbox(sites: ["example.com"])
        XCTAssertEqual(sandbox.opens(comparedTo: sandbox), [])
        var offline = sandbox
        offline.network.gateway = .init(route: .offline)
        XCTAssertEqual(offline.opens(comparedTo: sandbox), [])
        XCTAssertEqual(sandbox.opens(comparedTo: offline), ["another network"])

        var changed = shared()
        changed.shares[0].readOnly = true
        XCTAssertEqual(changed.opens(comparedTo: shared()), [])
        XCTAssertEqual(shared().opens(comparedTo: changed), ["other shared folders"])
        changed = shared()
        changed.features.clipboard = false
        changed.network.portForwards = []
        XCTAssertEqual(shared().opens(comparedTo: changed), ["other forwarded ports", "clipboard sharing"])
        changed = sandbox
        changed.features.sandbox = false
        XCTAssertEqual(sandbox.opens(comparedTo: changed), ["an agent's right to delete it"])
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

    /// Isolation switched on after a run that crashed must hold for the next one.
    func testDiscardingACrashedRunKeepsIsolationOn() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-isolation-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        var c = shared()
        c.features.disposable = true
        let vm = try VMBundle.create(at: root.appendingPathComponent("vm.vitrinevm"), config: c)
        try Data("disk".utf8).write(to: vm.resolve("disk.img"))
        try vm.withExclusiveLock { try DisposableSession(bundle: vm).begin() }
        try vm.updateConfig { $0.features.isolated = true; $0.notes = "of the run" }
        try vm.withExclusiveLock { _ = try DisposableSession(bundle: vm).end() }
        XCTAssertTrue(try vm.loadConfig().features.isolated)
        XCTAssertEqual(try vm.loadConfig().notes, "")
    }
}
