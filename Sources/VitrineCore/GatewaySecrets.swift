import Foundation
import Security

/// What a VM's gateway needs to know and `config.json` must not show.
public struct GatewaySecret: Codable, Equatable, Sendable {
    public var privateKey: String?
    public var presharedKey: String?
    public var password: String?

    public init(privateKey: String? = nil, presharedKey: String? = nil, password: String? = nil) {
        self.privateKey = privateKey
        self.presharedKey = presharedKey
        self.password = password
    }
}

/// The keys and passwords of VMs' VPNs and proxies, in the login keychain: one item for each VM, by its ID.
///
/// Every program of this user can read an item without being asked, as with the other secrets of a VM: Vitrine.app
/// and vitrinectl are separate programs to the keychain, and a VM started by itself has nobody to ask. What the
/// keychain adds is that they aren't in the VM's folder, so not in copies and backups of it either.
public enum GatewaySecrets {
    /// Tests use a keychain of their own.
    nonisolated(unsafe) static var keychain: SecKeychain?

    private static let service = "Vitrine VM network"

    /// With the server it is for: an older snapshot, or a `config.json` changed by hand, must not send it to another one.
    private struct Item: Codable {
        var server: String
        var secret: GatewaySecret
    }

    private static func server(_ gateway: VMConfig.NetworkConfig.Gateway) -> String? {
        switch gateway.route {
        case .offline, .allowlist: nil
        case .wireguard: gateway.wireguard.map { "wireguard \($0.publicKey)" } // only its owner can read what is sent to it
        case .socks5: gateway.socks5.flatMap { p in p.username.map { "socks5 \(p.server) \($0)" } }
        }
    }

    /// nil if the route needs none.
    public static func secret(for config: VMConfig) throws -> GatewaySecret? {
        guard config.network.mode == .gateway, let gateway = config.network.gateway, let server = server(gateway) else { return nil }
        guard let data = try read(config.id), let item = try? JSONDecoder().decode(Item.self, from: data), item.server == server else {
            throw VitrineError.invalidConfig(gateway.route == .wireguard
                ? "the key of \(config.name)'s VPN is not in this Mac's keychain (copies and restored VMs don't have it). Choose its WireGuard file again."
                : "the password of \(config.name)'s proxy is not in this Mac's keychain (copies and restored VMs don't have it). Enter it again.")
        }
        return item.secret
    }

    /// Keeps `secret` for `config` while `save` stores the settings; if that fails, all is as before.
    public static func keep(_ secret: GatewaySecret?, for config: VMConfig, while save: () throws -> Void) throws {
        guard let secret, let gateway = config.network.gateway, let server = server(gateway) else {
            // Going offline must work with a locked keychain too. What stays there is of no use without its server.
            try save()
            return forget(config.id)
        }
        let before = try read(config.id)
        try write(JSONEncoder().encode(Item(server: server, secret: secret)), config.id)
        do { try save() } catch {
            if let before { try? write(before, config.id) } else { try? remove(config.id) }
            throw error
        }
    }

    public static func forget(_ id: UUID) { try? remove(id) }

    private static func query(_ id: UUID) -> [CFString: Any] {
        var q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: id.uuidString]
        if let keychain { q[kSecMatchSearchList] = [keychain] }
        return q
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            let hint = status == errSecInteractionNotAllowed ? " (is it locked? `security unlock-keychain` unlocks it)" : ""
            throw VitrineError.io("the keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")\(hint)")
        }
    }

    private static func read(_ id: UUID) throws -> Data? {
        var q = query(id)
        q[kSecReturnData] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return found as? Data
    }

    private static func write(_ data: Data, _ id: UUID) throws {
        let status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status != errSecItemNotFound { return try check(status) }
        var q = query(id)
        q[kSecMatchSearchList] = nil
        if let keychain { q[kSecUseKeychain] = keychain }
        q[kSecAttrLabel] = service
        q[kSecValueData] = data
        q[kSecAttrAccess] = try openToAllPrograms()
        try check(SecItemAdd(q as CFDictionary, nil))
    }

    private static func remove(_ id: UUID) throws {
        let status = SecItemDelete(query(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func openToAllPrograms() throws -> SecAccess {
        var access: SecAccess?
        try check(SecAccessCreate(service as CFString, [] as CFArray, &access))
        var list: CFArray?
        try check(SecAccessCopyACLList(access!, &list))
        for acl in list as? [SecACL] ?? [] where (SecACLCopyAuthorizations(acl) as? [String])?.contains(kSecACLAuthorizationDecrypt as String) == true {
            try check(SecACLSetContents(acl, nil, service as CFString, [])) // nil: any program
        }
        return access!
    }
}
