import Foundation

/// Isolation: nothing is shared between the Mac and the VM but its screen, keyboard, mouse and sound output, its network
/// (a setting of its own), and what the user runs or copies through the guest agent.
public extension VMConfig {
    /// What a run uses. The saved settings stay as they are and count again once isolation is off.
    var forRun: VMConfig {
        guard features.isolated else { return self }
        var c = self
        c.shares = []
        c.features.clipboard = false
        c.features.coherence = false
        c.features.microphone = false
        c.features.usbConnect = .keepOnMac
        return c
    }

    static func isolated(_ name: String, _ what: String) -> VitrineError {
        .unsupported("\(name) is isolated from the Mac: \(what)")
    }

    /// Makes this configuration, a fresh clone's, a sandbox for an AI agent: isolated, and offline or limited to `sites`.
    /// It never gets more network than it had.
    mutating func becomeSandbox(sites: [String]?) throws {
        if let sites {
            let had = network.mode == .gateway ? network.gateway : nil
            for site in sites {
                switch (network.mode, had?.route) {
                case (.nat, _): break
                case (.gateway, .allowlist) where (had?.allow ?? []).contains(where: { Self.covers($0, site) }): break
                case (.gateway, .allowlist):
                    throw VitrineError.invalidConfig("the VM this sandbox is made from may not reach \(site), so neither may the sandbox")
                default:
                    throw VitrineError.invalidConfig("the VM this sandbox is made from has no network, or one of its own; its sandboxes are offline (leave out sites)")
                }
            }
            network.gateway = .init(route: .allowlist, allow: sites)
        } else {
            network.gateway = .init(route: .offline)
        }
        network.mode = .gateway
        network.portForwards = []
        shares = []
        features.isolated = true
        features.sandbox = true
        features.startWithVitrine = false
        features.gdbPort = nil
    }

    /// Whether the entry `wide` of a list of allowed sites includes all that `site` stands for.
    static func covers(_ wide: String, _ site: String) -> Bool {
        wide == site || wide.hasPrefix("*.") && site.hasSuffix(wide.dropFirst())
    }

    /// What this configuration opens that `now` keeps closed. An AI agent may not bring that back with an old snapshot.
    func opens(comparedTo now: VMConfig) -> [String] {
        let new = forRun, old = now.forRun
        var out: [String] = []
        if !features.isolated, now.features.isolated { out.append("no isolation") }
        if features.sandbox, !now.features.sandbox { out.append("an agent's right to delete it") }
        let closed = new.network.mode == .none || new.network.mode == .gateway && new.network.gateway?.route == .offline
        let same = new.network.mode == old.network.mode && new.network.gateway == old.network.gateway
            && new.network.networkName == old.network.networkName && new.network.bridgeInterface == old.network.bridgeInterface
        if !closed, !same { out.append("another network") }
        if !new.network.portForwards.allSatisfy(old.network.portForwards.contains) { out.append("other forwarded ports") }
        let had = old.shares.map { [$0.hostPath, "\($0.readOnly)"] }
        if new.shares.contains(where: { s in !had.contains([s.hostPath, "\(s.readOnly)"]) && !had.contains([s.hostPath, "false"]) }) {
            out.append("other shared folders")
        }
        if new.features.clipboard, !old.features.clipboard { out.append("clipboard sharing") }
        if new.features.microphone, !old.features.microphone { out.append("the microphone") }
        if new.features.usbConnect == .connect, old.features.usbConnect != .connect { out.append("new USB devices") }
        return out
    }
}
