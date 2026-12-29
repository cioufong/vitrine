import Foundation

/// Exports a VM to one checked file, and restores it (`VMBackup+Restore.swift`). See docs/superpowers/specs/2026-12-23-vm-backup-export-design.md.
public enum VMBackup {
    public static let pathExtension = "vitrinebackup"

    public struct Progress: Equatable, Sendable {
        public enum Stage: Sendable { case preparing, writing, checking }
        public var stage: Stage
        /// Of this stage, 0 to 1.
        public var fraction: Double
    }

    /// What tests replace.
    struct Hooks {
        /// Free bytes on the disk that holds a folder; nil when the disk doesn't say.
        var freeSpace: (URL) -> UInt64? = DiskImage.freeSpace
        /// Runs when the settings were read, before the files are cloned.
        var beforeClones: () throws -> Void = {}
        /// Runs when the file is complete but not yet checked.
        var beforeCheck: (URL) throws -> Void = { _ in }
        /// `flock`, without waiting.
        var lock: (Int32) -> Int32 = { flock($0, LOCK_EX | LOCK_NB) }
        /// Runs when a restored VM is complete but not on the disk yet, and still hidden.
        var beforeFinish: (VMBundle) throws -> Void = { _ in }
        var hostCPUs = ProcessInfo.processInfo.processorCount
        var hostMemoryMiB = ProcessInfo.processInfo.physicalMemory / (1 << 20)
        var supportsASIF = ProcessInfo.processInfo.isOperatingSystemAtLeast(.init(majorVersion: 26, minorVersion: 0, patchVersion: 0))
        /// Gets a file or folder onto the disk; `true` also empties the disk's own cache.
        var sync: (URL, Bool) throws -> Void = VMBackup.sync
        /// Seconds to wait for other restores that decide about their identity.
        var identityWait: TimeInterval = 30
        /// Waits before looking again for settings that couldn't be read.
        var beforeLookingAgain: () -> Void = { usleep(50_000) }
        /// The size of the disk in an ASIF image; nil when macOS can't tell.
        var virtualSize: (URL) -> UInt64? = DiskImage.virtualSize
    }

    /// Writes a backup of a VM that is shut down to `url`, which must not exist. Takes as long as reading
    /// the disks: not for the main thread. The VM can start again as soon as `writing` begins, except where
    /// there can be no clones of its files (see `Staging`); then it stays locked until they are written.
    /// The file gets its name only after it was read back and checked; until then, and after an error,
    /// there is nothing at `url`.
    public static func export(_ bundle: VMBundle, to url: URL, password: String?, vitrineVersion: String,
                              library: URL = VMLibrary.root, cancellation: BackupCancellation = .init(),
                              progress: (Progress) -> Void = { _ in }) throws {
        try export(bundle, to: url, password: password, vitrineVersion: vitrineVersion, library: library,
                   cancellation: cancellation, hooks: Hooks(), progress: progress)
    }

    static func export(_ bundle: VMBundle, to url: URL, password: String?, vitrineVersion: String, library: URL,
                       cancellation: BackupCancellation, hooks: Hooks, progress: (Progress) -> Void) throws {
        try cancellation.check()
        try BackupArchive.checkPassword(password)
        progress(.init(stage: .preparing, fraction: 0))
        guard !MCPPathPolicy.isInside(MCPPathPolicy.resolve(url.path), MCPPathPolicy.resolve(bundle.url.path)) else {
            throw VitrineError.invalidConfig("a backup can't be saved inside the VM it is made of; choose another folder")
        }
        let destination = try Destination(url, lock: hooks.lock)
        defer { destination.discard() }
        // Files can only be cloned on the disk they are on: for a VM that was moved to another, next to it.
        let workplace = isSameVolume(bundle.url, library) ? library : bundle.url.deletingLastPathComponent()
        removeLeftovers(in: workplace)

        do { try bundle.acquireRunLock(role: .operation) } catch {
            throw bundle.isLocked ? BackupError.inUse(error.localizedDescription) : error
        }
        // Once released, the lock may be a VM's that this process has started: never release it twice.
        var isLocked = true
        func unlock() {
            if isLocked { bundle.releaseRunLock() }
            isLocked = false
        }
        defer { unlock() }
        try checkCanExport(bundle)
        let settings = try Data(contentsOf: bundle.configURL)
        let config = try bundle.config(from: settings)
        let paths = try files(of: bundle, config: config)
        let givesInternet = config.network.mode == .network
            ? config.network.networkName.flatMap { VirtualNetworks.givesInternet($0, in: library) } : nil
        // A backup that can't be restored is worth nothing.
        let virtualSizes = try review(config, files: paths, in: bundle.url, networkGivesInternet: givesInternet, hooks: hooks).virtualSizes
        // Another Mac may be able to read the size, and wouldn't take a backup that doesn't name it.
        if let path = paths.first(where: { virtualSizes[$0] == .some(nil) }) { throw BackupError.diskSizeUnknown(path) }
        try hooks.beforeClones()

        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let cloneSpace = Space(workplace, library: library, hooks: hooks)
        // While the VM runs, the clones keep what it overwrites. A disk without room for that gets none.
        let staging = cloneSpace.isLow() ? nil : try Staging(cloning: paths, of: bundle, in: workplace, cancellation: cancellation, lock: hooks.lock)
        defer { staging?.remove() }
        /// The settings can be changed without the VM's lock.
        func checkSettings(in root: URL) throws {
            guard try Data(contentsOf: VMBundle(url: root).configURL) == settings else {
                throw VitrineError.io("the settings of \(bundle.name) changed while it was being exported; try again")
            }
        }
        if let staging {
            try checkSettings(in: staging.files)
            unlock()
        }

        let root = staging?.files ?? bundle.url
        var entries: [BackupManifest.File] = []
        for path in paths {
            try cancellation.check()
            var file = try BackupArchive.file(path, in: root)
            file.virtualSize = virtualSizes[path] ?? nil
            entries.append(file)
        }
        let manifest = BackupManifest(created: Date(), vitrineVersion: vitrineVersion, vmID: config.id, name: bundle.name,
                                      guestOS: config.guestOS.rawValue, architecture: config.effectiveArchitecture.rawValue,
                                      backend: config.effectiveBackend.rawValue, installedOS: config.installedOS,
                                      networkGivesInternet: givesInternet, files: entries)
        let total = entries.reduce(0) { $0 + $1.dataBytes }
        let space = Space(destination.folder, library: library, hooks: hooks)
        // Compression can't be foretold: so much is enough for sure, less may be.
        let noSpace = BackupError.noSpace(needed: space.reserve + total)
        func checkSpace() throws {
            if space.isLow(before: UInt64(BackupArchive.maximumPiece)) { throw noSpace }
            if staging != nil, cloneSpace.isLow() {
                throw VitrineError.io("the disk with the VM has less than \(formatBytes(cloneSpace.reserve)) left, so the export was stopped")
            }
        }
        try checkSpace()
        progress(.init(stage: .preparing, fraction: 1))

        /// Checking ends at 1 although blocks of zeros, which `total` counts, aren't in the backup.
        func report(_ stage: Progress.Stage, done: UInt64) {
            if done < total { progress(.init(stage: stage, fraction: Double(done) / Double(total))) }
        }
        progress(.init(stage: .writing, fraction: 0))
        do {
            try destination.write {
                try BackupArchive.write(manifest: manifest, root: root, to: $0, password: password, cancellation: cancellation,
                                        progress: { report(.writing, done: $0) }, beforePiece: checkSpace)
            }
        } catch { throw writeFailure(error, noSpace: noSpace, folder: destination.folder) }
        if staging == nil { try checkSettings(in: root) }
        staging?.remove()
        unlock()
        progress(.init(stage: .writing, fraction: 1))

        try hooks.beforeCheck(destination.partial)
        progress(.init(stage: .checking, fraction: 0))
        do {
            let written = try BackupArchive.read(destination.file, password: password, into: nil, cancellation: cancellation,
                                                 progress: { destination.keepYoung(); report(.checking, done: $0) })
            guard written == manifest else { throw BackupError.damaged("its description differs") }
        } catch is BackupError {
            throw VitrineError.io("the backup was not the same when it was read back, so it was deleted; the disk with \(destination.folder.path) may be faulty")
        }
        try cancellation.check()
        try destination.finish()
        progress(.init(stage: .checking, fraction: 1))
    }

    /// Deletes the clones of exports that were cut short (the process killed, power lost), but not those
    /// of an export that is running, here or in another process. For the start of the app.
    public static func removeLeftovers(in library: URL = VMLibrary.root) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: library.path)) ?? [] {
            let folder = library.appendingPathComponent(name, isDirectory: true)
            guard Staging.isLeftover(folder), case .held(let lock) = Staging.lock(folder) else { continue }
            defer { close(lock) }
            Staging.delete(folder)
        }
    }

    // MARK: What is exported

    /// Throws the reason why the VM can't be exported as it is now. The caller holds its lock.
    public static func checkCanExport(_ bundle: VMBundle) throws {
        if bundle.hasSavedState { throw bundle.oldMacSuspended ?? BackupError.suspended(bundle.name) }
        if bundle.isInstalling {
            throw VitrineError.invalidConfig("\(bundle.name) was never finished being created, so it can't be exported")
        }
        if let recovery = try SnapshotRecovery.workspaces(in: bundle).first {
            throw VitrineError.io("unfinished snapshot restore at \(recovery.path); recover its original files before exporting the VM")
        }
        // The backup would keep the changes that the next start is to discard.
        if DisposableSession(bundle: bundle).baselineSnapshotID != nil {
            throw VitrineError.invalidConfig("the last disposable run of \(bundle.name) was cut short and its changes aren't discarded yet; start the VM and shut it down once before exporting it")
        }
    }

    /// What a backup without a password shows to anyone who gets the file.
    public enum Readable: CaseIterable, Sendable {
        case disks, guestPassword
        /// Their names and locations.
        case sharedFolders, outsideFiles
    }

    public static func readable(in bundle: VMBundle, config: VMConfig) -> [Readable] {
        var out: [Readable] = [.disks]
        if GuestCredentialStore.password(in: bundle) != nil { out.append(.guestPassword) }
        if !config.shares.isEmpty { out.append(.sharedFolders) }
        let paths = config.disks.map(\.path) + (config.extraMedia ?? []) + [config.installMedia, config.driverMedia].compactMap { $0 }
        let package = MCPPathPolicy.resolve(bundle.url.path)
        if paths.contains(where: { !MCPPathPolicy.isInside(MCPPathPolicy.resolve(bundle.resolve($0).path), package) }) { out.append(.outsideFiles) }
        return out
    }

    /// Every file that belongs in the backup, relative to the package: what a clone gets, the machine
    /// identifier, the guest account's password, and whatever else in the package the settings refer to.
    static func files(of bundle: VMBundle, config: VMConfig) throws -> [String] {
        let referenced = try referencedFiles(of: bundle, config: config)
        let entries = try SnapshotStore(bundle: bundle).captureFiles(config: config, includeMemory: false)
        for path in referenced where !entries.contains(path) && !SnapshotStore.isDiskPath(path) {
            throw VitrineError.unsupported("a backup can't contain \(path), which the settings of \(bundle.name) refer to")
        }
        var files: [String] = []
        /// Folders (the TPM's) are listed file by file.
        func add(_ path: String) throws {
            let url = bundle.url.appendingPathComponent(path)
            switch try fileType(url) {
            case nil: return
            case S_IFREG: if !files.contains(path) { files.append(path) }
            case S_IFDIR: for child in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() { try add(path + "/" + child) }
            default: throw VitrineError.unsupported("\(path) in \(bundle.name) is a link or a special file, which a backup can't contain")
            }
        }
        for path in entries + [GuestCredentialStore.fileName] + referenced { try add(path) }
        return files
    }

    /// The files in the package that the settings refer to; each one is there. Shared folders aren't
    /// files of the VM. Files elsewhere stay out of the backup, and the settings keep their paths.
    private static func referencedFiles(of bundle: VMBundle, config: VMConfig) throws -> [String] {
        var paths = config.disks.map(\.path) + (config.extraMedia ?? []) + [config.installMedia, config.driverMedia].compactMap { $0 }
        if case .kernel(let kernel, let initrd, _)? = config.boot { paths += [kernel] + [initrd].compactMap { $0 } }
        let package = MCPPathPolicy.resolve(bundle.url.path)
        return try paths.filter { path in
            guard SnapshotStore.isRelativePath(path) else {
                // Restoring can only tell a file of the VM by its plain relative path.
                if MCPPathPolicy.isInside(MCPPathPolicy.resolve(bundle.resolve(path).path), package) {
                    throw VitrineError.unsupported("the settings of \(bundle.name) refer to \(path), a file inside its package, by another path than its name there; change that before exporting")
                }
                if config.disks.contains(where: { $0.path == path && !$0.readOnly }) {
                    throw VitrineError.unsupported("the disk \(path) is outside the package of \(bundle.name), so a backup can't contain it; move it into the package or make it read-only")
                }
                return false
            }
            var url = bundle.url
            var type: mode_t?
            for component in SnapshotStore.pathComponents(path) {
                url.appendPathComponent(component)
                type = try fileType(url)
                if type == S_IFLNK {
                    throw VitrineError.unsupported("\(path) in \(bundle.name) is a link, which a backup can't contain; replace it with the file itself")
                }
            }
            guard let type else { throw VitrineError.fileNotFound("\(path), which the settings of \(bundle.name) refer to") }
            guard type == S_IFREG else { throw VitrineError.unsupported("\(path) in \(bundle.name) is not a file") }
            return true
        }
    }

    /// Nil when there is nothing. Doesn't follow a link.
    private static func fileType(_ url: URL) throws -> mode_t? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info.st_mode & S_IFMT }
        guard errno == ENOENT || errno == ENOTDIR else { throw VitrineError.io("cannot read \(url.path): \(String(cString: strerror(errno)))") }
        return nil
    }

    /// Whether the open file is the one at `path` (relative to `directory`), which isn't followed when it is a link.
    private static func isSame(_ fd: Int32, _ directory: Int32, _ path: String) -> Bool {
        var opened = stat(), named = stat()
        return fstat(fd, &opened) == 0 && fstatat(directory, path, &named, AT_SYMLINK_NOFOLLOW) == 0
            && opened.st_dev == named.st_dev && opened.st_ino == named.st_ino
    }

    // MARK: Clones

    /// Clones of the VM's files in a hidden folder on the same disk, so that the VM can run while they are read.
    /// The folder's lock file is locked while an export uses it.
    private final class Staging {
        static let prefix = ".vitrine-export-"
        /// Until it is locked the folder has this name, which `removeLeftovers` passes over for an hour.
        static let unlockedPrefix = ".vitrine-new-export-"
        enum Lock { case held(Int32), inUse, unavailable }

        private let folder: URL
        private var lock: Int32?
        var files: URL { folder.appendingPathComponent("files", isDirectory: true) }

        /// Nil where files can't be cloned (only APFS can, and only within a volume), or the folder can't be
        /// locked; the files are never copied.
        init?(cloning paths: [String], of bundle: VMBundle, in workplace: URL, cancellation: BackupCancellation, lock flock: (Int32) -> Int32) throws {
            let id = UUID().uuidString
            let new = workplace.appendingPathComponent(Self.unlockedPrefix + id, isDirectory: true)
            folder = workplace.appendingPathComponent(Self.prefix + id, isDirectory: true)
            guard mkdir(new.path, 0o700) == 0 else { throw VitrineError.io("cannot create \(new.path): \(String(cString: strerror(errno)))") }
            guard case .held(let lock) = Self.lock(new, flock) else {
                Self.delete(new)
                return nil
            }
            guard rename(new.path, folder.path) == 0 else {
                let code = errno
                Self.delete(new)
                close(lock)
                throw VitrineError.io("cannot create \(folder.path): \(String(cString: strerror(code)))")
            }
            self.lock = lock
            do {
                guard try clone(paths, of: bundle, cancellation) else { remove(); return nil }
            } catch {
                remove()
                throw error
            }
        }

        private func clone(_ paths: [String], of bundle: VMBundle, _ cancellation: BackupCancellation) throws -> Bool {
            for path in paths {
                try cancellation.check()
                let target = files.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if clonefile(bundle.url.appendingPathComponent(path).path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 { continue }
                if errno == ENOTSUP || errno == EXDEV { return false }
                throw VitrineError.io("cannot clone \(path): \(String(cString: strerror(errno)))")
            }
            return true
        }

        func remove() {
            guard let lock else { return }
            self.lock = nil
            Self.delete(folder)
            close(lock)
        }

        /// Whether the name is one of an export's clones, in use or not. One that isn't locked yet only
        /// counts when it is an hour old: its process died before it could lock and rename it.
        static func isLeftover(_ folder: URL) -> Bool {
            let name = folder.lastPathComponent
            func has(_ prefix: String) -> Bool { name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil }
            if has(prefix) { return true }
            var info = stat()
            return has(unlockedPrefix) && lstat(folder.path, &info) == 0 && info.st_mtimespec.tv_sec < time(nil) - 3600
        }

        /// Locks the folder; `unavailable` when it isn't one, or its disk has no locks. Closing the
        /// descriptor unlocks it.
        static func lock(_ folder: URL, _ flock: (Int32) -> Int32 = Hooks().lock) -> Lock {
            let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { return .unavailable }
            defer { close(directory) }
            let fd = openat(directory, "lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return .unavailable }
            guard flock(fd) == 0 else {
                let isInUse = errno == EWOULDBLOCK
                close(fd)
                return isInUse ? .inUse : .unavailable
            }
            // Whoever had it before may have deleted the folder just now.
            guard VMBackup.isSame(fd, AT_FDCWD, folder.appendingPathComponent("lock").path) else {
                close(fd)
                return .inUse
            }
            return .held(fd)
        }

        /// The caller made the folder or holds its lock. Links in it are deleted, not followed.
        static func delete(_ folder: URL) {
            // The clone of a file that is locked in the Finder is locked too.
            for case let path as String in FileManager.default.enumerator(atPath: folder.path) ?? .init() {
                lchflags(folder.appendingPathComponent(path).path, 0)
            }
            try? FileManager.default.removeItemForcibly(at: folder)
        }
    }

    // MARK: The new file

    /// The backup under a hidden name beside its destination, until it is finished. Works on the opened
    /// folder, so that it also cleans up when the folder was renamed meanwhile. The file stays open and
    /// locked: another export to the folder deletes those that aren't.
    private final class Destination {
        let folder: URL
        private(set) var partial: URL
        /// The new file; -1 when there is none.
        private(set) var file: Int32 = -1
        /// When `keepYoung` last did something.
        private var dated = -TimeInterval.infinity
        private let url: URL
        private let directory: Int32
        private let lock: (Int32) -> Int32

        init(_ url: URL, lock: @escaping (Int32) -> Int32) throws {
            self.url = url
            self.lock = lock
            folder = url.deletingLastPathComponent()
            partial = folder
            directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directory >= 0 else { throw Self.failure(errno, folder) }
            try checkFree()
            removeLeftovers()
        }

        deinit {
            if file >= 0 { close(file) }
            if directory >= 0 { close(directory) }
        }

        private static let infix = ".partial-"

        private static func isPartialName(_ name: String) -> Bool {
            guard name.hasPrefix("."), let infix = name.range(of: infix, options: .backwards),
                  infix.lowerBound > name.index(after: name.startIndex) else { return false }
            let id = String(name[infix.upperBound...])
            return UUID(uuidString: id)?.uuidString == id
        }

        /// Deletes the files of exports to this folder that were cut short. Where files can't be locked they
        /// stay. On a shared folder the lock of another Mac may not be seen here: only those that nobody has
        /// written to for an hour.
        private func removeLeftovers() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where Self.isPartialName(name) {
                let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { continue }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                      info.st_mtimespec.tv_sec < time(nil) - 3600, lock(fd) == 0, isSame(fd, directory, name) else { continue }
                unlinkat(directory, name, 0)
            }
        }

        private func create() throws {
            // The hidden name must not be longer than a file's name may be.
            var name = url.lastPathComponent
            while name.utf8.count > 200 { name.removeLast() }
            for _ in 0..<10 {
                partial = folder.appendingPathComponent(".\(name)\(Self.infix)\(UUID().uuidString)")
                file = openat(directory, partial.lastPathComponent, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard file >= 0 else { throw Self.failure(errno, folder) }
                // Before it was locked, another export may have taken it for a leftover.
                if lock(file) == 0 || errno != EWOULDBLOCK, isSame(file, directory, partial.lastPathComponent) { return }
                discard()
            }
            throw VitrineError.io("cannot lock a new file in \(folder.path); try again")
        }

        private static func failure(_ code: Int32, _ folder: URL) -> Error {
            switch code {
            case ENOENT, ENOTDIR: return VitrineError.fileNotFound(folder.path)
            case EACCES, EPERM: return BackupError.noPermission(folder.path)
            case EROFS: return BackupError.readOnlyDisk(folder.path)
            case ENAMETOOLONG: return VitrineError.io("the name of the backup is too long")
            default: return VitrineError.io("cannot save files in \(folder.path): \(String(cString: strerror(code)))")
            }
        }

        private func checkFree() throws {
            var info = stat()
            if fstatat(directory, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0 { throw BackupError.exists(url.path) }
            guard errno == ENOENT else { throw Self.failure(errno, folder) }
        }

        /// Creates the file, lets `body` write it, and returns once it is on the disk itself.
        func write(_ body: (Int32) throws -> Void) throws {
            try create()
            let fd = file
            // What stays in memory would be checked instead of what the disk holds.
            _ = fcntl(fd, F_NOCACHE, 1)
            try body(fd)
            if fcntl(fd, F_FULLFSYNC) != 0 {
                let code = errno
                // Not every network share has it.
                guard [ENOTSUP, EOPNOTSUPP, EINVAL, ENOTTY].contains(code) else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
        }

        /// Called while the file is only read, which can take over an hour: another Mac that shares the folder may
        /// not see the lock, and then takes a file with an old date for a leftover.
        func keepYoung() {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - dated >= 60 else { return }
            dated = now
            _ = futimes(file, nil)
        }

        /// Gives the file its name, unless that is taken by now.
        func finish() throws {
            let from = partial.lastPathComponent, to = url.lastPathComponent
            var opened = stat(), named = stat()
            guard isSame(file, directory, from), fstat(directory, &opened) == 0, stat(folder.path, &named) == 0,
                  opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
                throw VitrineError.io("the unfinished backup in \(folder.path) was moved or replaced meanwhile; try again")
            }
            if renameatx_np(directory, from, directory, to, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST { throw BackupError.exists(url.path) }
                // ExFAT and FAT can't do both in one step.
                guard errno == ENOTSUP || errno == EINVAL else { throw Self.failure(errno, folder) }
                try checkFree()
                guard renameat(directory, from, directory, to) == 0 else { throw Self.failure(errno, folder) }
            }
            close(file)
            file = -1
            _ = fsync(directory)
        }

        func discard() {
            guard file >= 0 else { return }
            unlinkat(directory, partial.lastPathComponent, 0)
            close(file)
            file = -1
        }
    }

    /// The reason in words where the system's own says too little.
    static func writeFailure(_ error: Error, noSpace: BackupError, folder: URL) -> Error {
        switch (error as? POSIXError)?.code {
        case .ENOSPC: return noSpace
        case .EFBIG: return BackupError.tooBigForDisk(folder.path)
        default: return error
        }
    }

    // MARK: Free space

    /// How much stays free on a disk: 5 GB on the one with the VM library, 500 MB on any other.
    struct Space {
        let reserve: UInt64
        private let folder: URL
        private let hooks: Hooks

        init(_ folder: URL, library: URL, hooks: Hooks) {
            self.folder = folder
            self.hooks = hooks
            reserve = VMBackup.disk(of: folder) == VMBackup.disk(of: library) ? 5 << 30 : 500 << 20
        }

        /// Whether less than the reserve is left, or would be after writing `bytes`.
        func isLow(before bytes: UInt64 = 0) -> Bool {
            hooks.freeSpace(folder).map { $0 < reserve + bytes } ?? false
        }
    }

    private static func isSameVolume(_ a: URL, _ b: URL) -> Bool {
        var first = stat(), second = stat()
        return stat(a.path, &first) == 0 && stat(b.path, &second) == 0 && first.st_dev == second.st_dev
    }

    /// Equal for folders that share their free space, as APFS volumes in one container (disk3s1, disk3s5) do.
    static func disk(of folder: URL) -> String? {
        var info = statfs()
        guard statfs(folder.path, &info) == 0 else { return nil }
        func text<T>(_ field: T) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        let device = text(info.f_mntfromname)
        guard text(info.f_fstypename) == "apfs", let container = device.range(of: #"^/dev/disk\d+"#, options: .regularExpression) else { return device }
        return String(device[container])
    }
}
