import AppKit
import SwiftUI
import VitrineCore
import VitrineVZ

/// Moves VMs to other folders and disks (Move To… in a VM's menu), off the main thread. The app's, not a window's: a
/// move goes on when the window closes, and quitting has to stop it.
@MainActor
final class VMMoves: ObservableObject {
    typealias Engine = @Sendable (VMBundle, URL?, BackupCancellation, @escaping @Sendable (VMMove.Progress) -> Void) throws -> VMMove.Outcome

    /// The moves under way, by bundle path.
    @Published private(set) var progress: [String: VMMove.Progress] = [:]
    private var running: [String: (cancellation: BackupCancellation, work: Task<VMMove.Outcome, Error>)] = [:]
    private let engine: Engine

    init(engine: @escaping Engine = { try VMMove.move($0, to: $1, cancellation: $2, progress: $3) }) { self.engine = engine }

    var isBusy: Bool { !running.isEmpty }
    func isMoving(_ bundle: VMBundle) -> Bool { running[bundle.url.path] != nil }

    /// nil when it was cancelled.
    func run(_ bundle: VMBundle, to folder: URL?) async throws -> VMMove.Outcome? {
        let path = bundle.url.path
        guard running[path] == nil else { return nil }
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Moving a VM")
        let (values, sink) = AsyncStream<VMMove.Progress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let cancellation = BackupCancellation(), engine = engine
        let work = Task.detached(priority: .userInitiated) {
            defer { sink.finish() }
            return try engine(bundle, folder, cancellation) { sink.yield($0) }
        }
        running[path] = (cancellation, work)
        progress[path] = .init(stage: .copying, fraction: 0)
        defer {
            running[path] = nil
            progress[path] = nil
            ProcessInfo.processInfo.endActivity(awake)
        }
        for await value in values { progress[path] = value }
        do { return try await work.value } catch VitrineError.cancelled { return nil }
    }

    func cancel(_ bundle: VMBundle) { running[bundle.url.path]?.cancellation.cancel() }

    /// Stops them and waits until the unfinished copies are gone.
    func cancelAndWait() async {
        let moves = Array(running.values)
        for move in moves { move.cancellation.cancel() }
        for move in moves { _ = try? await move.work.value }
    }
}

/// What moves and moved VMs say, in the app's language.
enum VMMoveText {
    static func message(for error: Error, bundle: Bundle = .main) -> String {
        switch error {
        case let refusal as VMMove.Refusal: return message(for: refusal, bundle: bundle)
        case let problem as VMLocation.ProblemError: return message(for: problem, bundle: bundle)
        case let left as VMMove.Leftover: return message(for: left, bundle: bundle)
        case let failure as VMMove.Failure: return message(for: failure, bundle: bundle)
        case let failed as VMMove.Unfinished: return message(for: failed.reason, bundle: bundle) + "\n" + message(for: failed.left, bundle: bundle)
        case let earlier as VMMove.NotOver:
            return ([String(localized: "An earlier move of “\(earlier.name)” isn't over yet.", bundle: bundle)] + earlier.problems.map { message(for: $0, bundle: bundle) })
                .joined(separator: "\n")
        case let error as OldMacSuspended: return OldMacText.suspended(error.system, bundle: bundle)
        case let refusal as OldMacDisc.Refusal: return OldMacText.message(for: refusal, bundle: bundle)
        case is BackupError: return BackupText.message(for: error, bundle: bundle)
        default: return error.localizedDescription
        }
    }

    static func message(for failure: VMMove.Failure, bundle: Bundle = .main) -> String {
        switch failure {
        case .file(let action, let path, let code):
            let reason = reason(code, bundle: bundle)
            switch action {
            case .read, .open, .clone: return String(localized: "\(path) can't be read: \(reason)", bundle: bundle)
            case .write, .create, .lock, .change, .copyAttributes: return String(localized: "\(path) can't be written: \(reason)", bundle: bundle)
            case .remove: return String(localized: "\(path) can't be removed: \(reason)", bundle: bundle)
            }
        case .unrecognizable(let path): return String(localized: "Vitrine wouldn't recognize the disk with \(path) again once it was disconnected.", bundle: bundle)
        case .faultyDisk(let path):
            return String(localized: "\(path) isn't on the disk as it was written, so the disk may be faulty. The virtual machine stays where it was.", bundle: bundle)
        case .incomplete: return String(localized: "The copy isn't complete. The virtual machine stays where it was.", bundle: bundle)
        case .fileChanged(let path): return String(localized: "\(path) changed while it was being copied. Try again.", bundle: bundle)
        case .settingsChanged(let name): return String(localized: "The settings of “\(name)” changed during the move. Try again.", bundle: bundle)
        case .entryChanged(let name, let path): return String(localized: "\(path) changed while “\(name)” was being moved. Try again.", bundle: bundle)
        case .wasCopy(let name, let path):
            return String(localized: "\(path) was the unfinished copy of an interrupted move, and was removed. “\(name)” is where it was before.", bundle: bundle)
        case .isBeingMoved(let name, let path): return String(localized: "“\(name)” is being moved to \(path).", bundle: bundle)
        case .strayCopy(let name, let path):
            return String(localized: "“\(name)” in \(path) is the copy of an interrupted move, maybe from another Mac. If you are sure that it is the one to keep, delete the file \(VMMove.markerName) in it.", bundle: bundle)
        case .isVM(let path): return String(localized: "\(path) is a virtual machine itself. Nothing was removed.", bundle: bundle)
        case .otherFiles(let folder, let names): return String(localized: "There are other files in \(folder): \(names). Move them elsewhere first.", bundle: bundle)
        case .other(let reason): return reason
        }
    }

    /// The usual reasons of files that can't be used; the others as macOS has them, which is in English.
    private static func reason(_ code: Int32, bundle: Bundle) -> String {
        switch code {
        case ENOSPC, EDQUOT: String(localized: "the disk is full.", bundle: bundle)
        case EACCES, EPERM: String(localized: "you have no permission.", bundle: bundle)
        case EROFS: String(localized: "the disk can only be read.", bundle: bundle)
        case EIO, ENXIO, ENODEV: String(localized: "the disk doesn't answer. It may be disconnected or faulty.", bundle: bundle)
        case ENOENT: String(localized: "it isn't there any more.", bundle: bundle)
        case EEXIST, ENOTEMPTY: String(localized: "something with this name is there already.", bundle: bundle)
        default: "\(String(cString: strerror(code))) (\(code))"
        }
    }

    /// What a VM's window says about how its last run ended.
    @MainActor static func lastError(of controller: VirtualMachineController) -> String? {
        controller.runProblem.map { message(for: $0, name: controller.bundle.name) } ?? controller.lastError
    }

    static func message(for problem: VirtualMachineController.RunProblem, name: String, bundle: Bundle = .main) -> String {
        switch problem {
        case .diskLost: String(localized: "The disk with “\(name)” was disconnected while the virtual machine was running, so it was turned off.", bundle: bundle)
        case .didNotStop:
            String(localized: "macOS didn't turn “\(name)” off. Try Force Stop again. If that doesn't help, quit Vitrine, which ends the virtual machine.", bundle: bundle)
        }
    }

    static func message(for refusal: VMMove.Refusal, bundle: Bundle = .main) -> String {
        switch refusal {
        case .inUse: String(localized: "The virtual machine is running or busy. Shut it down before moving it.", bundle: bundle)
        case .isInLibrary: String(localized: "The virtual machine is in the library already.", bundle: bundle)
        case .notInLibrary: String(localized: "Only a virtual machine of the library can be moved.", bundle: bundle)
        case .installing: String(localized: "This virtual machine was never finished being created, so it can't be moved.", bundle: bundle)
        case .suspended: String(localized: "The virtual machine is suspended. Resume it and shut it down first.", bundle: bundle)
        case .unfinishedRestore(let path): String(localized: "Going back to a snapshot was interrupted. Recover the original files in \(path) first.", bundle: bundle)
        case .unfinishedDisposableRun: String(localized: "The last run, whose changes are to be discarded, was cut short. Start the virtual machine and shut it down once first.", bundle: bundle)
        case .namesItsOwnFile(let path): String(localized: "The settings name the file \(path) in the virtual machine by its full path, which a move would break.", bundle: bundle)
        case .namesFileBeside(let path): String(localized: "The settings name the file \(path) by its place next to the virtual machine, which a move would break.", bundle: bundle)
        case .noFolder(let path): String(localized: "There is no folder \(path).", bundle: bundle)
        case .exists(let path): String(localized: "\(path) already exists.", bundle: bundle)
        case .network: String(localized: "A virtual machine can't be kept in a network folder: two Macs could start it at the same time.", bundle: bundle)
        case .readOnly: String(localized: "This disk can only be read.", bundle: bundle)
        case .notAPFS: String(localized: "This disk isn't formatted as APFS, so the empty space in the virtual machine would take up room too. Choose an APFS disk.", bundle: bundle)
        case .noPermission: String(localized: "You have no permission to save in this folder.", bundle: bundle)
        case .unrecognizable: String(localized: "Vitrine wouldn't recognize this disk again once it was disconnected.", bundle: bundle)
        case .twoDisks: String(localized: "Two connected disks have the same identity: one is a copy of the other. Disconnect one of them.", bundle: bundle)
        case .insideLibrary: String(localized: "This folder is in the library. Choose one outside.", bundle: bundle)
        case .insideVM: String(localized: "This folder is in a virtual machine.", bundle: bundle)
        case .insideTrash: String(localized: "This folder is in the Trash.", bundle: bundle)
        case .synced: String(localized: "This folder is synced with the cloud, which would upload the virtual machine and could take its files away.", bundle: bundle)
        }
    }

    static func message(for left: VMMove.Leftover, bundle: Bundle = .main) -> String {
        func connect(_ volume: String, _ twice: Bool, _ note: String) -> String {
            if twice { return message(for: .init(name: "", problem: .twoVolumes(volume: volume)), bundle: bundle) }
            return String(localized: "Connect the disk “\(volume)”. If it is gone for good, delete the folder \(note).", bundle: bundle)
        }
        func advice(_ ifGone: VMMove.Leftover.IfGone, _ name: String) -> String {
            switch ifGone {
            case .forget:
                String(localized: "If the disk is gone for good, remove “\(name)” from the library. The original then takes its place again.", bundle: bundle)
            case .delete(let note, hasCopy: false): String(localized: "If the disk is gone for good, delete the folder \(note).", bundle: bundle)
            case .delete(let note, hasCopy: true):
                String(localized: "If the disk is gone for good, delete the folder \(note). What had been copied of the virtual machine is in it.", bundle: bundle)
            }
        }
        switch left {
        case .waiting(let name, let reason, let original, let ifGone):
            let text = String(localized: "The interrupted move of “\(name)” can't be finished yet: \(message(for: reason, bundle: bundle))", bundle: bundle)
            return ([text] + [original.map { String(localized: "The original is in \($0).", bundle: bundle) }, ifGone.map { advice($0, name) }].compactMap { $0 })
                .joined(separator: "\n")
        case .replaced(let name, let by, let left):
            return String(localized: "The interrupted move of “\(name)” can't be finished: something else is in \(by). What the move left is in \(left).", bundle: bundle)
        case .putAside(let name, let original):
            return String(localized: "The interrupted move of “\(name)” can't be finished: another virtual machine has its place in the library, and the original is in \(original). Keep the one you want and delete the other.", bundle: bundle)
        case .original(let name, let volume, let twice, let note):
            return String(localized: "“\(name)” was moved, but the original still has to go to the Trash.", bundle: bundle) + " " + connect(volume, twice, note)
        case .remains(let name, let volume, let twice, let note):
            return String(localized: "The interrupted move of “\(name)” left an unfinished copy that has to be removed.", bundle: bundle) + " " + connect(volume, twice, note)
        case .notTrashed(let path, let reason):
            return String(localized: "The original couldn't be put in the Trash: \(message(for: reason, bundle: bundle)) Delete it yourself: \(path)", bundle: bundle)
        case .onlyOriginal(let name, let original):
            return String(localized: "“\(name)” isn't in the library any more. The original is still in \(original). Move it into the library to use it, or delete it if you don't need it.", bundle: bundle)
        case .left(let name, let path):
            return String(localized: "Something is left of the move of “\(name)” in \(path). Look at it and delete it yourself.", bundle: bundle)
        case .unreadable(let path): return String(localized: "The record of an interrupted move in \(path) can't be read.", bundle: bundle)
        case .failed(let name, let reason): return String(localized: "The move of “\(name)” can't be finished yet: \(message(for: reason, bundle: bundle))", bundle: bundle)
        }
    }

    static func message(for error: VMLocation.ProblemError, bundle: Bundle = .main) -> String {
        switch error.problem {
        case .notConnected(let volume): String(localized: "Connect the disk “\(volume)”", bundle: bundle)
        case .twoVolumes(let volume): String(localized: "Two connected disks say they are “\(volume)”: one is a copy of the other. Disconnect one.", bundle: bundle)
        case .missing(let path): String(localized: "Not found in \(folder(of: path))", bundle: bundle)
        case .otherVM(let path): String(localized: "There is another virtual machine in its place in \(folder(of: path))", bundle: bundle)
        case .renamed(let name): String(localized: "Its folder in the library was renamed. Name it “\(name)” again.", bundle: bundle)
        case .unreadable, .unknownVM: String(localized: "It isn't known where this virtual machine is.", bundle: bundle)
        }
    }

    private static func folder(of path: String) -> String { ((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath }

    /// What the user is told before a move.
    static func confirmation(_ plan: VMMove.Plan, toLibrary: Bool, bundle: Bundle = .main) -> String {
        var lines: [String] = []
        if let size = plan.size {
            lines.append(String(localized: "\(formatBytes(size)) will be copied and checked, which can take a while. The virtual machine can't be used meanwhile.", bundle: bundle))
            lines.append(String(localized: "Then the original goes to the Trash. It takes up its space until you empty the Trash.", bundle: bundle))
        } else {
            lines.append(String(localized: "It stays on the same disk, so this takes only a moment. The original goes to the Trash.", bundle: bundle))
        }
        if !toLibrary {
            if plan.isUnencrypted {
                lines.append(String(localized: "“\(plan.volume)” isn't encrypted: whoever has the disk can read the virtual machine and the password of its account.", bundle: bundle))
            }
            if plan.ignoresOwnership {
                lines.append(String(localized: "“\(plan.volume)” ignores ownership: every user of a Mac that it is connected to can read the virtual machine.", bundle: bundle))
            }
        }
        return lines.joined(separator: "\n\n")
    }
}

extension AppModel {
    func chooseMoveDestination(_ bundle: VMBundle) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Move “\(bundle.name)” To")
        panel.message = String(localized: "Choose a folder on this Mac or on an external disk (APFS).")
        panel.prompt = String(localized: "Choose")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        NSApp.activate()
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        confirmMove(bundle, to: folder)
    }

    /// `folder` nil: back to the library.
    func confirmMove(_ bundle: VMBundle, to folder: URL?) {
        do {
            let plan = try VMMove.plan(bundle, to: folder)
            let alert = NSAlert()
            alert.messageText = folder.map { String(localized: "Move “\(bundle.name)” to “\($0.lastPathComponent)”?") }
                ?? String(localized: "Move “\(bundle.name)” back to the library?")
            alert.informativeText = VMMoveText.confirmation(plan, toLibrary: folder == nil)
            alert.addButton(withTitle: String(localized: "Move"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            NSApp.activate()
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        } catch { return reportMove(error) }
        openControlCenter?()
        Task { await move(bundle, to: folder) }
    }

    func move(_ bundle: VMBundle, to folder: URL?) async {
        do {
            let outcome = try await moves.run(bundle, to: folder)
            finishMoves() // also shows what a move that was stopped couldn't clear up
            guard let outcome else { return }
            selection = bundles.first { $0.name == bundle.name }
            if let problem = outcome.problem {
                alert = .init(title: String(localized: "“\(bundle.name)” was moved, but something is left to do"), message: VMMoveText.message(for: problem))
            }
        } catch {
            finishMoves()
            reportMove(error)
        }
    }

    private func reportMove(_ error: Error) {
        alert = .init(title: String(localized: "Could not move the virtual machine"), message: VMMoveText.message(for: error))
    }

    /// Takes a VM that can't be found any more out of the library.
    func forget(_ vm: UnavailableVM) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Remove “\(vm.name)” from the library?")
        alert.informativeText = String(localized: "Vitrine forgets where the virtual machine is. Nothing is deleted on its disk.")
        alert.addButton(withTitle: String(localized: "Remove"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try VMLibrary.remove(vm) } catch { report(error) }
        finishMoves()
    }

    /// A disk came or went: VMs on it do too, and a move that was cut short may be finished now.
    func watchVolumes() {
        let center = NSWorkspace.shared.notificationCenter, library = VMLibrary.root
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishMoves(in: library) }
            }
        }
    }

    func finishMoves(in library: URL = VMLibrary.root) {
        refresh()
        Task { [weak self] in
            let problems = await Task.detached(priority: .utility) { VMMove.finishInterrupted(in: library) }.value
            guard let self else { return }
            if self.moveProblems != problems { self.moveProblems = problems }
            self.refresh()
        }
    }
}

/// A VM that was moved to where it can't be found now.
struct AwayVMCard: View {
    @EnvironmentObject var model: AppModel
    let vm: UnavailableVM

    private var isDiskAway: Bool {
        switch vm.error.problem {
        case .notConnected, .twoVolumes: true
        default: false
        }
    }

    private var help: String {
        let text = VMMoveText.message(for: vm.error)
        guard case .notConnected = vm.error.problem else { return text }
        return text + "\n" + String(localized: "If the disk is gone for good, choose Remove from Library… in this virtual machine's menu.")
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: isDiskAway ? "externaldrive.badge.xmark" : "questionmark.folder")
                .font(.system(size: 24)).foregroundStyle(.secondary)
                .frame(width: 96, height: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text(vm.name).font(.headline).lineLimit(1)
                Text(VMMoveText.message(for: vm.error)).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    .help(help)
            }
            .opacity(0.6)
            Spacer(minLength: 0)
            if !isDiskAway { Button("Remove…") { model.forget(vm) }.buttonStyle(.borderless) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .contextMenu { Button("Remove from Library…") { model.forget(vm) } }
        .accessibilityElement(children: .combine)
    }
}
