import Foundation

/// The addresses a VM's gateway had told it for allowed sites when the VM was suspended. The guest still knows them after
/// it is resumed and doesn't ask again, but its new gateway would refuse them.
public struct GatewayMemory: Codable, Equatable, Sendable {
    /// The settings they were given under: they count for no others.
    var settings: VMConfig.NetworkConfig.Gateway
    /// Seconds that each still counted.
    var granted: [String: Int]

    /// Replaces what an earlier suspend left; nil or none: only removes it.
    public static func save(_ granted: [String: Int]?, for config: VMConfig, in bundle: VMBundle) {
        try? FileManager.default.removeItem(at: bundle.suspendedGatewayURL)
        guard config.network.mode == .gateway, let settings = config.network.gateway, let granted, !granted.isEmpty,
              let data = try? JSONEncoder().encode(GatewayMemory(settings: settings, granted: granted)) else { return }
        // Without it the VM only has to ask again, so it isn't worth failing a suspend.
        FileManager.default.createFile(atPath: bundle.suspendedGatewayURL.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    /// For a VM about to be resumed; nil if it starts from its disk or its settings have changed.
    public static func load(for config: VMConfig, in bundle: VMBundle) -> [String: Int]? {
        guard bundle.hasSavedState, let data = try? Data(contentsOf: bundle.suspendedGatewayURL),
              let memory = try? JSONDecoder().decode(GatewayMemory.self, from: data),
              config.network.mode == .gateway, memory.settings == config.network.gateway else { return nil }
        return memory.granted
    }
}
