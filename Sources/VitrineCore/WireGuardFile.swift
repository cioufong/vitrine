import Foundation

/// A tunnel as VPN services and WireGuard's own tools hand it out: a .conf file.
public struct WireGuardFile: Sendable {
    public let tunnel: VMConfig.NetworkConfig.Gateway.WireGuard
    public let secret: GatewaySecret

    public static func read(_ url: URL) throws -> WireGuardFile {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maxSize + 1) ?? Data()
        guard data.count <= maxSize, let text = String(data: data, encoding: .utf8) else { throw bad("this is not a WireGuard file") }
        return try WireGuardFile(text)
    }

    private static let maxSize = 64 << 10

    private static func bad(_ message: String) -> VitrineError { .invalidConfig(message) }

    /// Messages never quote a line: it could be a key.
    public init(_ text: String) throws {
        typealias Gateway = VMConfig.NetworkConfig.Gateway
        var section = "", peers = 0
        var values: [String: String] = [:]
        let text = text.hasPrefix("\u{feff}") ? String(text.dropFirst()) : text
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                section = line.lowercased()
                guard section == "[interface]" || section == "[peer]" else { throw Self.bad("this is not a WireGuard file") }
                if section == "[peer]" { peers += 1 }
                continue
            }
            guard !section.isEmpty, let equals = line.firstIndex(of: "=") else { throw Self.bad("this is not a WireGuard file") }
            let name = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let key = section + name
            guard Self.known.contains(key) else {
                throw Self.bad("the WireGuard file has a setting that Vitrine doesn't know\(Self.isWord(name) ? " (\(name))" : "")")
            }
            if Self.commands.contains(key) { continue }
            if let old = values[key] {
                guard Self.lists.contains(key) else { throw Self.bad("the WireGuard file sets \(name) twice") }
                values[key] = old + "," + value
            } else {
                values[key] = value
            }
        }
        guard peers == 1 else { throw Self.bad("the WireGuard file must have exactly one [Peer], the VPN's server") }
        func list(_ key: String) -> [String] {
            (values[key] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        func number(_ key: String) throws -> Int? {
            guard let v = values[key], v.lowercased() != "off" else { return nil }
            guard let n = Int(v) else { throw Self.bad("the WireGuard file has a bad number") }
            return n
        }
        let everything = Set(list("[peer]allowedips"))
        guard everything.contains("0.0.0.0/0") || everything.isSuperset(of: ["0.0.0.0/1", "128.0.0.0/1"]) else {
            throw Self.bad("this VPN takes only some addresses (AllowedIPs), and a VM can only send everything through it; ask for a file with AllowedIPs = 0.0.0.0/0")
        }
        guard let address = list("[interface]address").map({ String($0.prefix { $0 != "/" }) }).first(where: Gateway.isAddress) else {
            throw Self.bad("the WireGuard file gives no IPv4 address")
        }
        guard let privateKey = values["[interface]privatekey"], Gateway.isKey(privateKey) else { throw Self.bad("the WireGuard file has no valid PrivateKey") }
        let preshared = values["[peer]presharedkey"]
        guard preshared.map(Gateway.isKey) ?? true else { throw Self.bad("the WireGuard file has no valid PresharedKey") }
        tunnel = .init(address: address, dns: list("[interface]dns").filter(Gateway.isAddress), // others are IPv6, or search domains
                       publicKey: values["[peer]publickey"] ?? "", endpoint: values["[peer]endpoint"] ?? "",
                       keepalive: try number("[peer]persistentkeepalive"), mtu: try number("[interface]mtu"))
        try Gateway(wireguard: tunnel).validate()
        secret = GatewaySecret(privateKey: privateKey, presharedKey: preshared)
    }

    private static let lists: Set = ["[interface]address", "[interface]dns", "[peer]allowedips"]
    /// Never run, and there can be several of each.
    private static let commands: Set = ["[interface]preup", "[interface]postup", "[interface]predown", "[interface]postdown"]
    /// The last line is about the computer the file was meant for, and does nothing here.
    private static let known = lists.union(commands).union([
        "[interface]privatekey", "[interface]mtu", "[peer]publickey", "[peer]presharedkey", "[peer]endpoint", "[peer]persistentkeepalive",
        "[interface]listenport", "[interface]table", "[interface]fwmark", "[interface]saveconfig",
    ])

    private static func isWord(_ s: String) -> Bool { (1...30).contains(s.utf8.count) && s.utf8.allSatisfy { (0x61...0x7a).contains($0) || (0x30...0x39).contains($0) } }
}
