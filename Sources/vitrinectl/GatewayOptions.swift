import Foundation
import VitrineCore

/// `vitrinectl set` ▸ a VPN or proxy of the VM's own.
struct GatewayOptions {
    typealias Gateway = VMConfig.NetworkConfig.Gateway

    /// The gateway that `--network` asks for, with what goes to the keychain. nil: `--network` isn't given, or is another network.
    private(set) var chosen: (gateway: Gateway, secret: GatewaySecret?)?
    /// `--sites`: `.some(nil)` is every site.
    private let sites: [String]??

    /// Reads the file and the password; changes nothing.
    init(_ args: Args) throws {
        sites = args.options["sites"].map { $0.lowercased() == "any" ? nil : Gateway.sites(in: $0) }
        guard args.options["password"] == nil else {
            throw VitrineError.invalidConfig("--password would show the password to other programs; use --password-stdin")
        }
        let network = args.options["network"] ?? "", kind = network.lowercased()
        if kind.hasPrefix("wireguard:") {
            let path = (String(network.dropFirst("wireguard:".count)) as NSString).expandingTildeInPath
            let file = try WireGuardFile.read(URL(fileURLWithPath: path))
            chosen = (Gateway(wireguard: file.tunnel), file.secret)
        } else if kind.hasPrefix("socks5:") {
            let user = args.options["proxy-user"], password = args.password(new: false)
            guard (user == nil) == (password == nil) else {
                throw VitrineError.invalidConfig("a proxy that asks who you are needs --proxy-user and --password-stdin")
            }
            guard (password ?? "").utf8.count <= 255 else { throw VitrineError.invalidConfig("the proxy's password is too long") }
            chosen = (Gateway(socks5: .init(server: String(network.dropFirst("socks5:".count)), username: user,
                                            dns: args.options["proxy-dns"] ?? Gateway.SOCKS5.usualDNS)),
                      password.map { GatewaySecret(password: $0) })
        } else if kind == "offline" {
            chosen = (Gateway(route: .offline), nil)
        } else if kind.hasPrefix("allow:") {
            chosen = (Gateway(route: .allowlist, allow: Gateway.sites(in: String(network.dropFirst("allow:".count)))), nil)
        }
        let isProxy = chosen?.gateway.route == .socks5
        guard isProxy || args.options["proxy-user"] == nil && args.options["proxy-dns"] == nil && !args.flags.contains("password-stdin") else {
            throw VitrineError.invalidConfig("--proxy-user, --password-stdin and --proxy-dns go with --network socks5:<server>:<port>")
        }
    }

    func apply(to c: inout VMConfig) throws {
        if let chosen {
            let before = c.network.gateway
            c.network.mode = .gateway
            c.network.gateway = chosen.gateway
            // Another key or server doesn't lift a restriction; `--sites any` does.
            if [.wireguard, .socks5].contains(chosen.gateway.route), [.wireguard, .socks5].contains(before?.route) {
                c.network.gateway?.allow = before?.allow
            }
        }
        guard let sites else { return }
        guard c.network.mode == .gateway, let route = c.network.gateway?.route, route == .wireguard || route == .socks5 else {
            throw VitrineError.invalidConfig("--sites is for a VM with a VPN or proxy of its own; for others use --network allow:<site>,<site>")
        }
        c.network.gateway?.allow = sites
    }

    func save(_ c: VMConfig, in b: VMBundle) throws {
        guard let chosen else { return try b.saveConfig(c) }
        defer { if let now = c.network.gateway { print("network: \(now.summary)") } }
        try GatewaySecrets.keep(chosen.secret, for: c) { try b.saveConfig(c) }
    }
}
