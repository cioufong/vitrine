import Foundation

public extension VMConfig.NetworkConfig {
    /// `gateway` mode: where the VM's own gateway (`vitrine-gateway`, docs/networking.md) lets it connect.
    struct Gateway: Codable, Equatable, Sendable {
        /// A route this Vitrine doesn't know fails to decode, like an unknown mode: it must not become a wider one.
        public enum Route: String, Codable, Sendable, CaseIterable {
            /// Nowhere.
            case offline
            /// Only to the sites in `allow`.
            case allowlist
            /// Through a WireGuard tunnel of the VM's own.
            case wireguard
            /// Through a SOCKS5 proxy.
            case socks5
        }

        /// The keys are not here: they are in the keychain (`GatewaySecrets`).
        public struct WireGuard: Codable, Equatable, Sendable {
            /// The VM's IPv4 address in the tunnel.
            public var address: String
            public var dns: [String]
            /// The server's.
            public var publicKey: String
            /// "vpn.example.com:51820"
            public var endpoint: String
            public var keepalive: Int?
            public var mtu: Int?
        }

        /// The password is not here: it is in the keychain (`GatewaySecrets`).
        public struct SOCKS5: Codable, Equatable, Sendable {
            /// "proxy.example.com:1080"
            public var server: String
            public var username: String?
            /// The DNS server that is asked, through the proxy.
            public var dns: String

            public static let usualDNS = "1.1.1.1"

            public init(server: String, username: String? = nil, dns: String = usualDNS) {
                self.server = server
                self.username = username
                self.dns = dns
            }
        }

        public var route: Route
        /// "example.com" is that name, "*.example.com" every name below it. With a tunnel or a proxy, nil is every site.
        public var allow: [String]?
        public var wireguard: WireGuard?
        public var socks5: SOCKS5?

        public init(route: Route, allow: [String]? = nil) {
            self.route = route
            self.allow = allow
        }

        public init(wireguard: WireGuard, allow: [String]? = nil) {
            self.init(route: .wireguard, allow: allow)
            self.wireguard = wireguard
        }

        public init(socks5: SOCKS5, allow: [String]? = nil) {
            self.init(route: .socks5, allow: allow)
            self.socks5 = socks5
        }

        /// For logs: nothing secret, and not where the VPN or proxy is.
        public var summary: String {
            let sites = allow.map { "\($0.count) allowed site(s)" }
            return switch route {
            case .offline: "offline, behind its gateway"
            case .allowlist: "gateway to \(sites ?? "no sites")"
            case .wireguard: "WireGuard tunnel to \(sites ?? "every site")"
            case .socks5: "SOCKS5 proxy to \(sites ?? "every site")"
            }
        }

        public static let maxSites = 1000

        /// Sites separated by commas, spaces or line breaks, in the form `allow` keeps.
        public static func sites(in text: String) -> [String] {
            var seen = Set<String>()
            return text.split { $0 == "," || $0.isWhitespace }.map(canonical).filter { seen.insert($0).inserted }
        }

        static func canonical(_ site: Substring) -> String {
            let s = site.lowercased()
            return s.hasSuffix(".") ? String(s.dropLast()) : s
        }

        /// The gateway checks the same (gateway/internal/gw/policy.go), and has the last word.
        public static func isSite(_ site: String) -> Bool {
            let name = site.hasPrefix("*.") ? String(site.dropFirst(2)) : site
            guard (1...253).contains(name.utf8.count) else { return false }
            let labels = name.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
            let dash = UInt8(ascii: "-")
            let isRight = labels.allSatisfy { label in
                (1...63).contains(label.count) && label.first != dash && label.last != dash && label.allSatisfy {
                    (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) || $0 == dash || $0 == UInt8(ascii: "_")
                }
            }
            // An address isn't a name: nothing would ever be looked up for it.
            return isRight && labels.last?.allSatisfy { (0x30...0x39).contains($0) } == false
        }

        /// "name:port", "1.2.3.4:port" or "[2001:db8::1]:port".
        public static func isServer(_ server: String) -> Bool {
            guard let colon = server.lastIndex(of: ":") else { return false }
            let port = server[server.index(after: colon)...], host = String(server[..<colon])
            guard (1...5).contains(port.utf8.count), port.utf8.allSatisfy({ (0x30...0x39).contains($0) }), let n = Int(port),
                  (1...65535).contains(n) else { return false }
            if host.hasPrefix("["), host.hasSuffix("]") {
                var a = in6_addr()
                return inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &a) == 1
            }
            return isAddress(host) || !host.hasPrefix("*") && isSite(canonical(host[...]))
        }

        static func isAddress(_ text: String) -> Bool {
            var a = in_addr()
            // The gateway takes no leading zeros, which some programs read as octal.
            return inet_pton(AF_INET, text, &a) == 1 && !text.split(separator: ".").contains { $0.count > 1 && $0.hasPrefix("0") }
        }

        static func isKey(_ text: String) -> Bool {
            guard text.utf8.count == 44, let data = Data(base64Encoded: text) else { return false }
            return data.count == 32 && data.base64EncodedString() == text
        }

        func validate() throws {
            guard (wireguard != nil) == (route == .wireguard), (socks5 != nil) == (route == .socks5) else {
                throw VitrineError.invalidConfig("the settings of the VPN or proxy are missing, or don't belong to where the VM connects")
            }
            switch route {
            case .offline:
                guard (allow ?? []).isEmpty else { throw VitrineError.invalidConfig("an offline VM can't have allowed sites") }
            case .allowlist:
                try Self.validate(sites: allow ?? [])
            case .wireguard, .socks5:
                if let allow { try Self.validate(sites: allow) }
            }
            if let w = wireguard {
                guard Self.isAddress(w.address) else { throw VitrineError.invalidConfig("the VPN gives no IPv4 address") }
                guard (1...8).contains(w.dns.count), w.dns.allSatisfy(Self.isAddress) else {
                    throw VitrineError.invalidConfig("the VPN needs a DNS server with an IPv4 address (a line like DNS = 10.0.0.1)")
                }
                guard Self.isKey(w.publicKey) else { throw VitrineError.invalidConfig("the VPN server's public key is not a WireGuard key") }
                guard Self.isServer(w.endpoint) else { throw VitrineError.invalidConfig("the VPN server's address must be like vpn.example.com:51820") }
                guard (0...65535).contains(w.keepalive ?? 0) else { throw VitrineError.invalidConfig("bad PersistentKeepalive") }
                guard (576...1500).contains(w.mtu ?? 1420) else { throw VitrineError.invalidConfig("the VPN's MTU must be from 576 to 1500") }
            }
            if let p = socks5 {
                guard Self.isServer(p.server) else { throw VitrineError.invalidConfig("write the proxy as proxy.example.com:1080") }
                guard Self.isAddress(p.dns) else { throw VitrineError.invalidConfig("the DNS server must be an IPv4 address, like \(SOCKS5.usualDNS)") }
                guard p.username.map({ (1...255).contains($0.utf8.count) }) ?? true else { throw VitrineError.invalidConfig("the proxy's user name is too long, or empty") }
            }
        }

        private static func validate(sites: [String]) throws {
            guard !sites.isEmpty else { throw VitrineError.invalidConfig("name at least one site the VM may reach, or choose Offline") }
            guard sites.count <= maxSites else { throw VitrineError.invalidConfig("more than \(maxSites) allowed sites") }
            if let bad = sites.first(where: { !isSite($0) }) {
                throw VitrineError.invalidConfig("“\(bad.prefix(100))” is not a site's name; write example.com, or *.example.com for the names below it")
            }
        }
    }
}
