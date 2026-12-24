import XCTest
@testable import VitrineCore

final class GatewaySettingsTests: XCTestCase {
    typealias Gateway = VMConfig.NetworkConfig.Gateway

    private func config(_ gateway: Gateway?) -> VMConfig {
        var c = VMConfig(name: "x", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        c.disks = [.init(path: "disk.img")]
        c.network.mode = .gateway
        c.network.gateway = gateway
        return c
    }

    func testSettingsAreKept() throws {
        let c = config(.init(route: .allowlist, allow: ["example.com", "*.example.org"]))
        try c.validate()
        let back = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.network, c.network)
    }

    /// None of these may end up as a VM with more network than its owner chose.
    func testWhatIsNotUnderstoodIsRefused() throws {
        for gateway in [#"{"route":"tor"}"#, #"{}"#, #"{"route":"offline","allow":"example.com"}"#] {
            let json = #"{"mode":"gateway","gateway":\#(gateway)}"#
            XCTAssertThrowsError(try JSONDecoder().decode(VMConfig.NetworkConfig.self, from: Data(json.utf8)), gateway)
        }
        XCTAssertThrowsError(try config(nil).validate())
        XCTAssertThrowsError(try config(.init(route: .allowlist)).validate())
        XCTAssertThrowsError(try config(.init(route: .wireguard)).validate())
        XCTAssertThrowsError(try config(.init(route: .socks5)).validate())
        XCTAssertThrowsError(try config(.init(route: .allowlist, allow: [])).validate())
        XCTAssertThrowsError(try config(.init(route: .offline, allow: ["example.com"])).validate())
        var forwarding = config(.init(route: .offline))
        try forwarding.validate()
        forwarding.network.portForwards = [.init(hostPort: 2222, guestPort: 22)]
        XCTAssertThrowsError(try forwarding.validate())
    }

    func testSites() {
        XCTAssertEqual(Gateway.sites(in: " Example.COM, *.example.org\nexample.com.,,\t"), ["example.com", "*.example.org"])
        for site in ["example.com", "*.example.com", "localhost", "xn--fsq.com", "_x.a-b.net", "1.example.com"] {
            XCTAssertTrue(Gateway.isSite(site), site)
        }
        let long = String(repeating: "a", count: 64)
        for site in ["", "*", "*.", ".com", "a..b", "a.*.com", "**.com", "https://a.com", "a.com/", "a.com:443", "93.184.216.34",
                     "-a.com", "a-.com", "例え.jp", "a b", long + ".com"] {
            XCTAssertFalse(Gateway.isSite(site), site)
        }
    }

    /// The guest's address is its gateway's business: on the Mac's networks it is somebody else's.
    func testTheMacNeverConnectsToTheGuestsAddress() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vitrine")
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = VMBundle(url: folder)
        defer { bundle.recordGuestIP(nil) }
        bundle.recordGuestIP("10.88.0.2")
        XCTAssertNil(bundle.guestIPAddress(config(.init(route: .offline))))
    }
}
