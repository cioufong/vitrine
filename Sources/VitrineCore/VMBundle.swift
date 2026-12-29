import Foundation

/// On-disk VM package: `<name>.vitrinevm/`.
public struct VMBundle: Sendable, Hashable {
    public static let pathExtension = "vitrinevm"

    public let url: URL

    public init(url: URL) { self.url = url.standardizedFileURL }

    public var name: String { url.deletingPathExtension().lastPathComponent }
    public var configURL: URL { url.appendingPathComponent("config.json") }
    public var machineIdentifierURL: URL { url.appendingPathComponent("machine-identifier.bin") }
    public var hardwareModelURL: URL { url.appendingPathComponent("hardware-model.bin") }
    public var auxiliaryStorageURL: URL { url.appendingPathComponent("aux-storage.bin") }
    public var savedStateURL: URL { url.appendingPathComponent("state.vzvmsave") }
    /// Present next to a VZ saved state that was made with an xHCI controller (states saved by
    /// older Vitrine versions have none, and VZ only restores into a matching configuration).
    public var savedStateUSBMarkerURL: URL { url.appendingPathComponent("state.usb") }
    /// Next to a VZ saved state: "1" if it was made with the SPICE clipboard port, "0" without
    /// (VZ only restores into a matching configuration). States from older versions have none.
    public var savedStateSpiceMarkerURL: URL { url.appendingPathComponent("state.spice") }

    /// Whether the saved state was made with the SPICE clipboard port; nil if not recorded.
    public var savedStateSpiceClipboard: Bool? {
        guard let data = try? Data(contentsOf: savedStateSpiceMarkerURL) else { return nil }
        switch String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) {
        case "1": return true
        case "0": return false
        default: return nil
        }
    }

    public func recordSavedStateSpiceClipboard(_ attached: Bool) throws {
        try Data((attached ? "1" : "0").utf8).write(to: savedStateSpiceMarkerURL, options: .atomic)
    }
    /// USB drives/devices attached when the VM was suspended; plugged in again on resume.
    public var suspendedUSBURL: URL { url.appendingPathComponent("usb-attachments.json") }
    /// Secret the host presents in its Hello to agents reachable over TCP (Windows on QEMU), which
    /// read it from SMBIOS OEM strings. Mode 0600.
    public var agentTokenURL: URL { url.appendingPathComponent("agent.token") }
    /// UEFI variable store (Linux guests).
    public var nvramURL: URL { url.appendingPathComponent("nvram.bin") }
    /// Serial console output (Linux guests).
    public var consoleLogURL: URL { url.appendingPathComponent("console.log") }
    public var cacheDirectory: URL { url.appendingPathComponent("cache", isDirectory: true) }
    /// QEMU: UEFI variable store copied from the firmware template on first start.
    public var efiVarsURL: URL { url.appendingPathComponent("efivars.fd") }
    /// QEMU: swtpm state (TPM 2.0 for Windows 11).
    public var tpmStateDirectory: URL { url.appendingPathComponent("tpm", isDirectory: true) }
    /// QEMU: saved machine state for suspend/resume.
    public var qemuStateURL: URL { url.appendingPathComponent("state.qemusave") }
    /// Suspended behind a gateway: what its next one must know (`GatewayMemory`).
    public var suspendedGatewayURL: URL { url.appendingPathComponent("state.gateway.json") }
    public var qemuLogURL: URL { url.appendingPathComponent("qemu.log") }
    /// Short-lived sockets (QMP, VNC, agent, TPM). Kept under /tmp: AF_UNIX paths are limited to 104 bytes.
    public var socketDirectory: URL {
        // Stable across processes (Swift's hashValue is randomized per launch): FNV-1a of the path.
        var h: UInt64 = 0xcbf29ce484222325
        for b in url.path.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vitrine-\(String(h, radix: 36))", isDirectory: true)
    }
    public var snapshotsDirectory: URL { url.appendingPathComponent("snapshots", isDirectory: true) }
    public var logURL: URL { url.appendingPathComponent("vitrine.log") }
    /// Last screen of the VM, shown in Control Center.
    public var thumbnailURL: URL { url.appendingPathComponent("thumbnail.png") }
    /// Shared with the guest as "Vitrine Transfer" for drag-and-drop.
    public var transferDirectory: URL { url.appendingPathComponent("transfer", isDirectory: true) }
    /// Present while a process owns the VM; contains its PID.
    public var lockURL: URL { url.appendingPathComponent("run.lock") }
    /// Present while the VM is being created (files copied, macOS installing). Its creator holds
    /// the lock meanwhile; with nobody holding it, the creation was interrupted.
    public var installingMarkerURL: URL { url.appendingPathComponent(".installing") }
    /// An empty folder counts too, see `isEmpty`.
    public var isInstalling: Bool { hasInstallingMarker || isEmpty }

    private var hasInstallingMarker: Bool { FileManager.default.fileExists(atPath: installingMarkerURL.path) }

    /// Nothing is there yet but the lock: the creator is about to write the marker or the settings, or it
    /// died before that, or in `abandonCreation` after deleting the marker.
    private var isEmpty: Bool {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: configURL.path), let names = try? fm.contentsOfDirectory(atPath: url.path) else { return false }
        return Set(names).isSubset(of: [lockURL.lastPathComponent, logURL.lastPathComponent])
    }

    /// Whether the VM is suspended: a saved state from either backend is waiting to be resumed.
    public var hasSavedState: Bool {
        FileManager.default.fileExists(atPath: savedStateURL.path) || FileManager.default.fileExists(atPath: qemuStateURL.path)
    }

    /// Deletes the suspended state (memory, USB marker, drives to plug back in), so the next start
    /// boots from disk. Throws when a state file can't be deleted: the VM is still suspended then,
    /// so what a resume needs besides it stays too.
    public func discardSavedState() throws {
        for file in [savedStateURL, qemuStateURL] {
            do { try FileManager.default.removeItem(at: file) } catch CocoaError.fileNoSuchFile {}
        }
        for file in [savedStateUSBMarkerURL, savedStateSpiceMarkerURL, suspendedUSBURL, suspendedGatewayURL] {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Resolves a config path: absolute paths stay as-is, relative ones are bundle-relative.
    public func resolve(_ path: String) -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        return url.appendingPathComponent(expanded)
    }

    /// What is wrong with a config.json, cause first (the path is long and goes last).
    static func describe(_ error: Error) -> String {
        func at(_ path: [CodingKey]) -> String {
            path.isEmpty ? "" : " (at \(path.map { $0.intValue.map { "[\($0)]" } ?? $0.stringValue }.joined(separator: ".")))"
        }
        switch error {
        case DecodingError.dataCorrupted(let c): return c.debugDescription + at(c.codingPath)
        case DecodingError.keyNotFound(let key, let c): return "missing \"\(key.stringValue)\"" + at(c.codingPath)
        case DecodingError.typeMismatch(_, let c), DecodingError.valueNotFound(_, let c):
            return c.debugDescription + at(c.codingPath)
        default: return "cannot parse: \(error.localizedDescription)"
        }
    }

    public func loadConfig() throws -> VMConfig {
        let data: Data
        do { data = try Data(contentsOf: configURL) } catch {
            throw VitrineError.fileNotFound(configURL.path)
        }
        return try config(from: data)
    }

    /// The config in `data`, the contents of a config.json. Messages say `source` instead of where the bundle has it.
    func config(from data: Data, source: String? = nil) throws -> VMConfig {
        let config: VMConfig
        do { config = try JSONDecoder().decode(VMConfig.self, from: data) } catch {
            throw VitrineError.invalidConfig("\(Self.describe(error)) in \(source ?? configURL.path)")
        }
        if config.version > VMConfig.currentVersion {
            throw VitrineError.unsupported("config version \(config.version) is newer than this Vitrine build")
        }
        return config
    }

    public func saveConfig(_ config: VMConfig) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)
        guard !VMLocation.isPointer(url) else { throw movedError }
        // Never makes the package's folder: a disk that was pulled out would get an empty VM where it was.
        try data.write(to: configURL, options: .atomic)
        // For a moved VM the library keeps the network settings, to know them without its disk.
        VMLibrary.refreshPointers(to: self)
    }

    /// Whoever still has the VM where it was must not write there: that is the library's pointer to it now.
    private var movedError: VitrineError { .backend("VM \(name) was moved to another folder; open it again") }

    /// Creates a new bundle directory with the given config. Fails if it already exists.
    @discardableResult
    public static func create(at url: URL, config: VMConfig) throws -> VMBundle {
        let bundle = try makeDirectory(at: url)
        do { try bundle.saveConfig(config) } catch {
            try? FileManager.default.removeItem(at: url) // the directory made just above
            throw error
        }
        return bundle
    }

    private static func makeDirectory(at url: URL) throws -> VMBundle {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // mkdir is atomic: of two concurrent creators with the same name, exactly one succeeds.
        guard mkdir(url.path, 0o700) == 0 else { // private: holds the guest password and seed media
            if errno == EEXIST { throw VitrineError.io("\(url.path) already exists") }
            throw VitrineError.io("cannot create \(url.path): \(String(cString: strerror(errno)))")
        }
        return VMBundle(url: url)
    }

    /// Creates a new bundle that stays locked and marked as being installed (hidden from the
    /// library, refused by start) until `finishCreation` or `abandonCreation`. Lock before marker:
    /// a marker seen without a lock holder always means an interrupted creation.
    public static func beginCreation(at url: URL, config: VMConfig) throws -> VMBundle {
        let bundle = try makeDirectory(at: url)
        do {
            try bundle.acquireRunLock(role: .operation)
            guard FileManager.default.createFile(atPath: bundle.installingMarkerURL.path, contents: nil) else {
                throw VitrineError.io("cannot write \(bundle.installingMarkerURL.path)")
            }
            try bundle.saveConfig(config)
        } catch {
            bundle.abandonCreation()
            throw error
        }
        return bundle
    }

    /// The bundle is complete: an ordinary VM from now on.
    public func finishCreation() throws {
        try FileManager.default.removeItem(at: installingMarkerURL)
        releaseRunLock()
    }

    /// Deletes a bundle whose creation failed in this process (its creator still holds the lock).
    public func abandonCreation() {
        let fm = FileManager.default
        fm.makeWritable(url) // may hold files copied off read-only media
        // The marker last: if this is cut short or a file can't be deleted, the rest stays hidden.
        do {
            for name in try fm.contentsOfDirectory(atPath: url.path) where ![installingMarkerURL, lockURL].map(\.lastPathComponent).contains(name) {
                try fm.removeItem(at: url.appendingPathComponent(name))
            }
            try fm.removeItem(at: url)
        } catch {}
        releaseRunLock()
    }

    /// Moves a bundle whose creation was interrupted (marker present, nobody holding the lock) to
    /// the Trash, so it can still be recovered. Nil when it isn't one; throws while its creator runs.
    /// An empty folder only once it is 10 minutes old: until then its creator may be about to lock it.
    @discardableResult
    public func trashAbandonedCreation() throws -> URL? {
        if !hasInstallingMarker {
            var info = stat()
            guard isEmpty, lstat(url.path, &info) == 0, info.st_mtimespec.tv_sec < time(nil) - 600 else { return nil }
        }
        return try withExclusiveLock {
            guard isInstalling else { return nil } // re-checked under the lock
            return try trashWhileLocked() // as deleteSafely(trash: true)
        }
    }

    /// Creates a new bundle, lets `populate` add its files and finish the config, then saves the
    /// config. The bundle is locked and hidden meanwhile (see `beginCreation`). If anything
    /// fails, the half-made bundle is deleted.
    @discardableResult
    public static func create(at url: URL, config: VMConfig,
                              populate: (VMBundle, inout VMConfig) throws -> Void) throws -> VMBundle {
        let bundle = try beginCreation(at: url, config: config)
        var config = config
        do {
            try populate(bundle, &config)
            try bundle.saveConfig(config)
            try bundle.finishCreation()
        } catch {
            bundle.abandonCreation()
            throw error
        }
        return bundle
    }

    /// `create(at:config:populate:)` for a `populate` that awaits (downloads, extraction).
    @discardableResult
    public static func create(at url: URL, config: VMConfig,
                              populate: (VMBundle, inout VMConfig) async throws -> Void) async throws -> VMBundle {
        let bundle = try beginCreation(at: url, config: config)
        var config = config
        do {
            try await populate(bundle, &config)
            try bundle.saveConfig(config)
            try bundle.finishCreation()
        } catch {
            bundle.abandonCreation()
            throw error
        }
        return bundle
    }

    /// Creates the VM's main disk and returns its file name: `disk.asif`, or `disk.img` for a raw
    /// image (including an ASIF request that fell back to raw, so the extension tells the truth).
    public func createMainDisk(sizeBytes: UInt64, format: DiskImageFormat) throws -> String {
        let name = format == .asif ? "disk.asif" : "disk.img"
        guard try DiskImage.create(at: resolve(name), sizeBytes: sizeBytes, format: format) != format else { return name }
        try FileManager.default.moveItem(at: resolve(name), to: resolve("disk.img"))
        return "disk.img"
    }

    // MARK: Ownership lock

    /// Who holds a bundle's lock: a VM run by Vitrine.app or `vitrinectl run`, or a short
    /// maintenance operation (snapshot, clone, restore).
    public enum LockRole: String, Sendable { case app, cli, operation }
    public struct LockOwner: Equatable, Sendable { public var pid: pid_t; public var role: LockRole }

    /// Role recorded when this process runs a VM. Vitrine.app sets `.app` at launch.
    nonisolated(unsafe) public static var processRole: LockRole = .cli

    /// Takes the bundle's exclusive lock (flock, so the kernel releases it if the process dies).
    /// Running a VM holds it for the VM's lifetime; snapshot/clone/restore hold it briefly.
    public func acquireRunLock(role: LockRole? = nil) throws {
        let key = lockURL.path
        if BundleLocks.shared.fd(for: key) != nil {
            throw VitrineError.backend("VM \(name) is already in use by this process")
        }
        guard !VMLocation.isPointer(url) else { throw movedError }
        try VMMove.checkIsSettled(self)
        let fd = open(key, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw VitrineError.io("cannot open \(key): \(String(cString: strerror(errno)))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            let owner = lockOwner()
            let what = owner?.role == .operation ? "busy (snapshot or clone in progress)" : "already running"
            throw VitrineError.backend("VM \(name) is \(what)\(owner.map { " (pid \($0.pid))" } ?? "")")
        }
        // A deletion may have renamed the bundle after open() but before flock(). An orphaned
        // inode is not ownership of the VM now at this path (and must never recreate its files).
        var held = stat(), current = stat()
        guard fstat(fd, &held) == 0, lstat(key, &current) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino,
              current.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw VitrineError.backend("VM \(name) moved or was deleted while acquiring its lock; retry")
        }
        let effectiveRole = role ?? Self.processRole
        // Nobody else uses the bundle now: undo a snapshot restore that was cut short.
        var recoveryProblem: String?
        do { try SnapshotRecovery.run(in: self) } catch {
            recoveryProblem = error.localizedDescription
            appendToLog("could not undo an interrupted snapshot restore: \(error.localizedDescription)")
        }
        if effectiveRole != .operation {
            // The marker alone: a folder that is still empty has no settings to start with anyway.
            if hasInstallingMarker {
                close(fd)
                throw VitrineError.backend("VM \(name) was never finished being created (its creation was interrupted); remove it and create it again")
            }
            let recovery: URL?
            do {
                recovery = try SnapshotRecovery.workspaces(in: self).first
            } catch {
                close(fd)
                throw VitrineError.io("cannot check snapshot recovery in \(url.path): \(error.localizedDescription)")
            }
            if let recovery {
                close(fd)
                throw VitrineError.backend("VM \(name) has unfinished snapshot recovery at \(recovery.path); recover its original files before starting the VM\(recoveryProblem.map { " (\($0))" } ?? "")")
            }
        }
        let text = "\(getpid()) \(effectiveRole.rawValue)\n"
        ftruncate(fd, 0)
        _ = text.withCString { pwrite(fd, $0, strlen($0), 0) }
        // Holding the lock means no live Vitrine process owns the VM: a QEMU still running for
        // it is an orphan, and must not keep the disk open under whatever comes next.
        if let note = QEMUOrphan.reap(bundle: self, id: (try? loadConfig())?.id, inspector: QEMUOrphan.lockInspector) {
            appendToLog(note)
        }
        let disks = (try? loadConfig())?.disks.map(\.path) ?? []
        for disk in disks where SnapshotStore.isInBundle(disk, self) {
            // Of a move to QEMU that was killed.
            for suffix in [DiskImage.unfinishedCopySuffix, DiskImage.attachedCloneSuffix] {
                let leftover = "\(disk).\(suffix)"
                if !disks.contains(where: { $0.lowercased() == leftover.lowercased() }) { unlink(resolve(leftover).path) }
            }
        }
        BundleLocks.shared.set(fd, for: key)
        VMLibrary.refreshPointers(to: self)
    }

    /// A line in the VM's log (same format as the controller's).
    func appendToLog(_ line: String) {
        let text = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: logURL) {
            _ = try? h.seekToEnd(); try? h.write(contentsOf: text); try? h.close()
        } else {
            try? text.write(to: logURL)
        }
    }

    /// Runs file edits under the exclusive bundle lock. Running VMs must edit through their owner.
    public func withExclusiveLockIfStopped(_ body: () throws -> Void) throws {
        try withExclusiveLock(body)
    }

    /// Whether this process currently holds the run lock.
    public var holdsRunLock: Bool { BundleLocks.shared.fd(for: lockURL.path) != nil }

    public func releaseRunLock() {
        guard let fd = BundleLocks.shared.take(lockURL.path) else { return }
        // A snapshot restore brings other settings.
        VMLibrary.refreshPointers(to: self)
        ftruncate(fd, 0)
        close(fd) // drops the flock
    }

    /// Whether the disk went away under a VM that this process holds the lock of. A file on it that is open stays
    /// dead, also when the disk is connected again at once.
    public var hasLostItsDisk: Bool {
        guard let fd = BundleLocks.shared.fd(for: lockURL.path) else { return false }
        var info = stat()
        return fstat(fd, &info) != 0
    }

    /// Whether the package whose lock this process holds is still the one at this path.
    var isStillLocked: Bool {
        guard let fd = BundleLocks.shared.fd(for: lockURL.path) else { return false }
        var held = stat(), there = stat()
        return fstat(fd, &held) == 0 && lstat(lockURL.path, &there) == 0 && held.st_dev == there.st_dev && held.st_ino == there.st_ino
    }

    /// Runs `body` while holding the bundle lock, so the VM can't be started (or modified by
    /// another process) halfway through.
    public func withExclusiveLock<T>(_ body: () throws -> T) throws -> T {
        try acquireRunLock(role: .operation)
        defer { releaseRunLock() }
        return try body()
    }

    /// The live holder of the lock, or nil when nobody holds it (stale files are ignored).
    public func lockOwner() -> LockOwner? {
        let key = lockURL.path
        if BundleLocks.shared.fd(for: key) != nil { return LockOwner(pid: getpid(), role: Self.processRole) }
        let fd = open(key, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return nil }
        // Locked: the holder writes its pid right after locking; allow it a moment.
        for _ in 0..<20 {
            var buf = [UInt8](repeating: 0, count: 64)
            let n = pread(fd, &buf, 63, 0)
            let parts = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self).split(whereSeparator: \.isWhitespace) : []
            if let first = parts.first, let pid = pid_t(first), pid > 1 {
                let role = parts.count > 1 ? LockRole(rawValue: String(parts[1])) ?? .cli : .cli
                return LockOwner(pid: pid, role: role)
            }
            usleep(10_000)
        }
        return nil
    }

    /// PID of the live process holding the lock, or nil.
    public func runningPID() -> pid_t? { lockOwner()?.pid }

    /// The VM's agent token (64 hex digits), created on first use.
    public func agentToken() throws -> String {
        if let s = try? String(contentsOf: agentTokenURL, encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.count == 64, t.allSatisfy(\.isHexDigit) { return t }
        }
        // SystemRandomNumberGenerator is the kernel CSPRNG (arc4random) on Darwin and can't fail.
        var rng = SystemRandomNumberGenerator()
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &rng)) }.joined()
        let fd = open(agentTokenURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw VitrineError.invalidConfig("can't write \(agentTokenURL.path)") }
        defer { close(fd) }
        fchmod(fd, 0o600)
        guard write(fd, token, token.utf8.count) == token.utf8.count else {
            throw VitrineError.invalidConfig("can't write \(agentTokenURL.path)")
        }
        return token
    }

    /// True while any process holds the lock, even if its pid could not be read.
    public var isLocked: Bool {
        if BundleLocks.shared.fd(for: lockURL.path) != nil { return true }
        let fd = open(lockURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return true
    }
}

/// Default location for VMs: ~/Library/Application Support/Vitrine/VMs (overridable with VITRINE_HOME).
public enum VMLibrary {
    public static var root: URL {
        if let custom = ProcessInfo.processInfo.environment["VITRINE_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Vitrine/VMs", isDirectory: true)
    }

    /// Shared cache for restore images.
    public static var cacheDirectory: URL {
        if let custom = ProcessInfo.processInfo.environment["VITRINE_CACHE"], !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Vitrine", isDirectory: true)
    }

    public static func bundleURL(named name: String) -> URL {
        root.appendingPathComponent("\(name).\(VMBundle.pathExtension)", isDirectory: true)
    }

    /// The library's VMs, moved ones where they are; those that can't be found now are in `unavailable`.
    /// Bundles still being created (or whose creation was interrupted) are left out unless `includingInstalling`.
    public static func list(includingInstalling: Bool = false) -> [VMBundle] {
        entries().compactMap { if case .vm(let bundle) = $0 { return bundle } else { return nil } }
            .filter { includingInstalling || !$0.isInstalling }
    }

    /// Finds a VM by bundle name or by path.
    public static func find(_ nameOrPath: String) throws -> VMBundle {
        let expanded = (nameOrPath as NSString).expandingTildeInPath
        if expanded.hasSuffix(".\(VMBundle.pathExtension)") || expanded.contains("/") {
            let url = URL(fileURLWithPath: expanded)
            guard FileManager.default.fileExists(atPath: url.path) else { throw VitrineError.fileNotFound(url.path) }
            // Only the library's own pointers count: one anywhere else could come from anyone.
            guard MCPPathPolicy.resolve(url.deletingLastPathComponent().path) == MCPPathPolicy.resolve(root.path) else { return VMBundle(url: url) }
            return try follow(url, strict: false)
        }
        let url = bundleURL(named: nameOrPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VitrineError.fileNotFound("no VM named \(nameOrPath) in \(root.path)")
        }
        return try follow(spelledAsThere(url), strict: false)
    }

    /// Most disks take `DEV` for `dev`; a VM has one name.
    private static func spelledAsThere(_ url: URL) -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        guard !names.contains(url.lastPathComponent),
              let name = names.first(where: { $0.caseInsensitiveCompare(url.lastPathComponent) == .orderedSame }) else { return url }
        return url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
    }

    /// Finds a VM by bundle name only, for callers that must not open a bundle elsewhere (the MCP
    /// server: a bundle an agent wrote to ~/Downloads could share the Mac's home). The name must be
    /// a valid VM name, and the bundle, symlinks resolved, must be directly in the library, or where the library
    /// says the user moved it, with the id it had then.
    public static func findByName(_ name: String, in library: URL = root) throws -> VMBundle {
        guard VMCreationJob.isValidVMName(name) else {
            throw VitrineError.invalidConfig("\(name) is not a VM name (letters, digits, . - _; no paths)")
        }
        let url = library.appendingPathComponent("\(name).\(VMBundle.pathExtension)", isDirectory: true)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw VitrineError.fileNotFound("no VM named \(name) in \(library.path)")
        }
        let parent = url.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL.path
        guard parent == library.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw VitrineError.invalidConfig("the VM \(name) is not in \(library.path)")
        }
        return try follow(url, strict: true)
    }
}

/// Lock descriptors held by this process, keyed by lock-file path. (flock locks belong to an open
/// file description, so a second open+flock from this process would conflict with its own lock.)
final class BundleLocks: @unchecked Sendable {
    static let shared = BundleLocks()
    private let mutex = NSLock()
    private var fds: [String: Int32] = [:]
    func fd(for key: String) -> Int32? { mutex.lock(); defer { mutex.unlock() }; return fds[key] }
    func set(_ fd: Int32, for key: String) { mutex.lock(); fds[key] = fd; mutex.unlock() }
    func take(_ key: String) -> Int32? { mutex.lock(); defer { mutex.unlock() }; return fds.removeValue(forKey: key) }
}

