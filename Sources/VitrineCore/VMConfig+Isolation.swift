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

    /// Takes over from `now` all that decides what the VM reaches of the Mac and the network. An older state of the VM
    /// must not bring back access that was taken away since.
    internal mutating func takeAccess(from now: VMConfig) {
        network = now.network
        shares = now.shares
        features.clipboard = now.features.clipboard
        features.coherence = now.features.coherence
        features.microphone = now.features.microphone
        features.usbConnect = now.features.usbConnect
        features.gdbPort = now.features.gdbPort
        // The time zone tells where the Mac is.
        features.timeSync = now.features.timeSync
        features.timeZone = now.features.timeZone
        features.isolated = now.features.isolated
        features.sandbox = now.features.sandbox
    }

    /// Files of the Mac outside the bundle that the VM reads.
    internal var hostFiles: Set<String> {
        var paths = disks.map(\.path) + (extraMedia ?? []) + [installMedia, driverMedia].compactMap { $0 }
        if case .kernel(let kernel, let initrd, _)? = boot { paths += [kernel, initrd].compactMap { $0 } }
        return Set(paths.filter { !SnapshotStore.isRelativePath($0) })
    }
}
