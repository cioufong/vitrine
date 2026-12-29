import XCTest
import VitrineCore
@testable import VitrineVZ

/// An old Mac ignores requests to shut down: Vitrine never turns one off by itself, unless its run is discarded anyway.
@MainActor
final class OldMacShutdownTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-oldmac-stop-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func make(disposable: Bool = false) throws -> (VirtualMachineController, LifecycleRobustnessTests.FakeBackend) {
        var config = VMConfig.oldMac(name: "vm", system: .os9)
        config.disks = [.init(path: "disk.img")]
        config.features.disposable = disposable
        let bundle = try VMBundle.create(at: root.appendingPathComponent("\(UUID()).vitrinevm"), config: config)
        try Data("disk".utf8).write(to: bundle.resolve("disk.img"))
        let controller = try VirtualMachineController(bundle: bundle)
        let backend = LifecycleRobustnessTests.FakeBackend()
        controller.backendOverride = backend
        controller.state = .running
        return (controller, backend)
    }

    func testIsLeftRunning() async throws {
        let (c, backend) = try make()
        XCTAssertTrue(c.needsShutDownInGuest)
        await c.stop(timeout: 0.1)
        let stopped = await c.shutDown(timeout: 0.1)
        XCTAssertFalse(stopped)
        XCTAssertEqual(c.state, .running)
        XCTAssertEqual(backend.stopRequests, 0)
        XCTAssertFalse(c.shutsDownOnQuit, "quitting suspends it")
    }

    func testTheControlSocketRefusesAtOnceAndSaysHow() async throws {
        let (c, _) = try make()
        var asked: [VMControl.Request.Op] = []
        c.lifecycleRequestHandler = { asked.append($0) }
        let stop = await c.handleControl(.init(op: .stop))
        XCTAssertFalse(stop.ok)
        XCTAssertEqual(stop.refused, true)
        XCTAssertTrue(stop.error?.contains("Special menu") == true, stop.error ?? "")
        XCTAssertEqual(asked, [])
        let force = await c.handleControl(.init(op: .forceStop))
        XCTAssertTrue(force.ok)
        XCTAssertEqual(asked, [.forceStop])
    }

    func testARunThatIsDiscardedCanBeTurnedOff() async throws {
        let (c, _) = try make(disposable: true)
        // Turned on during a run that isn't discarded: turning it off would damage the disk for good.
        XCTAssertTrue(c.needsShutDownInGuest)
        XCTAssertFalse(c.isDisposable)
        XCTAssertFalse(c.shutsDownOnQuit)

        try c.bundle.acquireRunLock(); defer { c.bundle.releaseRunLock() }
        try DisposableSession(bundle: c.bundle).begin()
        XCTAssertFalse(c.needsShutDownInGuest)
        XCTAssertTrue(c.isDisposable)
        XCTAssertTrue(c.shutsDownOnQuit)
        let stop = await c.handleControl(.init(op: .ping))
        XCTAssertTrue(stop.ok)
    }

    func testCommandsSayThereIsNoAgent() throws {
        let (c, _) = try make()
        XCTAssertThrowsError(try AgentInstaller.target(for: c.bundle)) { XCTAssertTrue("\($0.localizedDescription)".contains("none for old Macs")) }
    }

    func testOthersAreAsked() async throws {
        let (c, backend) = try make()
        try c.updateConfig(validating: false) { $0.guestOS = .linux }
        XCTAssertFalse(c.needsShutDownInGuest)
        backend.stopsWhenAsked = true
        await c.stop(timeout: 0.1)
        XCTAssertEqual(backend.stopRequests, 1)
    }
}
