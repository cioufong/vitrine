import Foundation
import VitrineCore
import VitrineVZ

/// What the "3D acceleration" switch shows for a VM: whether it can be flipped, and the caption under it.
/// 3D changes the hardware a VM is built with, and a saved state can't be resumed under different
/// hardware: only a VM that is shut down (not running anywhere, nothing suspended) may change it.
func acceleration3DChangeBlocked(state: VirtualMachineController.RunState, hasSavedState: Bool,
                                 runsElsewhere: Bool) -> Bool {
    (state != .stopped && state != .error) || hasSavedState || runsElsewhere
}

func acceleration3DToggleState(config: VMConfig, locked: Bool = false) -> (enabled: Bool, caption: String?) {
    // Why 3D isn't available comes first: "shut down to change it" would be untrue for such a VM.
    if let reason = config.acceleration3DUnavailability {
        // A VM that already has it on (before a later change made it unavailable) can still turn it off.
        return (config.display.acceleration3D && !locked, reason.localizedMessage)
    }
    if locked { return (false, String(localized: "Shut down the VM to change 3D acceleration.")) }
    guard config.guestOS == .windows else { return (true, vdagentNote) }
    let experimental = String(localized: "Experimental. Direct3D 11 and Vulkan; Direct3D 12 games won't run.")
    guard config.display.acceleration3D else { return (true, experimental) }
    return (true, experimental + "\n" + String(localized: "Restart the VM, then install the 3D driver"))
}

/// SPICE passes the window size to the guest only through spice-vdagent.
private var vdagentNote: String {
    String(localized: "For the display to follow the window size, install spice-vdagent in the guest.")
}

extension VMConfig.Acceleration3DUnavailability {
    /// `message` in the app's language, as a sentence.
    var localizedMessage: String {
        switch self {
        case .macOSGuest: String(localized: "macOS guests already have Metal acceleration.")
        case .x86Guest: String(localized: "3D acceleration needs an Arm (aarch64) guest.")
        case .needsQEMU: String(localized: "3D needs the QEMU backend; create the VM on QEMU.")
        case .windowsNotYet: String(localized: "Windows 3D acceleration arrives with the 3D driver installer.")
        case .windowsSetup: String(localized: "Turn 3D on after Windows setup has finished.")
        case .windowsBasicDisplay: String(localized: "Turn off Basic display after installing the virtio drivers.")
        }
    }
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

    /// `isBlocked` is asked again after the download: the VM may have been started meanwhile.
    func turnOn(isBlocked: () -> Bool, apply: () throws -> Void) async {
        guard !isInstalling else { return }
        errorMessage = nil
        if isBlocked() { errorMessage = String(localized: "Shut down the VM to change 3D acceleration."); return }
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
            if isBlocked() { errorMessage = String(localized: "Shut down the VM to change 3D acceleration."); return }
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
