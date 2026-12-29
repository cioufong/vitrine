import CryptoKit
import Foundation

/// Moves a VM to another folder or disk, or back to the library
/// (docs/superpowers/specs/2026-12-29-vm-location-design.md).
///
/// At any moment there is one complete VM, and the library says which: the folder with the VM's name in it is
/// the VM, or a pointer to it. A move makes a complete copy, checks it, and then changes what the library says
/// in one step. Before that step the original is the VM, after it the copy.
///
/// Each move has a folder in the library, `.vitrine-move-<UUID>`, with a note of what goes where. It is what
/// `settle` goes by after a crash, and also after an error or a cancel: there is one way to clean up.
public enum VMMove {
    static let prefix = ".vitrine-move-"
    /// A move's folder in the library until it is locked and has its note: nobody takes it for one that was cut short.
    static let newPrefix = ".vitrine-new-move-"
    /// In a copy until the move is over, with the move's UUID. Such a copy isn't started: it may be deleted.
    public static let markerName = ".vitrine-moving"
    private static let noteName = "move.json", lockName = "lock"

    public struct Progress: Equatable, Sendable {
        public enum Stage: Sendable { case copying, checking }
        public var stage: Stage
        public var fraction: Double

        public init(stage: Stage, fraction: Double) {
            self.stage = stage
            self.fraction = fraction
        }
    }

    public struct Outcome: Sendable {
        public var bundle: VMBundle
        /// Where the original is in the Trash.
        public var trashed: URL?
        /// What is left to do.
        public var problem: Leftover?
    }

    /// What of a move can't be settled yet, because a disk isn't connected or what is there isn't what the move left.
    public enum Leftover: Error, LocalizedError, Equatable, Sendable {
        /// The VM can't be found. `original`: where the original is, if it is known. `ifGone`: what to do when the disk never comes back.
        case waiting(name: String, reason: VMLocation.ProblemError, original: String?, ifGone: IfGone?)
        /// Something else has the VM's place in the library.
        case replaced(name: String, by: String, left: String)
        /// The same, and the original was put aside already.
        case putAside(name: String, original: String)
        /// The disk with the original, or with the unfinished copy, isn't there. `note`: what to delete when it never will be.
        case original(name: String, volume: String, twice: Bool, note: String)
        case remains(name: String, volume: String, twice: Bool, note: String)
        case notTrashed(path: String, reason: Failure)
        /// The VM isn't where it was moved to, nor in the library: `original` is what there is of it.
        case onlyOriginal(name: String, original: String)
        case left(name: String, path: String)
        case unreadable(path: String)
        case failed(name: String, reason: Failure)

        public enum IfGone: Equatable, Sendable {
            /// Take the VM out of the library: the original takes its place again.
            case forget
            /// Delete the move's folder. `hasCopy`: what had been copied of the VM is in it.
            case delete(note: String, hasCopy: Bool)
        }

        public var errorDescription: String? {
            func connect(_ volume: String, _ twice: Bool, _ note: String, _ purpose: String) -> String {
                twice ? "two connected disks say they are “\(volume)” (one is a copy of the other); disconnect one \(purpose)"
                    : "connect the disk “\(volume)” \(purpose). If the disk is gone for good, delete the folder \(note)"
            }
            switch self {
            case .waiting(let name, let reason, let original, let ifGone):
                var text = "an interrupted move of \(name) can't be finished yet: \(reason.localizedDescription)"
                if let original { text += ". The original is in \(original)" }
                switch ifGone {
                case .forget: text += ". If the disk is gone for good, take \(name) out of the library (vitrinectl forget \(name)); the original then takes its place again"
                case .delete(let note, let hasCopy):
                    text += ". If the disk is gone for good, delete the folder \(note)" + (hasCopy ? "; what had been copied of the VM is in it" : "")
                case nil: break
                }
                return text
            case .replaced(let name, let by, let left):
                return "an interrupted move of \(name) can't be finished: \(by) isn't the VM. What it left is in \(left)"
            case .putAside(let name, let original):
                return "an interrupted move of \(name) can't be finished: another VM has its place in the library, and the original is in \(original). Keep the one you want and delete the other"
            case .original(let name, let volume, let twice, let note):
                return "\(name) was moved; " + connect(volume, twice, note, "to have the original there moved to the Trash")
            case .remains(let name, let volume, let twice, let note):
                return connect(volume, twice, note, "to have the remains of an interrupted move of \(name) removed")
            case .notTrashed(let path, let reason):
                return "the VM was moved, but the original couldn't be put in the Trash (\(reason.localizedDescription)). Delete it yourself: \(path)"
            case .onlyOriginal(let name, let original):
                return "\(name) isn't in the library any more, but the original is still in \(original). Move it into the library to use it, or delete it if you don't need it"
            case .left(let name, let path): return "something is left of a move of \(name) in \(path); look at it and delete it yourself"
            case .unreadable(let path): return "the note of an interrupted move at \(path) can't be read"
            case .failed(let name, let reason): return "a move of \(name) can't be finished yet: \(reason.localizedDescription)"
            }
        }
    }

    /// What went wrong, in a form that the app can say in the user's language.
    public enum Failure: Error, LocalizedError, Equatable, Sendable {
        public enum Action: String, Sendable { case read, open, write, create, lock, change, remove, clone, copyAttributes = "copy the attributes of" }
        /// `code`: errno.
        case file(Action, path: String, code: Int32)
        case unrecognizable(path: String)
        case faultyDisk(path: String)
        case incomplete
        case fileChanged(path: String)
        case settingsChanged(name: String)
        case entryChanged(name: String, path: String)
        /// The unfinished copy of a move that was used by its path.
        case wasCopy(name: String, path: String)
        case isBeingMoved(name: String, path: String)
        case strayCopy(name: String, path: String)
        /// Taking a VM out of the library.
        case isVM(path: String)
        case otherFiles(folder: String, names: String)
        case other(String)

        /// From errno, as the last call left it.
        static func system(_ action: Action, _ path: String) -> Failure { .file(action, path: path, code: errno) }

        init(_ error: Error) { self = error as? Failure ?? .other(error.localizedDescription) }

        public var errorDescription: String? {
            switch self {
            case .file(let action, let path, let code): return "cannot \(action.rawValue) \(path): \(String(cString: strerror(code)))"
            case .unrecognizable(let path): return "the disk with \(path) can't be recognized again"
            case .faultyDisk(let path): return "\(path) isn't on the disk as it was written; the disk may be faulty. The VM stays where it was"
            case .incomplete: return "the copy of the VM isn't complete; the VM stays where it was"
            case .fileChanged(let path): return "\(path) changed while it was read"
            case .settingsChanged(let name): return "the settings of \(name) changed while it was being moved; try again"
            case .entryChanged(let name, let path): return "\(path) changed while \(name) was being moved; try again"
            case .wasCopy(let name, let path): return "\(path) was the unfinished copy of a move that was cut short, and was removed; \(name) is where it was before"
            case .isBeingMoved(let name, let path): return "\(name) is being moved to \(path)"
            case .strayCopy(let name, let path):
                return "\(name) at \(path) is the copy of a move that was cut short, maybe on another Mac. If you are sure that this is the VM to keep, delete the file \(markerName) in it"
            case .isVM(let path): return "\(path) is a VM itself; nothing was removed"
            case .otherFiles(let folder, let names): return "there are other files in \(folder) (\(names)); move them elsewhere first"
            case .other(let reason): return reason
            }
        }
    }

    /// A move that failed and couldn't clear up after itself.
    public struct Unfinished: Error, LocalizedError, Equatable, Sendable {
        public var reason: Failure
        public var left: Leftover

        public init(reason: Failure, left: Leftover) {
            self.reason = reason
            self.left = left
        }

        public var errorDescription: String? { "\(reason.localizedDescription). \(left.localizedDescription)" }
    }

    /// An earlier move of the VM has to end first.
    public struct NotOver: Error, LocalizedError, Equatable, Sendable {
        public var name: String
        public var problems: [Leftover]

        public init(name: String, problems: [Leftover]) {
            self.name = name
            self.problems = problems
        }

        public var errorDescription: String? { (["another move of \(name) isn't over yet"] + problems.map(\.localizedDescription)).joined(separator: ": ") }
    }

    /// Why a VM can't be moved, or not there.
    public enum Refusal: Error, LocalizedError, Equatable, Sendable {
        case isInLibrary, notInLibrary, installing, suspended, unfinishedRestore(path: String), unfinishedDisposableRun
        case namesItsOwnFile(path: String), namesFileBeside(path: String)
        case noFolder(path: String), exists(path: String), network, readOnly, notAPFS, noPermission, unrecognizable, twoDisks
        case insideLibrary, insideVM, insideTrash, synced
        /// `detail`: who uses the VM, in English.
        case inUse(detail: String)

        public var errorDescription: String? {
            func place(_ reason: String) -> String { "a VM can't be kept there: \(reason)" }
            switch self {
            case .inUse(let detail): return detail
            case .isInLibrary: return "the VM is in the VM library already"
            case .notInLibrary: return "only a VM of the library can be moved"
            case .installing: return "the VM was never finished being created, so it can't be moved"
            case .suspended: return "the VM is suspended; resume it and shut it down before moving it"
            case .unfinishedRestore(let path): return "unfinished snapshot restore at \(path); recover its original files before moving the VM"
            case .unfinishedDisposableRun: return "the VM's last disposable run was cut short; start it and shut it down once before moving it"
            case .namesItsOwnFile(let path): return "the VM's settings name the file \(path) in the VM by its full path, which a move would break"
            case .namesFileBeside(let path): return "the VM's settings name the file \(path) by its place next to the VM, which a move would break"
            case .noFolder(let path): return "there is no folder \(path)"
            case .exists(let path): return "\(path) already exists"
            case .network: return place("the folder is on the network, where two Macs could start the same VM")
            case .readOnly: return place("the disk can only be read")
            case .notAPFS: return place("the disk isn't formatted as APFS, so the VM's empty space would take room too")
            case .noPermission: return place("you have no permission to save in that folder")
            case .unrecognizable: return place("the disk can't be recognized again")
            case .twoDisks: return place("two connected disks have the same identity (one is a copy of the other); disconnect one")
            case .insideLibrary: return place("the folder is in the VM library")
            case .insideVM: return place("the folder is in a VM")
            case .insideTrash: return place("the folder is in the Trash")
            case .synced: return place("the folder is synced with the cloud, which would upload the VM and could take its files away")
            }
        }
    }

    /// For tests.
    struct Hooks {
        enum Step: CaseIterable { case noted, copying, copied, checked, named, ready, switched, unmarked, trashed, undoing }
        /// Called after each step. A `Crash` leaves everything as it is then, as a killed process does.
        var after: (Step) throws -> Void = { _ in }
        var freeSpace: (URL) -> UInt64? = DiskImage.freeSpace
        var trash: (URL) throws -> URL? = { try VMBundle(url: $0).trashWhileLocked() }
        struct Crash: Error {}
        /// Of every move and clean-up. Only tests change it: theirs must not reach the user's Trash.
        nonisolated(unsafe) static var standard = Hooks()
    }

    /// What a move goes by. A place in the library is nil.
    struct Note: Codable {
        var version = 1
        var name: String
        var vmID: UUID
        var from: VMLocation?
        var to: VMLocation?
    }

    /// Whether a move is going on, or was cut short.
    static func isPending(in library: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []).contains { $0.hasPrefix(prefix) }
    }

    // MARK: Before

    /// What the user should know before a move.
    public struct Plan: Equatable, Sendable {
        /// What the VM takes on the other disk; nil within one disk, where a move takes no space.
        public var size: UInt64?
        /// The disk isn't encrypted: whoever has it can read the VM, and the guest's password.
        public var isUnencrypted: Bool
        /// The disk doesn't keep whose files are whose: all users of a Mac can read the VM.
        public var ignoresOwnership: Bool
        /// The disk's name.
        public var volume: String
    }

    /// Throws the reason why the VM can't be moved there. `folder` is where the package goes; nil is the library.
    public static func plan(_ bundle: VMBundle, to folder: URL?, library: URL = VMLibrary.root) throws -> Plan {
        // Says so when it is running.
        try takingLock(of: bundle) { try bundle.withExclusiveLock {} }
        return try plan(bundle, to: folder, library: library, hooks: .standard)
    }

    private static func takingLock(of bundle: VMBundle, _ take: () throws -> Void) throws {
        do { try take() } catch let error as VitrineError {
            guard bundle.lockOwner() != nil else { throw error }
            throw Refusal.inUse(detail: error.localizedDescription)
        }
    }

    static func plan(_ bundle: VMBundle, to folder: URL?, library: URL, hooks: Hooks) throws -> Plan {
        try checkCanMove(bundle, library: library)
        let destination = folder ?? library
        let volume = try checkDestination(destination, isLibrary: folder == nil, library: library)
        let target = destination.appendingPathComponent(bundle.url.lastPathComponent, isDirectory: true)
        let isInLibrary = VMLibrary.pointers(to: bundle.url, in: library).isEmpty
        if folder == nil {
            guard !isInLibrary else { throw Refusal.isInLibrary }
        } else {
            var info = stat()
            guard lstat(target.path, &info) != 0 else { throw Refusal.exists(path: target.path) }
        }
        var size: UInt64?
        if !isSameVolume(bundle.url, destination) {
            let needed = try items(of: bundle.url).reduce(UInt64(0)) { $0 + $1.allocated }
            let space = VMBackup.Space(destination, library: library, hooks: .init(freeSpace: hooks.freeSpace))
            guard !space.isLow(before: needed) else { throw BackupError.noSpace(needed: needed + space.reserve) }
            size = needed
        }
        let values = try? URL(fileURLWithPath: volume.mountPoint).resourceValues(forKeys: [.volumeIsEncryptedKey])
        return Plan(size: size, isUnencrypted: values?.volumeIsEncrypted == false, ignoresOwnership: volume.ignoresOwnership, volume: volume.name)
    }

    private static func checkCanMove(_ bundle: VMBundle, library: URL) throws {
        guard !VMLocation.isPointer(bundle.url), isEntry(library.appendingPathComponent(bundle.url.lastPathComponent, isDirectory: true), of: bundle) else {
            throw Refusal.notInLibrary
        }
        if bundle.isInstalling { throw Refusal.installing }
        if bundle.hasSavedState { throw bundle.oldMacSuspended ?? Refusal.suspended }
        if let recovery = try SnapshotRecovery.workspaces(in: bundle).first {
            throw Refusal.unfinishedRestore(path: recovery.path)
        }
        if DisposableSession(bundle: bundle).isPending {
            throw Refusal.unfinishedDisposableRun
        }
        try checkPaths(of: bundle, in: bundle.configURL)
        for item in try items(of: bundle.url) {
            if item.kind == .file, item.path.hasPrefix("snapshots/"), item.path.hasSuffix("/config.json") {
                try checkPaths(of: bundle, in: bundle.url.appendingPathComponent(item.path))
            }
            if let link = item.link, link.hasPrefix("/"), MCPPathPolicy.isInside(MCPPathPolicy.resolve(link), MCPPathPolicy.resolve(bundle.url.path)) {
                throw Refusal.namesItsOwnFile(path: link)
            }
        }
        _ = try bundle.loadConfig()
    }

    /// Whether `entry`, a folder of the library, is the VM itself or the pointer to it. Not only something of its name.
    private static func isEntry(_ entry: URL, of bundle: VMBundle) -> Bool {
        if VMLocation.isPointer(entry) {
            guard let location = VMLocation.read(from: entry), location.vmID == bundle.storedID else { return false }
            let places = location.candidates(among: VMLocation.Volume.connected())
            return places.count == 1 && isSameFile(places[0], bundle.url)
        }
        return isSameFile(entry, bundle.url)
    }

    private static func isSameFile(_ a: URL, _ b: URL) -> Bool {
        var first = stat(), second = stat()
        return lstat(a.path, &first) == 0 && lstat(b.path, &second) == 0 && first.st_dev == second.st_dev && first.st_ino == second.st_ino
    }

    /// The paths in settings that would lead elsewhere after a move: full ones into the package, and `../` out of it.
    private static func checkPaths(of bundle: VMBundle, in file: URL) throws {
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: file)), package = MCPPathPolicy.resolve(bundle.url.path)
        func strings(in value: Any) -> [String] {
            switch value {
            case let text as String: return [text]
            case let list as [Any]: return list.flatMap(strings)
            case let table as [String: Any]: return table.values.flatMap(strings)
            default: return []
            }
        }
        if let path = strings(in: config).first(where: { text in
            (text.hasPrefix("/") || text.hasPrefix("~")) && MCPPathPolicy.isInside(MCPPathPolicy.resolve(text), package)
        }) {
            throw Refusal.namesItsOwnFile(path: path)
        }
        if let path = strings(in: config).first(where: { text in
            !text.hasPrefix("/") && text.split(separator: "/").contains("..") && FileManager.default.fileExists(atPath: bundle.url.appendingPathComponent(text).path)
        }) {
            throw Refusal.namesFileBeside(path: path)
        }
    }

    private struct Disk { var name: String; var mountPoint: String; var ignoresOwnership: Bool }

    private static func checkDestination(_ folder: URL, isLibrary: Bool, library: URL) throws -> Disk {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw Refusal.noFolder(path: folder.path)
        }
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { throw Failure.system(.read, folder.path) }
        func text<T>(_ field: T) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        let disk = Disk(name: "", mountPoint: text(info.f_mntonname), ignoresOwnership: info.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0)
        guard info.f_flags & UInt32(MNT_LOCAL) != 0 else { throw Refusal.network }
        guard info.f_flags & UInt32(MNT_RDONLY) == 0 else { throw Refusal.readOnly }
        guard text(info.f_fstypename) == "apfs" else { throw Refusal.notAPFS }
        guard access(folder.path, W_OK | X_OK) == 0 else { throw Refusal.noPermission }
        guard let volume = VMLocation.Volume.containing(folder.path) else { throw Refusal.unrecognizable }
        guard VMLocation.Volume.connected().filter({ $0.uuid == volume.uuid }).count == 1 else {
            throw Refusal.twoDisks
        }
        if !isLibrary {
            let resolved = MCPPathPolicy.resolve(folder.path)
            guard !MCPPathPolicy.isInside(resolved, MCPPathPolicy.resolve(library.path)) else { throw Refusal.insideLibrary }
            guard MCPPathPolicy.package(of: resolved) == nil else { throw Refusal.insideVM }
            guard !resolved.split(separator: "/").contains(where: { [".trash", ".trashes"].contains($0.lowercased()) }) else { throw Refusal.insideTrash }
            let home = FileManager.default.homeDirectoryForCurrentUser
            let synced = ["Library/Mobile Documents", "Library/CloudStorage"].map { MCPPathPolicy.resolve(home.appendingPathComponent($0).path) }
            guard !synced.contains(where: { MCPPathPolicy.isInside(resolved, $0) }),
                  (try? URL(fileURLWithPath: resolved).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem != true else {
                throw Refusal.synced
            }
        }
        return Disk(name: volume.name, mountPoint: disk.mountPoint, ignoresOwnership: disk.ignoresOwnership)
    }

    // MARK: The move

    /// Moves a VM that is shut down into `folder`, or back to the library when it is nil. Not for the main thread.
    public static func move(_ bundle: VMBundle, to folder: URL?, library: URL = VMLibrary.root, cancellation: BackupCancellation = .init(),
                            progress: (Progress) -> Void = { _ in }) throws -> Outcome {
        try move(bundle, to: folder, library: library, cancellation: cancellation, hooks: .standard, progress: progress)
    }

    static func move(_ bundle: VMBundle, to folder: URL?, library: URL, cancellation: BackupCancellation, hooks: Hooks,
                     progress: (Progress) -> Void) throws -> Outcome {
        let problems = finishInterrupted(in: library, hooks: hooks)
        try takingLock(of: bundle) { try bundle.acquireRunLock(role: .operation) }
        defer { bundle.releaseRunLock() }
        // Two notes of one VM could contradict each other later.
        if let id = bundle.storedID, notes(in: library).contains(where: { $0.vmID == id }) {
            throw NotOver(name: bundle.name, problems: problems)
        }
        _ = try plan(bundle, to: folder, library: library, hooks: hooks)
        let settings = try Data(contentsOf: bundle.configURL)
        let config = try bundle.config(from: settings)
        let isInLibrary = VMLibrary.pointers(to: bundle.url, in: library).isEmpty
        let package = bundle.url.lastPathComponent, entry = library.appendingPathComponent(package, isDirectory: true)

        var note = Note(name: bundle.name, vmID: config.id)
        if !isInLibrary {
            note.from = VMLocation(of: bundle.url, vmID: config.id, network: config.network)
            guard note.from != nil else { throw Failure.unrecognizable(path: bundle.url.path) }
        }
        if let folder {
            note.to = VMLocation(of: folder, vmID: config.id, network: config.network)
            guard note.to != nil else { throw Failure.unrecognizable(path: folder.path) }
            note.to!.path += (note.to!.path.isEmpty ? "" : "/") + package
        }

        let id = UUID(), work = library.appendingPathComponent(prefix + id.uuidString, isDirectory: true)
        let new = library.appendingPathComponent(newPrefix + id.uuidString, isDirectory: true)
        guard mkdir(new.path, 0o700) == 0 else { throw Failure.system(.create, new.path) }
        guard let lock = lock(new) else {
            let failure = Failure.system(.lock, new.path)
            rmdir(new.path)
            throw failure
        }
        defer { close(lock) }
        var copyLock: Int32 = -1
        defer { if copyLock >= 0 { ftruncate(copyLock, 0); close(copyLock) } }

        var trashed: URL?
        func settleNow() throws -> Leftover? {
            try settle(work, id: id, note: note, library: library, held: bundle, hooks: hooks, trashed: &trashed)
        }
        do {
            try DurableFile.write(JSONEncoder().encode(note), to: new.appendingPathComponent(noteName))
            guard rename(new.path, work.path) == 0 else { throw Failure.system(.create, work.path) }
            try DurableFile.sync(library)
        } catch {
            removeWork(new)
            removeWork(work)
            throw error
        }
        do {
            try hooks.after(.noted)

            // The copy, hidden and marked, at its destination.
            let staging = folder.map { $0.appendingPathComponent(prefix + id.uuidString, isDirectory: true) } ?? work
            if folder != nil {
                guard mkdir(staging.path, 0o700) == 0 else { throw Failure.system(.create, staging.path) }
            }
            let copy = staging.appendingPathComponent(package, isDirectory: true)
            copyLock = try self.copy(bundle.url, to: copy, id: id, cancellation: cancellation, hooks: hooks, progress: progress)
            try hooks.after(.checked)

            // Its name. RENAME_EXCL: nothing that is there is replaced.
            if let folder {
                let target = folder.appendingPathComponent(package, isDirectory: true)
                guard renamex_np(copy.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw Failure.system(.create, target.path)
                }
                try DurableFile.sync(staging)
                try DurableFile.sync(folder)
            }
            try hooks.after(.named)

            // What the library is to say, ready beside it.
            let replacement = work.appendingPathComponent(package, isDirectory: true)
            if let to = note.to {
                guard mkdir(replacement.path, 0o700) == 0 else { throw Failure.system(.create, replacement.path) }
                try to.write(to: replacement)
            }
            try DurableFile.sync(work)
            try hooks.after(.ready)
            try cancellation.check()
            // The settings can be changed without the VM's lock, but not without this one.
            try bundle.withConfigLock {
                let copied = (folder == nil ? work : folder!).appendingPathComponent(package).appendingPathComponent("config.json")
                guard try Data(contentsOf: bundle.configURL) == settings, try Data(contentsOf: copied) == settings else {
                    throw Failure.settingsChanged(name: bundle.name)
                }
                // It may have become another VM meanwhile, or the pointer to one. What was copied is what has the lock.
                guard bundle.isStillLocked, isEntry(entry, of: bundle) else { throw Failure.entryChanged(name: bundle.name, path: entry.path) }
                guard renamex_np(replacement.path, entry.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw Failure.system(.change, entry.path)
                }
            }
            // From here on the copy is the VM; nothing below fails the move.
        } catch {
            if error is Hooks.Crash { throw error }
            let left: Leftover?
            do { left = try settleNow() } catch let failure where !(failure is Hooks.Crash) { left = .failed(name: bundle.name, reason: .init(failure)) }
            if case VitrineError.cancelled = error { throw error }
            guard let left else { throw error }
            throw Unfinished(reason: .init(error), left: left)
        }
        try hooks.after(.switched)
        let problem: Leftover?
        do { problem = try settleNow() } catch where !(error is Hooks.Crash) {
            problem = error as? Leftover ?? .failed(name: bundle.name, reason: .init(error))
        }
        let moved = folder.map { $0.appendingPathComponent(package, isDirectory: true) } ?? entry
        return Outcome(bundle: VMBundle(url: moved), trashed: trashed, problem: problem)
    }

    /// The move's own lock; nil when it is held, or the folder is gone.
    private static func lock(_ work: URL) -> Int32? {
        let fd = open(work.appendingPathComponent(lockName).path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }

    // MARK: After

    /// Finishes or undoes the moves that were cut short, here or in another process. Returns what can't be settled yet.
    @discardableResult
    public static func finishInterrupted(in library: URL = VMLibrary.root) -> [Leftover] {
        finishInterrupted(in: library, hooks: .standard)
    }

    static func finishInterrupted(in library: URL, hooks: Hooks) -> [Leftover] {
        var problems: [Leftover] = []
        let names = (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []
        for name in names where name.hasPrefix(newPrefix) {
            // Cut short before anything was done. Not one that is just being made.
            let folder = library.appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(folder.path, &info) == 0, time(nil) - info.st_mtimespec.tv_sec > 3600, let fd = lock(folder) else { continue }
            removeWork(folder)
            close(fd)
        }
        for name in names where name.hasPrefix(prefix) {
            guard let id = UUID(uuidString: String(name.dropFirst(prefix.count))) else { continue }
            let work = library.appendingPathComponent(name, isDirectory: true)
            guard let fd = lock(work) else { continue }
            defer { close(fd) }
            guard let note = readNote(work) else {
                // Its removal was cut short, when it is empty.
                if removeWork(work) { continue }
                problems.append(.unreadable(path: work.path))
                continue
            }
            var trashed: URL?
            do {
                if let problem = try settle(work, id: id, note: note, library: library, held: nil, hooks: hooks, trashed: &trashed) { problems.append(problem) }
            } catch { problems.append(error as? Leftover ?? .failed(name: note.name, reason: .init(error))) }
        }
        return problems
    }

    private static func readNote(_ work: URL) -> Note? {
        guard let data = try? Data(contentsOf: work.appendingPathComponent(noteName)),
              let note = try? JSONDecoder().decode(Note.self, from: data), note.version == 1 else { return nil }
        return note
    }

    private static func notes(in library: URL) -> [Note] {
        ((try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? []).filter { $0.hasPrefix(prefix) }
            .compactMap { readNote(library.appendingPathComponent($0, isDirectory: true)) }
    }

    /// Brings a move to its end, from wherever it stopped: finished when the library says the copy is the VM, else undone. Removes only
    /// what the note names, and only while the VM itself is there. The move's lock is held. `held`: the original, when its lock is held too.
    private static func settle(_ work: URL, id: UUID, note: Note, library: URL, held: VMBundle?, hooks: Hooks, trashed: inout URL?) throws -> Leftover? {
        let fm = FileManager.default
        let package = "\(note.name).\(VMBundle.pathExtension)"
        let entry = library.appendingPathComponent(package, isDirectory: true), aside = work.appendingPathComponent(package, isDirectory: true)
        let volumes = VMLocation.Volume.connected()
        func isVM(_ url: URL) -> Bool { !VMLocation.isPointer(url) && VMBundle(url: url).storedID == note.vmID }
        func marker(_ url: URL) -> String? { try? String(contentsOf: url.appendingPathComponent(markerName), encoding: .utf8) }
        func place(_ location: VMLocation) -> URL? {
            let places = location.candidates(among: volumes)
            return places.count == 1 ? places[0] : nil
        }
        func isTwice(_ location: VMLocation) -> Bool { !location.candidates(among: volumes).isEmpty }

        // The removal of an old pointer that was cut short leaves its folder. Goes only when it is empty.
        rmdir(aside.path)
        let says = VMLocation.isPointer(entry) ? VMLocation.read(from: entry) : nil
        let isDone: Bool
        if let to = note.to {
            isDone = says.map { $0.volumeUUID == to.volumeUUID && $0.path == to.path } ?? false
        } else {
            // Back in the library. By the id alone it could be a restored backup: the switch leaves the old pointer in the copy's place.
            isDone = isVM(entry) && (marker(entry) == id.uuidString || VMLocation.isPointer(aside))
            var info = stat()
            if !isDone, isVM(entry), let from = note.from, place(from).map({ !isVM($0) }) ?? false, lstat(aside.path, &info) != 0 {
                // All was done but for the note.
                return removeWork(work) ? nil : .left(name: note.name, path: work.path)
            }
        }
        var original = note.from == nil && isVM(aside) && marker(aside) == nil ? aside.path : nil
        var info = stat()
        let isForgotten = lstat(entry.path, &info) != 0 && errno == ENOENT
        // What the library had before the switch: the original, or the pointer to it.
        let hadBefore = original != nil || note.from.map { from in
            VMLocation.isPointer(aside) && VMLocation.read(from: aside).map { $0.volumeUUID == from.volumeUUID && $0.path == from.path } == true
        } ?? false
        if isForgotten, hadBefore, let to = note.to, to.candidates(among: volumes).isEmpty {
            // The VM was taken out of the library as its disk is gone: it is again what it was before the move. RENAME_EXCL: nothing is replaced.
            guard renamex_np(aside.path, entry.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.system(.create, entry.path) }
            try DurableFile.sync(library)
            try DurableFile.sync(work)
            original = nil
        }

        // The VM itself: nothing goes unless it is there.
        let current = isDone ? note.to : note.from
        if let current {
            if case .failure(let error) = current.resolve(name: note.name, strict: true, among: volumes) {
                var known = original
                if isDone, known == nil, let from = note.from.flatMap(place), isVM(from) { known = from.path }
                var ifGone: Leftover.IfGone?
                if case .notConnected = error.problem {
                    ifGone = isDone && hadBefore ? .forget : .delete(note: work.path, hasCopy: isVM(aside))
                }
                return .waiting(name: note.name, reason: error, original: known, ifGone: ifGone)
            }
        } else if !isVM(entry) {
            if isForgotten {
                if let original { return .onlyOriginal(name: note.name, original: original) }
                // A copy may be the last there is of the VM, so it is the user's to delete. Without one, only the note is left to go.
                let target = note.to.flatMap(place), hidden = target?.deletingLastPathComponent().appendingPathComponent(prefix + id.uuidString).appendingPathComponent(package)
                var copies: [String] = []
                if let target, marker(target) == id.uuidString { copies.append(target.path) }
                if let hidden, fm.fileExists(atPath: hidden.path) { copies.append(hidden.path) }
                if !copies.isEmpty { return .left(name: note.name, path: copies.joined(separator: ", ")) }
            } else if let original {
                return .putAside(name: note.name, original: original)
            } else {
                return .replaced(name: note.name, by: entry.path, left: ([work.path] + [note.to.flatMap(place)?.path].compactMap { $0 }).joined(separator: ", "))
            }
        }

        // The original, put aside, with something else in its place by now: neither may go.
        if !isDone, let original { return .putAside(name: note.name, original: original) }

        if isDone {
            // On the disk itself before anything goes that a power cut could make the VM again, or leave alone.
            try DurableFile.sync(library)
            try DurableFile.sync(work)
            // The copy is a VM as any other now.
            let copy = note.to.flatMap(place) ?? entry
            if marker(copy) == id.uuidString {
                try fm.removeItem(at: copy.appendingPathComponent(markerName))
                try DurableFile.sync(copy)
            }
            try hooks.after(.unmarked)
            // The original.
            if let from = note.from {
                guard let original = place(from) else {
                    return .original(name: note.name, volume: from.volumeName, twice: isTwice(from), note: work.path)
                }
                if isVM(original), marker(original) == nil {
                    let old = VMBundle(url: original)
                    trashed = try held != nil ? discard(original, hooks) : old.withExclusiveLock { try discard(original, hooks) }
                }
            } else if isVM(aside) {
                trashed = try discard(aside, hooks)
            }
            try hooks.after(.trashed)
        }
        // The copy, whole or not, of a move that didn't happen; and the hidden folder it was made in.
        if let to = note.to {
            guard let target = place(to) else {
                return .remains(name: note.name, volume: to.volumeName, twice: isTwice(to), note: work.path)
            }
            let staging = target.deletingLastPathComponent().appendingPathComponent(prefix + id.uuidString, isDirectory: true)
            if isForgotten, note.from == nil {
                // Nothing with anything in it goes: even if no copy was seen above, the disk may only have failed to say so.
                guard rmdir(staging.path) == 0 || errno == ENOENT else { return .left(name: note.name, path: staging.path) }
            } else {
                if !isDone, marker(target) == id.uuidString {
                    // Out of the way first: half a VM must not have its name. The hidden folder is there, as it had it before.
                    _ = mkdir(staging.path, 0o700)
                    guard rename(target.path, staging.appendingPathComponent(package).path) == 0 else {
                        throw Failure.system(.remove, target.path)
                    }
                }
                if !isDone { try hooks.after(.undoing) }
                try fm.removeItemForcibly(at: staging)
            }
        }
        // Beside the library's entry: a pointer, or the copy of a move back that didn't happen. Never the original.
        if VMLocation.isPointer(aside) || (note.to == nil && !isDone) {
            try fm.removeItemForcibly(at: aside)
        }
        guard removeWork(work) else { return .left(name: note.name, path: work.path) }
        return nil
    }

    private static func discard(_ original: URL, _ hooks: Hooks) throws -> URL? {
        do { return try hooks.trash(original) } catch {
            throw Leftover.notTrashed(path: original.path, reason: .init(error))
        }
    }

    /// Only what a move itself puts there. Whatever else is in the folder keeps it.
    @discardableResult
    private static func removeWork(_ work: URL) -> Bool {
        // The note last but for the lock: until it is gone, the rest is known.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: work.path)) ?? []
        guard names.allSatisfy({ $0 == noteName || $0 == lockName || $0.hasPrefix(".\(noteName).") }) else { return false }
        for name in names where name != lockName { unlink(work.appendingPathComponent(name).path) }
        unlink(work.appendingPathComponent(lockName).path)
        return rmdir(work.path) == 0 || errno == ENOENT
    }

    /// For whoever is about to use a VM: throws when it is a copy that a move hasn't finished.
    static func checkIsSettled(_ bundle: VMBundle) throws {
        let marker = bundle.url.appendingPathComponent(markerName)
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        finishInterrupted()
        guard FileManager.default.fileExists(atPath: bundle.url.path) else {
            throw Failure.wasCopy(name: bundle.name, path: bundle.url.path)
        }
        guard FileManager.default.fileExists(atPath: marker.path) else { return }
        if bundle.lockOwner() != nil { throw Failure.isBeingMoved(name: bundle.name, path: bundle.url.path) }
        throw Failure.strayCopy(name: bundle.name, path: bundle.url.path)
    }

    // MARK: Copying

    struct Item {
        enum Kind { case folder, file, link }
        var path: String
        var kind: Kind
        var size: UInt64
        var allocated: UInt64
        /// Where a link leads.
        var link: String?
    }

    /// Everything in the package but its lock, folders before what is in them.
    static func items(of package: URL) throws -> [Item] {
        var failure: Error?
        guard let walker = FileManager.default.enumerator(at: package, includingPropertiesForKeys: nil, options: [.producesRelativePathURLs],
                                                          errorHandler: { failure = $1; return false }) else {
            throw Failure.system(.read, package.path)
        }
        var items: [Item] = []
        for case let url as URL in walker {
            let path = url.relativePath
            guard path != "run.lock" else { continue }
            var info = stat()
            guard lstat(package.appendingPathComponent(path).path, &info) == 0 else {
                throw Failure.system(.read, path)
            }
            let kind: Item.Kind
            switch info.st_mode & S_IFMT {
            case S_IFDIR: kind = .folder
            case S_IFREG: kind = .file
            case S_IFLNK: kind = .link
            default: continue // a socket or pipe of a process that is gone
            }
            items.append(Item(path: path, kind: kind, size: UInt64(info.st_size), allocated: UInt64(info.st_blocks) * 512,
                              link: kind == .link ? try FileManager.default.destinationOfSymbolicLink(atPath: package.appendingPathComponent(path).path) : nil))
        }
        if let failure { throw failure }
        return items
    }

    static func isSameVolume(_ a: URL, _ b: URL) -> Bool {
        var first = stat(), second = stat()
        return stat(a.path, &first) == 0 && stat(b.path, &second) == 0 && first.st_dev == second.st_dev
    }

    /// Copies the package to `copy`, gets it onto the disk and reads it back. Returns the copy's run lock, held.
    private static func copy(_ package: URL, to copy: URL, id: UUID, cancellation: BackupCancellation, hooks: Hooks,
                             progress: (Progress) -> Void) throws -> Int32 {
        guard mkdir(copy.path, 0o700) == 0 else { throw Failure.system(.create, copy.path) }
        // First the lock and the marker: nobody uses the copy before it is the VM.
        let lock = open(copy.appendingPathComponent("run.lock").path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard lock >= 0 else { throw Failure.system(.lock, copy.path) }
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.system(.lock, copy.path) }
            let owner = "\(getpid()) \(VMBundle.LockRole.operation.rawValue)\n"
            _ = owner.withCString { pwrite(lock, $0, strlen($0), 0) }
            try DurableFile.write(Data(id.uuidString.utf8), to: copy.appendingPathComponent(markerName))

            let items = try self.items(of: package).filter { $0.path != markerName }
            let isClone = isSameVolume(package, copy)
            let total = max(items.reduce(UInt64(0)) { $0 + $1.allocated }, 1)
            var done: UInt64 = 0
            func report(_ stage: Progress.Stage, _ more: UInt64) {
                done += more
                progress(.init(stage: stage, fraction: min(1, Double(done) / Double(total))))
            }
            progress(.init(stage: .copying, fraction: 0))
            var hashes: [String: SHA256.Digest] = [:]
            for item in items {
                try cancellation.check()
                if !hashes.isEmpty || isClone { try hooks.after(.copying) }
                let from = package.appendingPathComponent(item.path), to = copy.appendingPathComponent(item.path)
                switch item.kind {
                case .folder:
                    guard mkdir(to.path, 0o700) == 0 else { throw Failure.system(.create, to.path) }
                case .link:
                    try FileManager.default.createSymbolicLink(atPath: to.path, withDestinationPath: item.link ?? "")
                case .file where isClone:
                    guard clonefile(from.path, to.path, UInt32(CLONE_NOFOLLOW)) == 0 else { throw Failure.system(.clone, from.path) }
                case .file:
                    hashes[item.path] = try copyFile(from, to: to, cancellation: cancellation) { report(.copying, $0) }
                    guard copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else { throw Failure.system(.copyAttributes, from.path) }
                }
            }
            for item in items where item.kind == .file { try DurableFile.sync(copy.appendingPathComponent(item.path)) }
            // Deepest first, as a folder may lose the permission to go into it.
            for item in items.reversed() + [nil] where item == nil || item!.kind == .folder {
                let from = item.map { package.appendingPathComponent($0.path) } ?? package, to = item.map { copy.appendingPathComponent($0.path) } ?? copy
                try DurableFile.sync(to)
                guard copyfile(from.path, to.path, nil, copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)) == 0 else { throw Failure.system(.copyAttributes, from.path) }
            }
            try DurableFile.sync(copy.deletingLastPathComponent())
            try hooks.after(.copied)

            done = 0
            progress(.init(stage: .checking, fraction: 0))
            for (path, hash) in hashes.sorted(by: { $0.key < $1.key }) {
                let read = try readFile(copy.appendingPathComponent(path), cancellation: cancellation, done: { report(.checking, $0) })
                guard read == hash else {
                    throw Failure.faultyDisk(path: path)
                }
            }
            func list(_ items: [Item]) -> [String] {
                items.filter { $0.path != markerName }.map { "\($0.path) \($0.kind) \($0.kind == .file ? $0.size : 0) \($0.link ?? "")" }.sorted()
            }
            guard try list(self.items(of: copy)) == list(items) else {
                throw Failure.incomplete
            }
            progress(.init(stage: .checking, fraction: 1))
            return lock
        } catch {
            close(lock)
            throw error
        }
    }

    private static let chunk = 1 << 20

    /// Copies what is in the file, not its empty parts, and returns the hash of that.
    private static func copyFile(_ from: URL, to: URL, cancellation: BackupCancellation, done: (UInt64) -> Void) throws -> SHA256.Digest {
        let output = open(to.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.system(.create, to.path) }
        defer { close(output) }
        // Past the cache, so that what is read back comes from the disk.
        _ = fcntl(output, F_NOCACHE, 1)
        // APFS fills the short gaps between writes, so they are given back once what follows is written.
        var end: off_t = 0
        func punchGap(upTo next: off_t) {
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: end, fp_length: (next - end) & ~4095)
            if hole.fp_length > 0 { _ = fcntl(output, F_PUNCHHOLE, &hole) }
        }
        var size: off_t = 0
        let hash = try readFile(from, cancellation: cancellation, size: &size, done: done) { bytes, offset in
            // Zeros within: a part of the file that nothing is written to stays empty.
            let step = 1 << 16
            for start in stride(from: 0, to: bytes.count, by: step) {
                let part = UnsafeRawBufferPointer(rebasing: bytes[start..<min(start + step, bytes.count)])
                if isZero(part) { continue }
                var written = 0
                while written < part.count {
                    let n = pwrite(output, part.baseAddress! + written, part.count - written, offset + off_t(start + written))
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else {
                        throw Failure.system(.write, to.path)
                    }
                    written += n
                }
                punchGap(upTo: offset + off_t(start))
                end = offset + off_t(start + part.count)
            }
        }
        guard ftruncate(output, size) == 0 else { throw Failure.system(.write, to.path) }
        punchGap(upTo: size)
        return hash
    }

    private static func readFile(_ url: URL, cancellation: BackupCancellation, done: (UInt64) -> Void) throws -> SHA256.Digest {
        var size: off_t = 0
        return try readFile(url, cancellation: cancellation, size: &size, done: done) { _, _ in }
    }

    /// Reads a file past the cache in pieces of 1 MB. The hash is over the size and the pieces that aren't all
    /// zeros, so it doesn't depend on which parts are holes.
    private static func readFile(_ url: URL, cancellation: BackupCancellation, size: inout off_t, done: (UInt64) -> Void,
                                 piece: (UnsafeRawBufferPointer, off_t) throws -> Void) throws -> SHA256.Digest {
        func failed() -> Failure { .system(.read, url.path) }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw failed() }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw failed() }
        size = info.st_size
        var hash = SHA256()
        func add(_ number: Int64) { withUnsafeBytes(of: number.littleEndian) { hash.update(bufferPointer: $0) } }
        add(size)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunk, alignment: 1 << 14)
        defer { buffer.deallocate() }
        var offset: off_t = 0
        while offset < size {
            try cancellation.check()
            let data = lseek(fd, offset, SEEK_DATA)
            if data < 0 {
                guard errno == ENXIO else { throw failed() }
                break // a hole to the end
            }
            offset = max(offset, data / off_t(chunk) * off_t(chunk))
            let wanted = Int(min(off_t(chunk), size - offset))
            var count = 0
            while count < wanted {
                let n = pread(fd, buffer.baseAddress! + count, wanted - count, offset + off_t(count))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else {
                    if n == 0 { throw Failure.fileChanged(path: url.path) }
                    throw failed()
                }
                count += n
            }
            let bytes = UnsafeRawBufferPointer(rebasing: buffer[0..<wanted])
            if !isZero(bytes) {
                add(offset)
                hash.update(bufferPointer: bytes)
                try piece(bytes, offset)
            }
            done(UInt64(wanted))
            offset += off_t(wanted)
        }
        return hash.finalize()
    }

    private static func isZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress, bytes[0] == 0 else { return bytes.isEmpty }
        return memcmp(base, base + 1, bytes.count - 1) == 0
    }
}
