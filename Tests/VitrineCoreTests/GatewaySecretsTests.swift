import Security
import XCTest
@testable import VitrineCore

final class GatewaySecretsTests: XCTestCase {
    typealias Gateway = VMConfig.NetworkConfig.Gateway

    private static let key = Data(repeating: 7, count: 32).base64EncodedString()
    private static let other = Data(repeating: 9, count: 32).base64EncodedString()
    private static let file = """
    [Interface]
    # Device: Quick Fox
    PrivateKey = \(key)
    Address = fc00::2/128, 10.64.0.2/32
    DNS = 10.64.0.1, corp.example
    PostUp = touch /tmp/never

    [Peer]
    publickey=\(other)
    AllowedIPs = 0.0.0.0/0,::0/0
    Endpoint = vpn.example.com:51820 # near
    PersistentKeepalive = 25
    """

    /// Never the user's keychain.
    override func setUpWithError() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".keychain-db").path
        var keychain: SecKeychain?
        XCTAssertEqual(SecKeychainCreate(path, 4, "test", false, nil, &keychain), errSecSuccess)
        GatewaySecrets.keychain = try XCTUnwrap(keychain)
    }

    override func tearDown() {
        SecKeychainDelete(GatewaySecrets.keychain)
        GatewaySecrets.keychain = nil
    }

    private func config(_ gateway: Gateway) -> VMConfig {
        var c = VMConfig(name: "x", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        c.disks = [.init(path: "disk.img")]
        c.network.mode = .gateway
        c.network.gateway = gateway
        return c
    }

    func testWireGuardFile() throws {
        let read = try WireGuardFile(Self.file)
        XCTAssertEqual(read.tunnel, .init(address: "10.64.0.2", dns: ["10.64.0.1"], publicKey: Self.other,
                                          endpoint: "vpn.example.com:51820", keepalive: 25, mtu: nil))
        XCTAssertEqual(read.secret, GatewaySecret(privateKey: Self.key))
        let c = config(Gateway(wireguard: read.tunnel, allow: ["example.com"]))
        try c.validate()
        let json = try JSONEncoder().encode(c)
        XCTAssertEqual(try JSONDecoder().decode(VMConfig.self, from: json).network, c.network)
        XCTAssertFalse(String(decoding: json, as: UTF8.self).contains(Self.key))
        // Line ends and the mark of a Windows editor, and more than one command.
        _ = try WireGuardFile("\u{feff}" + Self.file.replacingOccurrences(of: "\n", with: "\r\n"))
        _ = try WireGuardFile(Self.file.replacingOccurrences(of: "PostUp", with: "PostUp = true\nPostUp"))
    }

    func testBadWireGuardFiles() {
        for (from, to) in [
            ("[Interface]", ""), ("[Peer]", "[Other]"), ("[Peer]", "[Peer]\n[Peer]"), ("PrivateKey = ", "PrivateKey = x"), ("PrivateKey", "Jc"),
            ("0.0.0.0/0", "10.0.0.0/8"), (", 10.64.0.2/32", ""), ("10.64.0.1, ", ""), ("10.64.0.1", "010.64.0.1"), ("vpn.example.com:51820", "vpn.example.com"),
            ("PersistentKeepalive = 25", "PersistentKeepalive = \(Self.key)"), ("PersistentKeepalive = 25", "PrivateKey = \(Self.other)\nMTU"),
            ("publickey=", "PublicKey = \(Self.other)\npublickey="), ("[Peer]", "PrivateKey = \(Self.key)\n[Peer]"), ("PostUp", Self.key),
        ] {
            let text = Self.file.replacingOccurrences(of: from, with: to)
            XCTAssertThrowsError(try WireGuardFile(text), "\(from) → \(to)") { error in
                XCTAssertFalse(error.localizedDescription.lowercased().contains(Self.key.prefix(12).lowercased()), "shows a key: \(error)")
            }
        }
        XCTAssertThrowsError(try WireGuardFile(""))
    }

    func testServers() {
        for s in ["proxy.example.com:1080", "127.0.0.1:9050", "[2001:db8::1]:51820", "localhost:1"] { XCTAssertTrue(Gateway.isServer(s), s) }
        for s in ["", "a.com", "a.com:", "a.com:0", "a.com:65536", "a.com:1x", "*.a.com:1", "2001:db8::1:51820", "a b:1", "http://a.com:1", ":1"] {
            XCTAssertFalse(Gateway.isServer(s), s)
        }
        XCTAssertThrowsError(try config(Gateway(socks5: .init(server: "a.com:1", dns: "dns.example"))).validate())
        XCTAssertThrowsError(try config(Gateway(socks5: .init(server: "a.com:1", username: ""))).validate())
        XCTAssertThrowsError(try config(Gateway(socks5: .init(server: "a.com:1"), allow: [])).validate())
    }

    func testSecretsStayWithTheirServer() throws {
        let c = config(Gateway(socks5: .init(server: "a.com:1080", username: "ann")))
        XCTAssertThrowsError(try GatewaySecrets.secret(for: c))
        var saved = 0
        try GatewaySecrets.keep(.init(password: "one"), for: c) { saved += 1 }
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(try GatewaySecrets.secret(for: c)?.password, "one")

        // A failed save leaves the old one.
        struct Failed: Error {}
        XCTAssertThrowsError(try GatewaySecrets.keep(.init(password: "two"), for: c) { throw Failed() })
        XCTAssertEqual(try GatewaySecrets.secret(for: c)?.password, "one")

        // Another server, another user, another VM: not this password.
        var changed = c
        changed.network.gateway?.socks5?.server = "evil.example:1080"
        XCTAssertThrowsError(try GatewaySecrets.secret(for: changed))
        changed = c
        changed.network.gateway?.socks5?.username = "bob"
        XCTAssertThrowsError(try GatewaySecrets.secret(for: changed))
        changed = c
        changed.id = UUID()
        XCTAssertThrowsError(try GatewaySecrets.secret(for: changed))

        changed = c
        changed.network.gateway?.socks5?.username = nil
        XCTAssertNil(try GatewaySecrets.secret(for: changed))

        // Going offline works while the keychain is locked, and removes the password when it isn't.
        let offline = config(.init(route: .offline))
        SecKeychainLock(GatewaySecrets.keychain)
        try GatewaySecrets.keep(nil, for: offline) { saved += 1 }
        XCTAssertEqual(saved, 2)
        SecKeychainUnlock(GatewaySecrets.keychain, 4, "test", true)
        changed = offline
        changed.id = c.id
        try GatewaySecrets.keep(nil, for: changed) { saved += 1 }
        XCTAssertThrowsError(try GatewaySecrets.secret(for: c))
    }

    func testTimeZones() throws {
        var c = config(.init(route: .offline))
        for zone in ["Asia/Tokyo", "UTC"] { c.features.timeZone = zone; try c.validate() }
        XCTAssertEqual(try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c)).features.timeZone, "UTC")
        c.features.timeZone = "Mars/Olympus"
        XCTAssertThrowsError(try c.validate())
    }
}
