import XCTest
@testable import VitrineCore

final class GatewayMemoryTests: XCTestCase {
    private var bundle: VMBundle!
    private var config = VMConfig(name: "x", guestOS: .linux, cpuCount: 1, memoryMiB: 1024)

    override func setUpWithError() throws {
        bundle = VMBundle(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vitrinevm"))
        try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
        config.network.mode = .gateway
        config.network.gateway = .init(route: .allowlist, allow: ["example.com"])
    }

    override func tearDown() { try? FileManager.default.removeItem(at: bundle.url) }

    func testCountsOnlyForTheSuspendedVMWithTheSameSites() throws {
        GatewayMemory.save(["93.184.216.34": 60], for: config, in: bundle)
        XCTAssertNil(GatewayMemory.load(for: config, in: bundle), "it starts from its disk")
        try Data().write(to: bundle.qemuStateURL)
        XCTAssertEqual(GatewayMemory.load(for: config, in: bundle), ["93.184.216.34": 60])

        var other = config
        other.network.gateway?.allow = ["example.org"]
        XCTAssertNil(GatewayMemory.load(for: other, in: bundle))
        other = config
        other.network.mode = .nat
        XCTAssertNil(GatewayMemory.load(for: other, in: bundle))

        try bundle.discardSavedState()
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.suspendedGatewayURL.path))
    }

    func testTheNextSuspendReplacesIt() throws {
        try Data().write(to: bundle.savedStateURL)
        GatewayMemory.save(["93.184.216.34": 60], for: config, in: bundle)
        GatewayMemory.save(nil, for: config, in: bundle) // the gateway had ended
        XCTAssertNil(GatewayMemory.load(for: config, in: bundle))
    }
}
