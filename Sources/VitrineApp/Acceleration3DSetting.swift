import Foundation
import VitrineCore
import VitrineVZ

/// What the "3D acceleration" switch shows for a VM: whether it can be flipped, and the caption under it.
func acceleration3DToggleState(config: VMConfig) -> (enabled: Bool, caption: String?) {
    if let reason = config.acceleration3DUnavailableReason {
        // A VM that already has it on (before a later change made it unavailable) can still turn it off.
        return (config.display.acceleration3D, reason)
    }
    guard config.guestOS == .windows else { return (true, nil) }
    let experimental = String(localized: "Experimental. Direct3D 11 and Vulkan; Direct3D 12 games won't run.")
    guard config.display.acceleration3D else { return (true, experimental) }
    return (true, experimental + "\n" + String(localized: "Restart the VM, then install the 3D driver"))
}

/// Help under the close-action picker once 3D is on (QEMU's virgl blocks migration, so no suspend).
func closeActionHelp(config: VMConfig) -> String? {
    config.display.acceleration3D
        ? String(localized: "VMs with 3D acceleration can't be suspended; closing the window shuts the VM down or keeps it running.")
        : nil
}

/// Turning 3D on first makes sure the runtime is installed (a download), then saves the setting.
/// The switch only flips once both succeed; any failure leaves it off with the error shown.
@MainActor
final class Acceleration3DSwitch: ObservableObject {
    typealias Install = @Sendable (_ progress: @escaping @Sendable (Double) -> Void) async throws -> Void

    @Published private(set) var progress: Double?
    @Published private(set) var isInstalling = false
    @Published var errorMessage: String?
    /// Test hook: sees every progress value after it reaches the main actor.
    var onProgress: ((Double) -> Void)?

    private let install: Install

    init(install: @escaping Install = { progress in try await ensureRuntime3DInstalled(progress: progress) }) { self.install = install }

    func turnOn(apply: () throws -> Void) async {
        guard !isInstalling else { return }
        errorMessage = nil
        isInstalling = true
        progress = 0
        defer { isInstalling = false; progress = nil }
        // The installer may report from a background queue: funnel values through a stream the main actor reads.
        let (values, sink) = AsyncStream<Double>.makeStream()
        let reader = Task { @MainActor [weak self] in
            for await f in values { self?.progress = f; self?.onProgress?(f) }
        }
        do {
            do { try await install { sink.yield($0) } } catch { sink.finish(); await reader.value; throw error }
            sink.finish()
            await reader.value
            try apply()
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Downloads the 3D runtime unless it is already installed.
func ensureRuntime3DInstalled(progress: @escaping @Sendable (Double) -> Void) async throws {
    _ = try await Runtime3DInstaller.ensureInstalled(progress: progress)
}
