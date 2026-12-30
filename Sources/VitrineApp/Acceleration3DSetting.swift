import Foundation
import VitrineCore
import VitrineQEMU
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
    return (true, String(localized: "Experimental. Direct3D 11; Direct3D 12 games won't run.")
        + " " + windows3DWindowFollowNote)
}

/// The 3D driver offers a list of modes; the agent picks the closest one to the window (agent 0.5+).
var windows3DWindowFollowNote: String {
    String(localized: "The display follows the window size (the closest mode the 3D driver offers) only with the Vitrine agent 0.5 or later.")
}

/// The "Install 3D Driver" button: shown for Windows on QEMU with 3D on, usable only while the VM
/// runs in this app (installing reaches into the running guest), unlike the 3D switch itself.
func windows3DDriverButtonState(config: VMConfig, state: VirtualMachineController.RunState,
                                runsElsewhere: Bool) -> (shown: Bool, enabled: Bool, caption: String) {
    guard config.guestOS == .windows, config.effectiveBackend == .qemu, config.display.acceleration3D else {
        return (false, false, "")
    }
    guard state == .running, !runsElsewhere else {
        return (true, false, String(localized: "Start the VM, then install the 3D driver to use 3D acceleration in Windows."))
    }
    return (true, true, String(localized: "Installs the viogpu3d driver in Windows through Vitrine's guest agent or SSH."))
}

/// Under Basic display while it is on for the 3D driver's removal (3D was turned off on Windows):
/// what Vitrine will do, why it couldn't yet, or that it is done; nil otherwise.
func windows3DDriverRemovalNote(config: VMConfig) -> String? {
    if config.windows3DDriverRemoved == true {
        return String(localized: "Vitrine removed the 3D driver. Basic display turns off when the VM is next shut down (not suspended).")
    }
    guard config.windows3DDriverRemovalPending == true else { return nil }
    guard let failure = config.windows3DDriverRemovalFailure else { return windows3DDriverPendingNote }
    // The reason is English, like other errors from the guest.
    return windows3DDriverPendingNote + " "
        + String(localized: "Vitrine couldn't remove it yet: \(failure). If the guest agent in Windows is old, update it (vitrinectl agent install \(config.name)), or remove the driver by hand as above.")
}

var windows3DDriverPendingNote: String {
    String(localized: "3D acceleration was turned off, and its driver shows nothing without it. Vitrine removes the 3D driver once the running guest is reachable (through its guest agent, or over SSH), then turns Basic display off once the VM is shut down (not suspended). If Vitrine can't reach it: in Device Manager, uninstall “Red Hat VirtIO GPU 3D controller” and delete its driver first, then turn Basic display off. Turning it off before the driver is removed leaves Windows with a black screen.")
}

/// Downloads viogpu3d and installs it in the running guest (see `Windows3DDriver`), then says what happened.
@MainActor
final class Windows3DDriverButton: ObservableObject {
    typealias Install = @MainActor () async throws -> Windows3DDriver.InstallOutcome

    @Published private(set) var isInstalling = false
    @Published private(set) var message: String?
    @Published private(set) var errorMessage: String?

    func install(_ install: Install) async {
        guard !isInstalling else { return }
        message = nil
        errorMessage = nil
        isInstalling = true
        defer { isInstalling = false }
        do {
            message = Self.message(for: try await install())
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static func message(for outcome: Windows3DDriver.InstallOutcome) -> String {
        switch outcome {
        case .installed(needsRestart: false):
            String(localized: "The 3D driver is installed.")
        case .installed(needsRestart: true):
            String(localized: "The 3D driver is installed. Restart Windows to finish.")
        case .alreadyInstalled:
            String(localized: "The 3D driver is already installed.")
        case .addedToDriverDisc:
            String(localized: "Vitrine couldn't reach Windows (no guest agent or SSH), so the 3D driver was added to the driver disc. Shut Windows down and start it again, then open the VITRINE_DRIVERS disc and run install.cmd.")
        }
    }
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
        case .oldMacGuest: String(localized: "Old Macs have no 3D acceleration.")
        case .x86Guest: String(localized: "3D acceleration needs an Arm (aarch64) guest.")
        case .needsQEMU: String(localized: "3D needs the QEMU backend; move the VM to QEMU first.")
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

extension VMConfig.QEMUConversionNote {
    /// `message` in the app's language, as a sentence.
    var localizedMessage: String {
        switch self {
        case .rosettaOff: String(localized: "Rosetta is turned off: x86_64 programs no longer run.")
        case .nestedVirtualizationOff: String(localized: "Nested virtualization is turned off.")
        case .sharedFolders: String(localized: "Shared folders have to be mounted one by one in the guest; Options shows the commands. While one is mounted, the VM can't be suspended.")
        case .noAddress: String(localized: "The Mac can't reach the VM by its own address any more, only through forwarded ports.")
        case .macLoopback: String(localized: "The VM can reach services that only listen on this Mac itself (127.0.0.1).")
        }
    }
}

/// What the user is told before a Linux VM is moved to QEMU.
func qemuConversionMessage(_ config: VMConfig) -> String {
    let start = String(localized: "The VM keeps its disk, name and settings. Vitrine takes a snapshot first; going back to it undoes the move and everything changed in the VM since.")
    return ([start] + config.qemuConversionNotes.map { "• " + $0.localizedMessage }).joined(separator: "\n")
}

/// Moves Linux VMs from Virtualization.framework to QEMU, off the main thread: a sparse disk has to be copied.
/// The app's, not a window's: it goes on when the window closes, and quitting has to stop it.
@MainActor
final class QEMUConversions: ObservableObject {
    typealias Convert = @Sendable (VMBundle, BackupCancellation, @escaping @Sendable (Double) -> Void) throws -> Void

    /// The moves under way, by bundle path.
    @Published private(set) var progress: [String: Double] = [:]
    private var running: [String: (cancellation: BackupCancellation, work: Task<Void, Error>)] = [:]
    private let convert: Convert

    init(convert: @escaping Convert = { _ = try LinuxToQEMU.convert($0, cancellation: $1, progress: $2) }) { self.convert = convert }

    var isBusy: Bool { !running.isEmpty }
    func isMoving(_ bundle: VMBundle) -> Bool { running[bundle.url.path] != nil }

    /// Returns quietly when it was cancelled.
    func run(_ bundle: VMBundle) async throws {
        let path = bundle.url.path
        guard running[path] == nil else { return }
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Moving a VM to QEMU")
        let (values, sink) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancellation = BackupCancellation(), convert = convert
        let work = Task.detached(priority: .userInitiated) {
            defer { sink.finish() }
            try convert(bundle, cancellation) { sink.yield($0) }
        }
        running[path] = (cancellation, work)
        progress[path] = 0
        defer {
            running[path] = nil
            progress[path] = nil
            ProcessInfo.processInfo.endActivity(awake)
        }
        for await value in values { progress[path] = value }
        do { try await work.value } catch VitrineError.cancelled {}
    }

    /// Stops them and waits until the unfinished files are gone.
    func cancelAndWait() async {
        let moves = Array(running.values)
        for move in moves { move.cancellation.cancel() }
        for move in moves { _ = try? await move.work.value }
    }
}
