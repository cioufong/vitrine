import SwiftUI
import AppKit
import Combine
import UniformTypeIdentifiers
import VitrineCore
import VitrineVZ

/// Exporting a VM to a backup file (Export… in a VM's menu), one at a time: the user chooses the file and a
/// password in a sheet, and the export runs off the main thread. The engine (`VMBackup.export`) gives the file its
/// name only once it was read back and checked, so a cancelled or failed export leaves nothing behind.
@MainActor
final class VMExportSession: ObservableObject {
    enum Step: Equatable {
        case setup
        case exporting
        case finished(URL, size: UInt64)
        case failed(String)
    }

    typealias Engine = (VMBundle, URL, String?, BackupCancellation, @escaping (VMBackup.Progress) -> Void) throws -> Void

    /// nil: no export (the sheet is closed). Then the passwords are gone too.
    @Published private(set) var step: Step? {
        didSet {
            switch step {
            case .finished: (password, repeated) = ("", "")
            case nil:
                (password, repeated) = ("", "")
                // It holds the VM's controller.
                stoppedUpdates = nil
            case .setup, .exporting, .failed: break
            }
        }
    }
    @Published private(set) var bundle: VMBundle?
    /// What a backup without a password shows.
    @Published private(set) var readable: [VMBackup.Readable] = []
    @Published private(set) var destination: URL?
    /// Why the chosen file can't be written.
    @Published private(set) var destinationProblem: String?
    @Published private(set) var progress: VMBackup.Progress?
    /// The engine has released the VM.
    @Published private var isReleased = false
    /// The VM doesn't run, here or elsewhere.
    @Published private var isStopped = true
    /// It can be started while the backup is written, and wasn't yet.
    var canStartVM: Bool { isReleased && isStopped }
    @Published private(set) var cancelling = false

    // What the user can change in the sheet.
    @Published var usesPassword = true
    @Published var password = ""
    @Published var repeated = ""

    private let engine: Engine
    private let keepAwake: KeepAwake
    private var stoppedUpdates: AnyCancellable?
    private var cancellation: BackupCancellation?
    private var work: Task<Void, Never>?

    init(engine: @escaping Engine = VMExportSession.export, keepAwake: @escaping KeepAwake = BackupProgress.keepAwake) {
        self.engine = engine
        self.keepAwake = keepAwake
    }

    nonisolated static func export(_ bundle: VMBundle, to url: URL, password: String?, cancellation: BackupCancellation,
                                   progress: @escaping (VMBackup.Progress) -> Void) throws {
        try VMBackup.export(bundle, to: url, password: password,
                            vitrineVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                            cancellation: cancellation, progress: progress)
    }

    var isActive: Bool { step != nil }
    /// Quitting must stop it first.
    var isBusy: Bool { step == .exporting }

    // MARK: Whether the VM can be exported

    /// What keeps the VM from being exported, for its menu. The engine checks again, and more.
    enum Blocker: Equatable { case inUse, suspended, unfinished }

    nonisolated static func blocker(state: VirtualMachineController.RunState, hasLiveBackend: Bool, runsElsewhere: Bool, isInstalling: Bool) -> Blocker? {
        if hasLiveBackend || runsElsewhere { return .inUse }
        switch state {
        case .starting, .running, .paused, .suspending, .stopping: return .inUse
        case .suspended: return .suspended
        case .stopped, .error: return isInstalling ? .unfinished : nil
        }
    }

    nonisolated static func text(for blocker: Blocker, oldMac: VMConfig.OldMacSystem? = nil, bundle: Bundle = .main) -> String {
        switch blocker {
        case .inUse: return BackupText.message(for: BackupError.inUse(""), bundle: bundle)
        case .suspended: return oldMac.map { OldMacText.suspended($0, bundle: bundle) } ?? BackupText.message(for: BackupError.suspended(""), bundle: bundle)
        case .unfinished: return String(localized: "This virtual machine was never finished being created, so it can't be exported.", bundle: bundle)
        }
    }

    // MARK: Setup

    /// `isStopped` says whether the VM runs, on the main actor.
    func begin(_ bundle: VMBundle, isStopped: AnyPublisher<Bool, Never> = Just(true).eraseToAnyPublisher()) {
        guard !isActive else { return }
        self.bundle = bundle
        readable = VMBackup.readable(in: bundle, config: (try? bundle.loadConfig()) ?? VMConfig(name: bundle.name))
        destination = nil
        destinationProblem = nil
        progress = nil
        isReleased = false
        stoppedUpdates = isStopped.sink { [weak self] stopped in MainActor.assumeIsolated { self?.isStopped = stopped } }
        cancelling = false
        usesPassword = true
        step = .setup
    }

    nonisolated static func defaultFileName(for vm: String, on date: Date = Date(), in zone: TimeZone = .current) -> String {
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = zone
        day.dateFormat = "yyyy-MM-dd"
        return "\(vm) \(day.string(from: date)).\(VMBackup.pathExtension)"
    }

    func choose(_ url: URL) {
        guard step == .setup else { return }
        destination = url.pathExtension.lowercased() == VMBackup.pathExtension ? url : url.appendingPathExtension(VMBackup.pathExtension)
        checkDestination()
    }

    /// The save panel offers to replace a file, which the engine never does: say so before any work.
    @discardableResult
    private func checkDestination() -> Bool {
        var info = stat()
        guard let destination else { return false }
        // Also a link to nothing.
        destinationProblem = lstat(destination.path, &info) == 0 ? BackupText.message(for: BackupError.exists(destination.path)) : nil
        return destinationProblem == nil
    }

    enum PasswordProblem: Equatable { case tooShort, different }

    /// What to say below the fields; nothing about one that is still empty.
    nonisolated static func passwordProblem(_ password: String, repeated: String) -> PasswordProblem? {
        if !password.isEmpty, (try? BackupArchive.checkPassword(password)) == nil { return .tooShort }
        return !repeated.isEmpty && repeated != password ? .different : nil
    }

    var passwordProblem: PasswordProblem? { usesPassword ? Self.passwordProblem(password, repeated: repeated) : nil }

    var canStart: Bool {
        step == .setup && destination != nil && destinationProblem == nil && (!usesPassword || !password.isEmpty && !repeated.isEmpty && passwordProblem == nil)
    }

    // MARK: Exporting

    func start() {
        // The file may have come since it was chosen.
        guard canStart, let bundle, let destination, checkDestination() else { return }
        let token = BackupCancellation()
        cancellation = token
        progress = nil
        isReleased = false
        cancelling = false
        step = .exporting
        let password = usesPassword ? password : nil, engine = engine
        let allowSleep = keepAwake("Exporting a virtual machine")
        work = Task {
            defer { allowSleep() }
            do {
                try await VMImportSession.offMain {
                    try engine(bundle, destination, password, token, BackupProgress.steps { progress in
                        // Asked here, between the engine's own steps: it unlocks the VM before it starts to write,
                        // or only afterwards where the files can't be cloned.
                        let isFree = progress.stage != .preparing && !bundle.holdsRunLock
                        DispatchQueue.main.async { MainActor.assumeIsolated {
                            guard self.cancellation === token else { return }
                            self.progress = progress
                            if isFree { self.isReleased = true }
                        } }
                    })
                }
                let size = (try? FileManager.default.attributesOfItem(atPath: destination.path))?[.size] as? UInt64
                step = .finished(destination, size: size ?? 0)
            } catch let e as VitrineError where e == .cancelled {
                step = nil
            } catch {
                step = token.isCancelled ? nil : .failed(BackupText.message(for: error))
            }
            cancellation = nil
        }
    }

    // MARK: Ending

    /// Cancel in the sheet: stops the export, which first removes what it wrote, or closes the sheet.
    func cancel() {
        guard isBusy else { step = nil; return }
        cancelling = true
        cancellation?.cancel()
    }

    /// Back from a failed export to the setup, with what was entered.
    func back() {
        guard case .failed = step else { return }
        step = .setup
        checkDestination()
    }

    func close() { if !isBusy { step = nil } }

    /// For quitting: stops the export and waits until it has cleaned up.
    func cancelAndWait() async {
        guard isBusy else { return }
        cancel()
        await work?.value
    }
}

/// Keeps the Mac from going to sleep by itself until the returned closure is called.
typealias KeepAwake = (_ reason: String) -> () -> Void

/// The engine's progress as the sheets show it.
enum BackupProgress {
    /// Not `SleepGuard`: that one follows the setting for running VMs.
    static let keepAwake: KeepAwake = { reason in
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: reason)
        return { ProcessInfo.processInfo.endActivity(activity) }
    }

    /// Passes on only what can be seen: a new stage, or another percent of it. For one thread.
    static func steps(_ show: @escaping (VMBackup.Progress) -> Void) -> (VMBackup.Progress) -> Void {
        var last: (VMBackup.Progress.Stage, Int)?
        return { progress in
            let step = (progress.stage, Int(progress.fraction * 100))
            if let last, last == step { return }
            last = step
            show(progress)
        }
    }

    static func exportLabel(_ stage: VMBackup.Progress.Stage?, bundle: Bundle = .main) -> String {
        switch stage {
        case .preparing, nil: return String(localized: "Preparing…", bundle: bundle)
        case .writing: return String(localized: "Writing the backup…", bundle: bundle)
        case .checking: return String(localized: "Checking the backup…", bundle: bundle)
        }
    }

    static func restoreLabel(_ stage: VMBackup.Progress.Stage?, bundle: Bundle = .main) -> String {
        switch stage {
        case .preparing, nil: return String(localized: "Preparing…", bundle: bundle)
        case .writing: return String(localized: "Unpacking the backup…", bundle: bundle)
        case .checking: return String(localized: "Checking the virtual machine…", bundle: bundle)
        }
    }
}

extension AppModel {
    /// Export… in a VM's menu. Its sheet is on the Control Center, which has only one at a time: not during an
    /// import, nor another export.
    func beginExport(_ bundle: VMBundle) {
        if isSheetUp {
            alert = Self.busyAlert(String(localized: "Vitrine can't export “\(bundle.name)” now"))
            return
        }
        guard let controller = controller(for: bundle) else { exportSession.begin(bundle); return }
        exportSession.begin(bundle, isStopped: controller.$state.combineLatest($runningElsewhere) { state, elsewhere in
            [.stopped, .error].contains(state) && !elsewhere.contains(bundle.url.path)
        }.eraseToAnyPublisher())
    }

    func chooseExportDestination() {
        guard let bundle = exportSession.bundle else { return }
        let panel = NSSavePanel()
        panel.title = String(localized: "Export a Virtual Machine")
        panel.message = String(localized: "Vitrine never replaces an existing file: choose a new name.")
        panel.prompt = String(localized: "Choose")
        panel.nameFieldStringValue = exportSession.destination?.lastPathComponent ?? VMExportSession.defaultFileName(for: bundle.name)
        if let type = UTType(filenameExtension: VMBackup.pathExtension) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        exportSession.choose(url)
    }
}
