import Foundation

/// A point-in-time copy of a VM's disks, NVRAM/aux storage and config — and, when the VM was
/// suspended, its memory state. Built from APFS clones, so taking one is instant and costs no space
/// until the VM writes new data.
public struct Snapshot: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    /// Includes a saved machine state (VM was suspended when the snapshot was taken).
    public var includesMemory: Bool
    /// Files captured, relative to the bundle.
    public var files: [String]
}

public struct SnapshotStore: Sendable {
    public let bundle: VMBundle
    private let makeFileManager: @Sendable () -> FileManager
    /// The caller already holds this bundle's run lock (disposable sessions, around a VM run).
    private let lockHeldByCaller: Bool

    public init(bundle: VMBundle, fileManagerFactory: @escaping @Sendable () -> FileManager = { .default }) {
        self.bundle = bundle
        self.makeFileManager = fileManagerFactory
        self.lockHeldByCaller = false
    }

    public init(bundle: VMBundle, lockHeldByCaller: Bool) {
        self.bundle = bundle
        self.makeFileManager = { .default }
        self.lockHeldByCaller = lockHeldByCaller
    }

    private func locked<T>(_ body: () throws -> T) throws -> T {
        if lockHeldByCaller {
            guard bundle.holdsRunLock else { throw VitrineError.backend("snapshot operation needs the VM lock") }
            return try body()
        }
        return try bundle.withExclusiveLock(body)
    }

    private func directory(for id: UUID) -> URL {
        bundle.snapshotsDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    /// Machine-state files that hold guest RAM. Exactly the ones captured in a snapshot may exist
    /// after restoring it: a newer save must never be loaded against reverted disks.
    /// The USB marker (was the state saved with an xHCI controller?) and the attachments to plug
    /// back in belong to the saved RAM and must live and die with it, as does the SPICE marker (was
    /// it saved with the SPICE clipboard port?) and what the VM's gateway had told the guest.
    static let memoryFiles = ["state.vzvmsave", "state.qemusave", "state.usb", "state.spice", "usb-attachments.json",
                              "state.gateway.json"]

    static let persistentFiles = ["config.json", "aux-storage.bin", "hardware-model.bin",
        "machine-identifier.bin", "nvram.bin", "efivars.fd", "efivars.secureboot", "tpm"]

    /// Snapshot entries are canonical bundle-relative names, never filesystem aliases. In
    /// particular, a symlink inside a TPM directory must not smuggle uncaptured state into RAM.
    static func isRelativePath(_ path: String) -> Bool {
        path.utf8.first != UInt8(ascii: "~") && !path.utf8.contains(0)
            && pathComponents(path).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// The components as the file system sees them. A "/" followed by a combining mark is a single
    /// Character, so splitting the String itself would miss that separator.
    static func pathComponents(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Whether a disk's path names a file in the VM's bundle.
    public static func isInBundle(_ path: String, _ bundle: VMBundle) -> Bool {
        isDiskPath(path) && (try? validatePath(path, in: bundle.url)) != nil
    }

    static func isDiskPath(_ path: String) -> Bool {
        guard isRelativePath(path), let first = pathComponents(path).first else { return false }
        let name = first.lowercased() // APFS commonly compares these names without case.
        return !Set(persistentFiles + memoryFiles + ["snapshots", "snapshot.json", "run.lock", "guest-account.secret"])
            .contains(name) && !name.hasPrefix(SnapshotRecovery.workPrefix) && !name.hasPrefix(SnapshotRecovery.discardedPrefix)
    }

    /// Whether a restore moves files of this name (config, disks, firmware and saved state).
    static func isRestorable(_ path: String) -> Bool {
        persistentFiles.contains(path) || memoryFiles.contains(path) || isDiskPath(path)
    }

    /// Checks every existing ancestor, even for a missing destination. Do not follow symlinks:
    /// replacing one would otherwise write through an alias or change its meaning on restore.
    static func validatePath(_ path: String, in root: URL, recursive: Bool = false) throws {
        guard isRelativePath(path) else { throw VitrineError.invalidConfig("unsafe snapshot path: \(path)") }
        let fm = FileManager.default
        var url = root
        for component in pathComponents(path) {
            url.appendPathComponent(component)
            do {
                let type = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
                guard type == .typeRegular || type == .typeDirectory else {
                    throw VitrineError.invalidConfig("snapshot state must not contain symlinks or special files: \(url.path)")
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                // Missing files may be valid restore destinations. Required sources are checked separately.
                break
            }
        }
        if recursive, fm.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey])
            if values.isDirectory == true {
                for child in try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    try validatePath(path + "/" + child.lastPathComponent, in: root, recursive: true)
                }
            }
        }
    }

    /// Read-only external media remain references. Every writable configured disk must instead
    /// be a real file in this bundle and appear in the manifest, including old snapshots.
    private static func diskFiles(config: VMConfig) throws -> [String] {
        for disk in config.disks where !disk.readOnly && !isDiskPath(disk.path) {
            throw VitrineError.unsupported("\(disk.path) is not a safe bundle-relative writable disk; use a bundle-relative path to a disk inside the VM bundle or make it read-only before taking snapshots or cloning")
        }
        return (config.disks.map(\.path) + (config.extraMedia ?? []) + [config.installMedia, config.driverMedia].compactMap { $0 })
            .filter { isDiskPath($0) }
    }

    private static func validateMemory(files: Set<String>, includesMemory: Bool, in root: URL) throws {
        let ram = files.intersection(["state.vzvmsave", "state.qemusave"])
        guard ram.count <= 1, includesMemory == !ram.isEmpty,
              includesMemory || files.isDisjoint(with: memoryFiles) else {
            throw VitrineError.invalidConfig("snapshot memory metadata does not match its saved state")
        }
        // A manifest must not silently omit saved RAM or its USB metadata present in the snapshot.
        for file in memoryFiles {
            let exists = FileManager.default.fileExists(atPath: root.appendingPathComponent(file).path)
            guard exists == files.contains(file) else {
                throw VitrineError.invalidConfig("snapshot manifest omits or is missing \(file)")
            }
            if exists {
                let type = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(file).path)[.type] as? FileAttributeType
                guard type == .typeRegular else {
                    throw VitrineError.invalidConfig("snapshot memory state must be a regular file: \(file)")
                }
            }
        }
        if files.contains("usb-attachments.json") {
            let attachments = try JSONDecoder().decode([USBAttachment].self,
                from: Data(contentsOf: root.appendingPathComponent("usb-attachments.json")))
            for attachment in attachments {
                switch attachment {
                case .image(_, readOnly: true): break
                default:
                    // Hot-plug attachments use host paths/device identities, not bundle-relative
                    // disk configuration. Their mutable state cannot be rolled back safely.
                    throw VitrineError.unsupported("saved USB writable images and host devices cannot be snapshotted; shut down the VM or detach them before suspending")
                }
            }
        }
    }

    func captureFiles(config: VMConfig, includeMemory: Bool = true) throws -> [String] {
        let fm = FileManager.default
        let disks = try Self.diskFiles(config: config)
        for disk in config.disks where !disk.readOnly {
            try Self.validatePath(disk.path, in: bundle.url)
            let attrs = try fm.attributesOfItem(atPath: bundle.resolve(disk.path).path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else {
                throw VitrineError.invalidConfig("writable disk is not a regular file: \(disk.path)")
            }
        }
        var files: [String] = []
        for file in disks + Self.persistentFiles + (includeMemory ? Self.memoryFiles : []) {
            // External read-only symlinks are references, just like absolute read-only media.
            if disks.contains(file), !config.disks.contains(where: { $0.path == file && !$0.readOnly }),
               (try? Self.validatePath(file, in: bundle.url, recursive: true)) == nil { continue }
            try Self.validatePath(file, in: bundle.url, recursive: true)
            if fm.fileExists(atPath: bundle.resolve(file).path), !files.contains(file) { files.append(file) }
        }
        try Self.validateEntries(files)
        if includeMemory {
            try Self.validateMemory(files: Set(files), includesMemory: files.contains("state.vzvmsave") || files.contains("state.qemusave"), in: bundle.url)
            try Self.validatePath("snapshots", in: bundle.url)
        }
        return files
    }

    private static func validateEntries(_ files: [String]) throws {
        guard Set(files).count == files.count, files.contains("config.json") else {
            throw VitrineError.invalidConfig("snapshot manifest must contain config.json and unique file entries")
        }
        for file in files {
            guard isRelativePath(file), !files.contains(where: { file.hasPrefix($0 + "/") }) else {
                throw VitrineError.invalidConfig("unsafe or overlapping snapshot entry: \(file)")
            }
        }
    }

    private func validate(_ snapshot: Snapshot, in dir: URL) throws {
        try Self.validateEntries(snapshot.files)
        try Self.validatePath("config.json", in: dir)
        let config = try VMBundle(url: dir).loadConfig()
        let allowed = Set(try Self.diskFiles(config: config) + Self.persistentFiles + Self.memoryFiles)
        let files = Set(snapshot.files)
        guard files.isSubset(of: allowed), config.disks.filter({ !$0.readOnly }).allSatisfy({ files.contains($0.path) }) else {
            throw VitrineError.invalidConfig("snapshot manifest contains unexpected entries or omits a writable disk")
        }
        for file in snapshot.files {
            try Self.validatePath(file, in: dir, recursive: true)
            try Self.validatePath(file, in: bundle.url, recursive: true)
            guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(file).path) else {
                throw VitrineError.fileNotFound("snapshot file \(file)")
            }
        }
        for disk in config.disks where !disk.readOnly {
            let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(disk.path).path)
            guard attrs[.type] as? FileAttributeType == .typeRegular else {
                throw VitrineError.invalidConfig("snapshot writable disk is not a regular file: \(disk.path)")
            }
        }
        try Self.validateMemory(files: files, includesMemory: snapshot.includesMemory, in: dir)
    }

    public func list() -> [Snapshot] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: bundle.snapshotsDirectory, includingPropertiesForKeys: nil)
        else { return [] }
        return dirs.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("snapshot.json")) else { return nil }
            return try? Self.decoder.decode(Snapshot.self, from: data)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// Takes a snapshot. The VM must be stopped or suspended (state saved) so disks are consistent;
    /// the bundle lock is held throughout so it can't be started meanwhile. External read-only
    /// media and shared host directories remain references; their contents are not captured.
    @discardableResult
    public func create(name: String) throws -> Snapshot {
        try locked {
            let config = try bundle.loadConfig()
            let files = try captureFiles(config: config)
            let snap = Snapshot(id: UUID(), name: name, createdAt: Date(),
                                includesMemory: files.contains { $0 == "state.vzvmsave" || $0 == "state.qemusave" }, files: files)
            let dir = directory(for: snap.id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            do {
                for file in files {
                    let dst = dir.appendingPathComponent(file)
                    try FileManager.default.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try DiskImage.clone(bundle.resolve(file), to: dst)
                }
                try Self.encoder.encode(snap).write(to: dir.appendingPathComponent("snapshot.json"))
            } catch {
                try? FileManager.default.removeItem(at: dir)
                throw error
            }
            return snap
        }
    }

    /// What a restored VM reaches of the Mac and the network.
    public enum Access {
        /// As when the snapshot was taken, but a VM that is isolated now stays isolated.
        case asInSnapshot
        /// As now, for a restore that an AI agent makes. Refused if the snapshot can't do without more.
        case asNow
        /// As now, for a disposable run that ends. Never refused, or the VM couldn't start again: discs of the Mac
        /// that were removed since stay removed.
        case asNowAfterRun
    }

    /// Disk images of the Mac that a suspended VM gets back as USB drives.
    private func suspendedImages(_ root: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: VMBundle(url: root).suspendedUSBURL),
              let attachments = try? JSONDecoder().decode([USBAttachment].self, from: data) else { return [] }
        return Set(attachments.compactMap { if case .image(let path, _) = $0 { path } else { nil } })
    }

    /// The configuration to restore. Memory can't be changed to fit: it has what the guest was given.
    private func restored(_ old: VMConfig, _ access: Access, from staged: URL, memory: Bool) throws -> VMConfig {
        var new = old
        switch access {
        case .asInSnapshot:
            // A VM whose configuration is damaged can still be repaired with a snapshot.
            guard let now = try? bundle.loadConfig() else { return old }
            if now.features.isolated { new.features.isolated = true }
            if !now.features.sandbox { new.features.sandbox = false }
            if memory, new.features.isolated != old.features.isolated {
                throw VitrineError.invalidConfig("this snapshot has the memory of a run in which \(now.name) wasn't isolated; turn its isolation off to restore it")
            }
        case .asNow:
            let now = try bundle.loadConfig()
            new.takeAccess(from: now)
            if new.effectiveBackend != now.effectiveBackend { // moved to QEMU in between
                if new.effectiveBackend == .vz { new.features.gdbPort = nil } // it has none
                try new.validate() // shared folders that one backend takes may not work on the other
            }
            var given = new // The time zone is the agent's to set in the running guest.
            given.features.timeSync = old.features.timeSync
            given.features.timeZone = old.features.timeZone
            if memory, given != old {
                throw VitrineError.invalidConfig("this snapshot has the memory of a run with other network or sharing settings than \(now.name) has now; only the user can restore it")
            }
            let files = old.hostFiles.union(suspendedImages(staged)), present = now.hostFiles.union(suspendedImages(bundle.url))
            if let file = files.subtracting(present).sorted().first {
                throw VitrineError.invalidConfig("with this snapshot \(now.name) would read \(file) on the Mac, which it doesn't now; only the user can restore it")
            }
        case .asNowAfterRun:
            let now = try bundle.loadConfig()
            new.takeAccess(from: now)
            let removed = old.hostFiles.subtracting(now.hostFiles)
            new.disks.removeAll { $0.readOnly && removed.contains($0.path) }
            if new.guestOS == .oldMac, !memory || now.installMedia == nil {
                new.installMedia = now.installMedia // what is in the drive stays there; a suspended guest needs the disc it had
            } else if new.guestOS != .oldMac, let disc = new.installMedia, removed.contains(disc) {
                new.installMedia = nil
            }
            if let disc = new.driverMedia, removed.contains(disc) { new.driverMedia = nil }
            if let discs = new.extraMedia, discs.contains(where: removed.contains) { new.extraMedia = discs.filter { !removed.contains($0) } }
        }
        return new
    }

    /// Reverts the VM to a snapshot; current state is discarded. Current files are moved aside
    /// first and put back on failure. If rollback also fails, retain recovery files and report
    /// their location rather than deleting the only original copy. If this is cut short altogether,
    /// the next lock on the bundle undoes it (SnapshotRecovery).
    public func restore(_ id: UUID, access: Access = .asInSnapshot) throws {
        // The configuration's lock too: what is changed there meanwhile would be lost.
        try locked { try bundle.withConfigLock { try restoreWhileLocked(id, access) } }
    }

    private func restoreWhileLocked(_ id: UUID, _ access: Access) throws {
        let fm = makeFileManager()
        // Taking the lock already undid whatever could be undone.
        if let recovery = try SnapshotRecovery.workspaces(in: bundle, fileManager: fm).first {
            throw VitrineError.io("unfinished snapshot restore at \(recovery.path); recover its original files before retrying or starting the VM")
        }
        let dir = directory(for: id)
        try Self.validatePath("snapshots/\(id.uuidString)/snapshot.json", in: bundle.url)
        let snap = try Self.decoder.decode(Snapshot.self, from: Data(contentsOf: dir.appendingPathComponent("snapshot.json")))
        guard snap.id == id else { throw VitrineError.invalidConfig("snapshot ID does not match its directory") }
        try validate(snap, in: dir)
        // The Secure Boot marker records which keys efivars.fd holds; it must not outlive them.
        let staleState = Self.memoryFiles + ["tpm", "efivars.fd", "efivars.secureboot"]
        for file in staleState { try Self.validatePath(file, in: bundle.url, recursive: true) }
        let work = bundle.url.appendingPathComponent(SnapshotRecovery.workPrefix + UUID().uuidString, isDirectory: true)
        let staged = work.appendingPathComponent("new", isDirectory: true)
        let backup = work.appendingPathComponent("old", isDirectory: true)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        try fm.createDirectory(at: backup, withIntermediateDirectories: true)
        var preserveRecoveryFiles = false
        defer { if !preserveRecoveryFiles { try? fm.removeItem(at: work) } }

        // 1. Clone the snapshot's files next to the bundle (same volume, so moves are atomic).
        for file in snap.files {
            let dst = staged.appendingPathComponent(file)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try DiskImage.clone(dir.appendingPathComponent(file), to: dst)
        }
        let old = try VMBundle(url: staged).loadConfig(), new = try restored(old, access, from: staged, memory: snap.includesMemory)
        if new != old { try VMBundle(url: staged).saveConfig(new) }
        // 2. Move every current state file aside: the snapshot's files, plus saved RAM (and
        //    TPM/EFI state) the snapshot doesn't have, which must not survive the restore.
        let toReplace = Set(snap.files).union(staleState.filter { fm.fileExists(atPath: bundle.resolve($0).path) })
            .filter { fm.fileExists(atPath: bundle.resolve($0).path) }
        var movedAside: [String] = []
        var installed: [String] = []
        // What is about to move, on disk before anything does.
        var stamps: [String: SnapshotRecovery.Stamp] = [:]
        for file in snap.files {
            let source = staged.appendingPathComponent(file)
            guard let stamp = try SnapshotRecovery.Stamp.read(source) else { throw VitrineError.fileNotFound(source.path) }
            stamps[file] = stamp
        }
        try SnapshotRecovery.Plan(originals: toReplace.sorted(), installed: stamps).write(in: work)
        do {
            for file in toReplace {
                let dst = backup.appendingPathComponent(file)
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: bundle.resolve(file), to: dst)
                movedAside.append(file)
            }
            // 3. Move the snapshot's files into place.
            for file in snap.files {
                let target = bundle.resolve(file)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                let source = staged.appendingPathComponent(file)
                try fm.moveItem(at: source, to: target)
                installed.append(file)
            }
            // 4. Done: from here the workspace no longer counts as an unfinished restore.
            try SnapshotRecovery.discard(work, fileManager: fm)
        } catch {
            let restoreError = error
            var rollbackErrors: [String] = []
            // Move our installed copies back into staging; never remove a destination that
            // someone replaced/changed meanwhile. Keep these copies until recovery succeeds.
            for file in installed.reversed() {
                do {
                    try Self.validatePath(file, in: bundle.url)
                    let target = bundle.resolve(file)
                    if let current = try SnapshotRecovery.Stamp.read(target) {
                        guard current == stamps[file] else { throw VitrineError.io("destination changed: \(target.path)") }
                        try fm.moveItem(at: target, to: staged.appendingPathComponent(file))
                    }
                } catch { rollbackErrors.append("\(file): \(error.localizedDescription)") }
            }
            for file in movedAside.reversed() {
                do {
                    try Self.validatePath(file, in: bundle.url)
                    let target = bundle.resolve(file)
                    guard try SnapshotRecovery.Stamp.read(target) == nil else {
                        throw VitrineError.io("recovery destination already exists: \(target.path)")
                    }
                    // FileManager.moveItem refuses an existing target; do not replace a new
                    // destination even if it appeared after the check above.
                    try fm.moveItem(at: backup.appendingPathComponent(file), to: target)
                } catch { rollbackErrors.append("\(file): \(error.localizedDescription)") }
            }
            if !rollbackErrors.isEmpty {
                preserveRecoveryFiles = true
                throw VitrineError.io("snapshot restore failed: \(restoreError.localizedDescription). Rollback incomplete: \(rollbackErrors.joined(separator: "; ")). Recovery files retained at \(work.path); original files remain at \(backup.path). Vitrine tries again the next time the VM is used; if it still can't, recover them before starting the VM")
            }
            throw restoreError
        }
    }

    /// Refuses the baseline of a disposable run that hasn't been rolled back yet (see
    /// `DisposableSession.baselineSnapshotID`); the run's cleanup removes it.
    public func delete(_ id: UUID) throws { try delete(id, allowingDisposableBaseline: false) }

    func delete(_ id: UUID, allowingDisposableBaseline: Bool) throws {
        try locked {
            if !allowingDisposableBaseline, DisposableSession(bundle: bundle).baselineSnapshotID == id {
                throw VitrineError.invalidConfig("this snapshot is the baseline of an unfinished disposable run and is needed to discard that run's changes; it is removed automatically once the VM is started and stopped again")
            }
            try Self.validatePath("snapshots/\(id.uuidString)", in: bundle.url)
            let dir = directory(for: id)
            guard FileManager.default.fileExists(atPath: dir.path) else { throw VitrineError.fileNotFound("snapshot \(id)") }
            try FileManager.default.removeItem(at: dir)
        }
    }

    /// Hex digits an ID prefix needs, as many as `snapshot list` prints.
    static let minimumIDPrefix = 8

    /// The one snapshot `key` means: its ID, its name, or the start of its ID (8 hex digits or
    /// more). Restoring and deleting can't be undone, so anything ambiguous is refused.
    public func resolve(_ key: String) throws -> Snapshot {
        let all = list(), lower = key.lowercased()
        if let exact = all.first(where: { $0.id.uuidString.lowercased() == lower }) { return exact }
        let isPrefix = lower.allSatisfy { "0123456789abcdef-".contains($0) } && lower.filter { $0 != "-" }.count >= Self.minimumIDPrefix
        let matches = all.filter { $0.name == key || (isPrefix && $0.id.uuidString.lowercased().hasPrefix(lower)) }
        guard let match = matches.first else {
            throw VitrineError.invalidConfig("no snapshot \(key) (give its name, or at least the first \(Self.minimumIDPrefix) characters of its ID)")
        }
        guard matches.count == 1 else {
            throw VitrineError.invalidConfig("\(matches.count) snapshots match \(key); give the full ID of one:\n"
                + matches.map { "  \($0.id.uuidString)  \($0.name)" }.joined(separator: "\n"))
        }
        return match
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()
}

extension VMConfig {
    /// For a copy of the VM under another name: its disk keeps announcing the host name it has, until
    /// the guest changes it.
    mutating func rename(to newName: String) {
        guestHostname = dhcpHostname
        name = newName
    }

    /// For a copy of a VM that still exists. The copy must not have its machine-identifier.bin either.
    mutating func takeNewIdentity() {
        id = UUID()
        network.macAddress = randomMACAddress()
    }
}

/// Full copy of a VM with a fresh identity. Disks are APFS clones.
public enum VMCloner {
    /// What a clone in `folder` takes of its disk when that isn't the VM's: everything is copied then, which takes a
    /// while. nil on the same disk, where a clone is instant and takes nothing at first.
    public static func fullCopySize(of source: VMBundle, to folder: URL = VMLibrary.root) -> UInt64? {
        guard !VMMove.isSameVolume(source.url, folder) else { return nil }
        let left = ["snapshots/", "cache/", "transfer/"]
        return ((try? VMMove.items(of: source.url)) ?? []).filter { item in !left.contains { item.path.hasPrefix($0) } }.reduce(0) { $0 + $1.allocated }
    }

    /// - Parameter change: made to the copy's configuration before anything is written.
    /// - Parameter cancellation: of the copying that a clone on another disk takes.
    public static func clone(_ source: VMBundle, to dest: URL, newName: String, cancellation: BackupCancellation? = nil,
                             change: (inout VMConfig) throws -> Void = { _ in }) throws -> VMBundle {
        try source.withExclusiveLock {
            // A suspended guest's disks are consistent only with its saved memory, which a clone
            // can't take (it gets a new identity); booting the copy would be like after a power cut.
            if source.hasSavedState {
                throw source.oldMacSuspended ?? VitrineError.invalidConfig("\(source.name) is suspended; shut it down (or discard its suspended state) before cloning it")
            }
            var config = try source.loadConfig()
            config.features.sandbox = false // no copy may be deleted by an agent, unless `change` makes it a sandbox
            try change(&config)
            // Validate all source state before creating even the destination's parent. A writable
            // symlink or ../ path would otherwise leave the clone sharing or escaping its bundle.
            var files = try SnapshotStore(bundle: source).captureFiles(config: config, includeMemory: false)
                .filter { $0 != "config.json" && $0 != "machine-identifier.bin" }
            try SnapshotStore.validatePath("guest-account.secret", in: source.url, recursive: true)
            files.append("guest-account.secret")
            // Relative external read-only aliases must keep referring to the same host media after
            // the clone moves to another directory. They are references rather than captured files.
            func readOnlyReference(_ path: String) -> String {
                files.contains(path) ? path : source.resolve(path).resolvingSymlinksInPath().path
            }
            for index in config.disks.indices where config.disks[index].readOnly {
                config.disks[index].path = readOnlyReference(config.disks[index].path)
            }
            config.extraMedia = config.extraMedia?.map(readOnlyReference)
            config.installMedia = config.installMedia.map(readOnlyReference)
            config.driverMedia = config.driverMedia.map(readOnlyReference)
            let fm = FileManager.default
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            let size = fullCopySize(of: source, to: dest.deletingLastPathComponent())
            if let size {
                let space = VMBackup.Space(dest.deletingLastPathComponent(), library: VMLibrary.root, hooks: .init())
                guard !space.isLow(before: size) else { throw BackupError.noSpace(needed: size + space.reserve) }
            }
            guard mkdir(dest.path, 0o700) == 0 else { throw VitrineError.io("\(dest.path) already exists") }
            let out = VMBundle(url: dest)
            do {
                if size != nil {
                    // It takes a while: until it is whole nobody may use it, and Vitrine clears it away if this process dies.
                    guard fm.createFile(atPath: out.installingMarkerURL.path, contents: nil) else { throw VitrineError.io("cannot write \(out.installingMarkerURL.path)") }
                    try out.acquireRunLock(role: .operation)
                }
                // Disks and media inside the bundle, platform identity/NVRAM, EFI variables and the
                // TPM (a clone without it would fail BitLocker/TPM-sealed secrets), credentials.
                for f in files where fm.fileExists(atPath: source.resolve(f).path) {
                    let dst = out.resolve(f)
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    var info = stat()
                    if size != nil, lstat(source.resolve(f).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                        // Not as large as the disk claims to be.
                        try DiskImage.copySparse(from: source.resolve(f).path, size: UInt64(info.st_size), to: dst) { _ in try cancellation?.check() }
                        _ = copyfile(source.resolve(f).path, dst.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_STAT))
                    } else {
                        try DiskImage.clone(source.resolve(f), to: dst)
                    }
                }
                // machine-identifier.bin is intentionally not copied: the backend generates a new one,
                // since two VMs with the same identifier must never run together.
                config.rename(to: newName)
                config.takeNewIdentity()
                try out.saveConfig(config)
                if size != nil {
                    try fm.removeItem(at: out.installingMarkerURL)
                    out.releaseRunLock()
                }
            } catch {
                try? fm.removeItemForcibly(at: dest)
                if size != nil { out.releaseRunLock() }
                throw error
            }
            return out
        }
    }
}
