import Foundation

/// Restores a VM from a backup, always as a new one. The backup may come from anyone: its settings decide
/// what the guest reaches on this Mac, so only settings listed in `Reviewed` are taken over.
extension VMBackup {
    public struct Restored: Sendable {
        public var bundle: VMBundle
        /// What differs from the VM that was exported.
        public var notes: [Note]
    }

    public enum Note: Equatable, Sendable {
        /// The library still has the original, or a VM that may be it because its settings can't be read. So the
        /// VM got a new id, MAC address and machine identifier.
        case newIdentity
        /// Names of shared folders.
        case sharesLeftOut([String])
        /// Paths of read-only disks and discs outside the package.
        case externalFilesLeftOut([String])
        /// The VM was on a named network or bridged to an interface (`name`). It now has the shared network
        /// (`by` is `nat`), or none when the old one had no internet or that isn't known.
        case networkReplaced(NetworkMode, name: String, by: NetworkMode)
        /// Port forwards that were taken over: the guest answers on these ports of this Mac, for this Mac only.
        case portForwardsKept([VMConfig.PortForward])
        /// Port forwards that listened on more than this Mac, or all when the VM has no network now.
        case portForwardsLeftOut([VMConfig.PortForward])
        /// Turned off: they give the guest something of this Mac without asking.
        case turnedOff([Feature])
        /// Reduced to what this Mac has.
        case cpusReduced(from: Int, to: Int)
        case memoryReduced(fromMiB: UInt64, toMiB: UInt64)
        /// A password was given, but the backup has none: anyone could have read or changed it.
        case notProtected

        public typealias NetworkMode = VMConfig.NetworkConfig.Mode
        public enum Feature: Equatable, Sendable {
            case microphone, startWithVitrine
            /// New USB devices went to the VM by themselves; now Vitrine asks.
            case connectNewUSBDevices
            case gdbPort
        }
    }

    /// Creates the VM `name` in the library from a backup. Takes as long as writing the disks: not for the
    /// main thread. The VM is hidden and locked until everything was checked and is on the disk; after an
    /// error there is none. Reports the stages as `export` does: `writing` is unpacking, `checking` is
    /// looking at the settings and getting the files onto the disk.
    public static func restore(_ url: URL, name: String, password: String?, library: URL = VMLibrary.root,
                               cancellation: BackupCancellation = .init(),
                               progress: (Progress) -> Void = { _ in }) throws -> Restored {
        try restore(url, name: name, password: password, library: library, cancellation: cancellation, hooks: Hooks(), progress: progress)
    }

    static func restore(_ url: URL, name: String, password: String?, library: URL, cancellation: BackupCancellation,
                        hooks: Hooks, progress: (Progress) -> Void) throws -> Restored {
        try cancellation.check()
        guard VMCreationJob.isValidVMName(name) else {
            throw VitrineError.invalidConfig("VM names use letters, digits, '.', '-' and '_' (up to 64, starting with a letter or digit)")
        }
        progress(.init(stage: .preparing, fraction: 0))
        // One descriptor throughout: the file at `url` may be replaced meanwhile.
        let backup = try BackupArchive.openBackup(url)
        defer { close(backup) }
        var notes: [Note] = []
        if password != nil, try !BackupArchive.isEncrypted(backup) { notes.append(.notProtected) }
        let manifest = try BackupArchive.readManifest(backup, password: password)
        try checkFiles(of: manifest)

        let destination = library.appendingPathComponent("\(name).\(VMBundle.pathExtension)", isDirectory: true)
        var info = stat()
        guard lstat(destination.path, &info) != 0 else { throw VitrineError.io("\(destination.path) already exists") }
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let space = Space(library, library: library, hooks: hooks)
        let size = sizeOnDisk(of: manifest, in: library)
        // Not more than a signed number holds, for whoever formats it.
        let noSpace = BackupError.noSpace(needed: min(size, UInt64(Int64.max) - space.reserve) + space.reserve)
        guard !space.isLow(before: min(size, UInt64(Int64.max))) else { throw noSpace }
        progress(.init(stage: .preparing, fraction: 1))

        // Settings of its own until those of the backup were checked.
        let bundle = try VMBundle.beginCreation(at: destination, config: VMConfig(name: name))
        do {
            let unpacked = bundle.url.appendingPathComponent(".unpacked", isDirectory: true)
            try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
            progress(.init(stage: .writing, fraction: 0))
            let total = manifest.files.reduce(0) { $0 + $1.dataBytes }
            do {
                let read = try BackupArchive.read(backup, password: password, into: unpacked, cancellation: cancellation, progress: { done in
                    if done < total { progress(.init(stage: .writing, fraction: Double(done) / Double(total))) }
                }, beforePiece: {
                    if space.isLow(before: UInt64(BackupArchive.maximumPiece)) { throw noSpace }
                })
                guard read == manifest else { throw BackupError.damaged("it was changed while it was read") }
            } catch { throw writeFailure(error, noSpace: noSpace, folder: library) }
            progress(.init(stage: .writing, fraction: 1))

            // Everything matched the checksum. The settings are still whatever the backup's maker wrote.
            progress(.init(stage: .checking, fraction: 0))
            let original = try VMBundle(url: unpacked).config(from: Data(contentsOf: unpacked.appendingPathComponent("config.json")),
                                                              source: "the backup's config.json")
            guard original.id == manifest.vmID, original.guestOS.rawValue == manifest.guestOS,
                  original.effectiveArchitecture.rawValue == manifest.architecture, original.effectiveBackend.rawValue == manifest.backend else {
                throw BackupError.damaged("its settings don't match its description")
            }
            let paths = manifest.files.map(\.path)
            let reviewed = try review(original, files: paths, in: unpacked, networkGivesInternet: manifest.networkGivesInternet, hooks: hooks)
            var config = reviewed.config
            notes += reviewed.notes
            try checkDiskFormats(of: config, in: unpacked, hooks: hooks)
            // Before the restore the user was told how large the disks can grow. An export always names the size;
            // whether this Mac can read it is no fault of the backup.
            for file in manifest.files {
                guard let found = reviewed.virtualSizes[file.path] else { continue }
                let name = printable(file.path, 100)
                guard let told = file.virtualSize else { throw BackupError.damaged("its description doesn't say how large the disk \(name) is") }
                if let found, found > max(file.size, told) { throw BackupError.damaged("the disk \(name) is larger than its description says") }
            }
            config.rename(to: name)

            // Saved before looking: whoever restores the same backup at the same time finds this VM.
            try withIdentityLock(in: library, cancellation: cancellation, hooks: hooks) {
                try bundle.saveConfig(config)
                if try hasVM(config.id, in: library, except: bundle, hooks: hooks) {
                    config.takeNewIdentity()
                    notes.insert(.newIdentity, at: 0)
                    try bundle.saveConfig(config)
                }
            }
            try cancellation.check()
            for path in paths where path != "config.json" {
                // As VMCloner: two VMs with the same machine identifier must never run together.
                if path == "machine-identifier.bin", notes.contains(.newIdentity) { continue }
                let target = bundle.url.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.moveItem(at: unpacked.appendingPathComponent(path), to: target)
            }
            try FileManager.default.removeItem(at: unpacked)
            try hooks.beforeFinish(bundle)
            try syncTree(bundle.url, cancellation: cancellation, sync: hooks.sync)
            try cancellation.check()
            try bundle.finishCreation()
        } catch {
            bundle.abandonCreation()
            throw error
        }
        // Without the marker's removal on the disk, a power cut would make the VM look unfinished again.
        // But the VM is there now: that is no reason to report a failure.
        for (folder, full) in [(bundle.url, true), (library, false)] {
            do { try hooks.sync(folder, full) } catch {
                bundle.appendToLog("restored, but not certain to be on the disk yet: \(error.localizedDescription)")
            }
        }
        progress(.init(stage: .checking, fraction: 1))
        return Restored(bundle: bundle, notes: notes)
    }

    /// What the restored VM takes of the disk with `library`, which may not exist yet.
    public static func sizeOnDisk(of manifest: BackupManifest, in library: URL = VMLibrary.root) -> UInt64 {
        // Without holes in files (a disk formatted as ExFAT) the disks take their full size.
        var folder = library.standardizedFileURL
        while access(folder.path, F_OK) != 0, folder.path != "/" { folder.deleteLastPathComponent() }
        let hasHoles = pathconf(folder.path, _PC_MIN_HOLE_SIZE) > 0
        return manifest.files.reduce(0) { $0 + (hasHoles ? $1.dataBytes : $1.size) }
    }

    /// What it takes at most once the guest has filled its disks; nil when that is hardly more than `sizeOnDisk`.
    public static func sizeWithFullDisks(of manifest: BackupManifest, in library: URL = VMLibrary.root) -> UInt64? {
        let now = sizeOnDisk(of: manifest, in: library)
        let full = manifest.files.reduce(UInt64(0)) {
            let (sum, overflow) = $0.addingReportingOverflow(max($1.size, $1.virtualSize ?? 0))
            return overflow ? .max : sum
        }
        return full > now && full - now >= max(now / 10, 1 << 30) ? full : nil
    }

    // MARK: Files

    /// Files that Vitrine reads into memory; none is anywhere near this size.
    private static let smallFiles = ["config.json", GuestCredentialStore.fileName, "machine-identifier.bin", "hardware-model.bin", "efivars.secureboot"]

    /// What can be refused before anything is unpacked.
    private static func checkFiles(of manifest: BackupManifest) throws {
        guard manifest.files.contains(where: { $0.path.utf8.elementsEqual("config.json".utf8) }) else {
            throw BackupError.damaged("it has no settings")
        }
        for file in manifest.files where isTooLarge(file.path, file.size) { throw BackupError.damaged("\(file.path) is too large") }
    }

    private static func isTooLarge(_ path: String, _ size: UInt64) -> Bool { smallFiles.contains(path) && size > 1 << 20 }

    /// Names in a package that mean something to Vitrine but are never in a backup.
    private static let reservedNames = SnapshotStore.memoryFiles + [
        ".installing", ".unpacked", "run.lock", "snapshots", "snapshot.json", "disposable-session.json", "agent.token", "ssh_known_hosts", "cache",
        "transfer", "thumbnail.png", "vitrine.log", "console.log", "qemu.log", "vitrinectl-run.log", "state.qemusave.partial", "efivars.fd.new",
        VMLocation.fileName, VMMove.markerName,
    ]

    /// The settings of a VM as a restore takes them over. Everything a restore refuses about the settings and
    /// the files they name is refused here, for an export too: `folder` is the package or its unpacked files.
    static func review(_ original: VMConfig, files: [String], in folder: URL, networkGivesInternet: Bool?, hooks: Hooks) throws -> Reviewed {
        var reviewed = try Reviewed(original, files: files, networkGivesInternet: networkGivesInternet, hooks: hooks)
        for path in files {
            var file = stat(), top = stat(), reserved = stat()
            if lstat(folder.appendingPathComponent(path).path, &file) == 0 {
                let size = UInt64(max(0, file.st_size))
                if isTooLarge(path, size) { throw VitrineError.invalidConfig("\(path) is too large") }
                try BackupArchive.checkSize(size, of: path)
            }
            // Asked of the file system, which has its own idea of which names are the same.
            guard let first = SnapshotStore.pathComponents(path).first, lstat(folder.appendingPathComponent(first).path, &top) == 0 else { continue }
            for name in reservedNames where lstat(folder.appendingPathComponent(name).path, &reserved) == 0
                && reserved.st_dev == top.st_dev && reserved.st_ino == top.st_ino {
                throw VitrineError.invalidConfig("the VM has a file with a name that Vitrine uses itself: \(printable(path, 100))")
            }
        }
        try checkBelongs(files, to: reviewed.config)
        for path in reviewed.config.disks.map(\.path) {
            let url = folder.appendingPathComponent(path)
            guard DiskImage.format(of: url) == .asif else { continue }
            let size = hooks.virtualSize(url)
            if let size { try BackupArchive.checkSize(size, of: path) }
            reviewed.virtualSizes.updateValue(size, forKey: path)
        }
        // The name is another one after a restore.
        var config = reviewed.config
        config.name = "vm"
        try config.validate(bundle: VMBundle(url: folder), hostCPUs: hooks.hostCPUs, hostMemoryMiB: hooks.hostMemoryMiB)
        return reviewed
    }

    /// The files are those that an export writes, and nothing else.
    private static func checkBelongs(_ files: [String], to config: VMConfig) throws {
        let referenced = config.packageFiles
        for path in files {
            let isKnown = SnapshotStore.persistentFiles.contains(path) && path != "tpm" || path == GuestCredentialStore.fileName
                || path.utf8.starts(with: "tpm/".utf8)
            guard isKnown || referenced.contains(where: { $0.utf8.elementsEqual(path.utf8) }) else {
                throw VitrineError.invalidConfig("there is a file that doesn't belong to the VM: \(printable(path, 100))")
            }
        }
    }

    private static func checkDiskFormats(of config: VMConfig, in folder: URL, hooks: Hooks) throws {
        for path in config.disks.map(\.path) where !hooks.supportsASIF && DiskImage.format(of: folder.appendingPathComponent(path)) == .asif {
            throw VitrineError.unsupported("the disk \(path) has Apple's sparse image format (ASIF), which needs macOS 26 or later")
        }
    }

    // MARK: Identity

    /// One restore at a time decides about the identity in a library, so that one of two keeps it. Where
    /// folders can't be locked it goes on without: then both may get a new one, but never the same.
    private static func withIdentityLock(in library: URL, cancellation: BackupCancellation, hooks: Hooks, _ body: () throws -> Void) throws {
        let fd = open(library.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw VitrineError.io("cannot open \(library.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        // Others hold it for a second at most.
        let end = ProcessInfo.processInfo.systemUptime + hooks.identityWait
        while hooks.lock(fd) != 0, errno == EWOULDBLOCK || errno == EINTR {
            try cancellation.check()
            guard ProcessInfo.processInfo.systemUptime < end else {
                throw VitrineError.io("another restore keeps the VM library \(library.path) locked; try again later")
            }
            usleep(10_000)
        }
        try body()
    }

    /// Whether another VM in the library has this id, or may have it because its settings can't be read. Also
    /// one that is suspended or still being made, but not what an interrupted creation left. Of settings
    /// written by a newer Vitrine only the id is looked at.
    private static func hasVM(_ id: UUID, in library: URL, except own: VMBundle, hooks: Hooks) throws -> Bool {
        struct Identity: Decodable { var id: UUID }
        // The lock is asked first: whoever finishes a VM deletes the marker before releasing the lock.
        func isLeftover(_ bundle: VMBundle) -> Bool { !bundle.isLocked && bundle.isInstalling }
        for attempt in 0..<10 {
            // Settings can be away for a moment, while a snapshot is restored or a VM is renamed.
            if attempt > 0 { hooks.beforeLookingAgain() }
            var unreadable: [VMBundle] = []
            // Moved VMs: the library knows the id even while their disk isn't connected. One it can't read may be this.
            if VMLibrary.pointers(in: library).contains(where: { $0.location.map { $0.vmID == id } ?? true }) { return true }
            for name in try FileManager.default.contentsOfDirectory(atPath: library.path) where name != own.url.lastPathComponent {
                let bundle = VMBundle(url: library.appendingPathComponent(name, isDirectory: true))
                var isFolder: ObjCBool = false
                guard bundle.url.pathExtension == VMBundle.pathExtension,
                      FileManager.default.fileExists(atPath: bundle.url.path, isDirectory: &isFolder), isFolder.boolValue, !VMLocation.isPointer(bundle.url) else { continue }
                if let data = try? Data(contentsOf: bundle.configURL), let identity = try? JSONDecoder().decode(Identity.self, from: data) {
                    if identity.id == id, !isLeftover(bundle) { return true }
                } else {
                    unreadable.append(bundle)
                }
            }
            if unreadable.allSatisfy(isLeftover) { return false }
        }
        return true
    }

    // MARK: Getting it onto the disk

    private static func syncTree(_ root: URL, cancellation: BackupCancellation, sync: (URL, Bool) throws -> Void) throws {
        for case let path as String in FileManager.default.enumerator(atPath: root.path) ?? .init() {
            try cancellation.check()
            try sync(root.appendingPathComponent(path), false)
        }
        try cancellation.check()
        try sync(root, true)
    }

    /// `full` also empties the disk's own cache, with all that was synced before.
    static func sync(_ url: URL, _ full: Bool) throws {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw VitrineError.io("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        if full, fcntl(fd, F_FULLFSYNC) == 0 { return }
        // Some file systems can't sync a folder.
        guard fsync(fd) == 0 || errno == ENOTSUP || errno == EINVAL else {
            throw VitrineError.io("cannot write \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: Settings

    /// Text of the backup for display: one line without control characters, not longer than `limit`.
    public static func printable(_ text: String, _ limit: Int = 200, lines: Bool = false) -> String {
        let scalars = text.unicodeScalars.filter { !isControl($0) || lines && ($0 == "\n" || $0 == "\t") }
        return String(String(String.UnicodeScalarView(scalars)).prefix(limit))
    }

    /// Also the marks that turn the direction of text around, and line separators.
    fileprivate static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: true
        default: scalar.properties.isBidiControl
        }
    }

    /// The settings of a backup as this Mac takes them over: a new `VMConfig` that only gets what is named
    /// here, so that a setting added later stays out until somebody looked at what it does (the tests fail
    /// then). Everything the guest could use to get at this Mac or its network is left out, with a note.
    struct Reviewed {
        private(set) var config: VMConfig
        private(set) var notes: [Note] = []
        /// The sizes of the disks in ASIF images, by path; nil for one that macOS can't read.
        fileprivate(set) var virtualSizes: [String: UInt64?] = [:]

        /// `files` are those in the backup. `networkGivesInternet` is about the named network it is on.
        init(_ original: VMConfig, files: [String], networkGivesInternet: Bool?, hooks: Hooks) throws {
            config = VMConfig(name: original.name, guestOS: original.guestOS, cpuCount: original.cpuCount, memoryMiB: original.memoryMiB)
            config.id = original.id
            config.backend = original.backend
            config.architecture = original.architecture
            config.virtualizationHardware = original.virtualizationHardware
            config.oldMacSystem = original.oldMacSystem
            if original.cpuCount > hooks.hostCPUs {
                config.cpuCount = hooks.hostCPUs
                notes.append(.cpusReduced(from: original.cpuCount, to: hooks.hostCPUs))
            }
            if original.memoryMiB > hooks.hostMemoryMiB {
                config.memoryMiB = hooks.hostMemoryMiB
                notes.append(.memoryReduced(fromMiB: original.memoryMiB, toMiB: hooks.hostMemoryMiB))
            }
            if !original.shares.isEmpty { notes.append(.sharesLeftOut(original.shares.map { printable($0.name, 100) })) }

            try takeFiles(of: original, files: files)
            try takeNetwork(original.network, givesInternet: networkGivesInternet)
            try takeDisplay(original.display)
            takeFeatures(original.features)
            if let account = original.account {
                // `validate` checks which characters it has.
                guard account.username.utf8.count <= 255 else { throw VitrineError.invalidConfig("the user name in the settings is too long") }
                var reviewed = VMConfig.GuestAccount(fullName: printable(account.fullName, 255), username: account.username)
                reviewed.autoLogin = account.autoLogin
                reviewed.remoteLogin = account.remoteLogin
                reviewed.provisioned = account.provisioned
                reviewed.agentInstalled = account.agentInstalled
                reviewed.setupFinalized = account.setupFinalized
                config.account = reviewed
            }

            // Only shown.
            config.installedOS = original.installedOS.map { printable($0, 200) }
            config.notes = printable(original.notes, 100_000, lines: true)
            config.windows3DDriverRemovalFailure = original.windows3DDriverRemovalFailure.map { printable($0, 1000) }
            // What is still to be done inside the guest.
            config.pendingDiskGrow = original.pendingDiskGrow
            config.windowsSetupOffline = original.windowsSetupOffline
            config.windowsSetupAgentSeen = original.windowsSetupAgentSeen
            config.windows3DDriverRemovalPending = original.windows3DDriverRemovalPending
            config.windows3DDriverRemoved = original.windows3DDriverRemoved
            // Compared with the names in DHCP leases. One that no guest announces is worth nothing.
            if let host = original.guestHostname, !host.isEmpty, host.utf8.count <= 255,
               host.allSatisfy({ $0.isLetter || $0.isNumber || "-._".contains($0) }) {
                config.guestHostname = host
            }
        }

        /// A path that isn't a plain relative one is a file of the Mac the backup was made on: something else
        /// may be there on this one.
        private mutating func takeFiles(of original: VMConfig, files: [String]) throws {
            var outside: [String] = []
            /// Whether the path names a file of the backup; false for one outside the package.
            func isInBackup(_ path: String) throws -> Bool {
                guard SnapshotStore.isRelativePath(path) else { return false }
                guard !path.unicodeScalars.contains(where: isControl) else {
                    throw VitrineError.invalidConfig("the settings refer to a file with an invalid name")
                }
                guard SnapshotStore.isDiskPath(path), files.contains(where: { $0.utf8.elementsEqual(path.utf8) }) else {
                    throw VitrineError.invalidConfig("the settings refer to \(printable(path, 100)), which isn't one of its files")
                }
                return true
            }
            func take(_ path: String) throws -> String? {
                if try isInBackup(path) { return path }
                outside.append(printable(path, 1000))
                return nil
            }

            for (index, disk) in original.disks.enumerated() {
                guard try isInBackup(disk.path) else {
                    // The first is the one the VM starts from.
                    guard disk.readOnly, index > 0 else {
                        throw VitrineError.unsupported("the VM needs the disk \(printable(disk.path, 1000)), which isn't in its package and so not in a backup")
                    }
                    outside.append(printable(disk.path, 1000))
                    continue
                }
                var reviewed = VMConfig.DiskConfig(path: disk.path, readOnly: disk.readOnly, interface: disk.interface)
                reviewed.caching = disk.caching
                config.disks.append(reviewed)
            }
            config.installMedia = try original.installMedia.flatMap(take)
            config.extraMedia = try original.extraMedia?.compactMap(take)
            config.driverMedia = try original.driverMedia.flatMap(take)

            switch original.boot {
            case nil: break
            case .efi: config.boot = .efi
            case .kernel(let kernel, let initrd, let commandLine):
                for path in [kernel] + [initrd].compactMap({ $0 }) where try !isInBackup(path) {
                    throw VitrineError.unsupported("the VM starts from \(printable(path, 1000)), which isn't in its package and so not in a backup")
                }
                // QEMU takes what follows a comma for another file, anywhere on this Mac.
                guard initrd?.utf8.contains(UInt8(ascii: ",")) != true else {
                    throw VitrineError.unsupported("the VM starts from a file with a comma in its name")
                }
                guard commandLine.utf8.count <= 4096, !commandLine.unicodeScalars.contains(where: isControl) else {
                    throw VitrineError.invalidConfig("the kernel's command line has line breaks or other control characters, or is longer than 4096 bytes; change commandLine in the VM's config.json")
                }
                config.boot = .kernel(kernel: kernel, initrd: initrd, commandLine: commandLine)
            }
            if !outside.isEmpty { notes.append(.externalFilesLeftOut(outside)) }
        }

        private mutating func takeNetwork(_ original: VMConfig.NetworkConfig, givesInternet: Bool?) throws {
            var network = VMConfig.NetworkConfig()
            switch original.mode {
            case .nat, .hostOnly, .none: network.mode = original.mode
            case .gateway:
                network.mode = .gateway
                network.gateway = original.gateway // `validate` checks it
            case .network, .bridged:
                // Neither has to exist here, and one that does is this Mac's: a stranger's VM mustn't join it
                // unasked. Never more network than before: bridged had the internet already, a named network
                // only if it is known. Not `hostOnly` for one without, where other VMs may be that it never reached.
                network.mode = original.mode == .bridged || givesInternet == true ? .nat : .none
                let name = original.mode == .network ? original.networkName : original.bridgeInterface
                notes.append(.networkReplaced(original.mode, name: printable(name ?? "", 100), by: network.mode))
            }
            // `validate` checks the format. A group address (the lowest bit) can't belong to a single machine.
            if VMConfig.NetworkConfig.isMACAddress(original.macAddress), let first = UInt8(original.macAddress.prefix(2), radix: 16), first & 1 != 0 {
                let address = original.macAddress, single = String(format: "%02x", first & 0xFE | 2) + address.dropFirst(2)
                throw VitrineError.invalidConfig("the MAC address \(address) is for a group of machines, not for one; change network.macAddress in the VM's config.json, for example to \(single)")
            }
            network.macAddress = original.macAddress
            func isLocal(_ forward: VMConfig.PortForward) -> Bool {
                VMConfig.PortForward.isListenAddress(forward.hostAddress) && (forward.hostAddress == "::1" || forward.hostAddress.hasPrefix("127."))
            }
            // `validate` refuses forwards without a network, and behind a gateway.
            func isKept(_ forward: VMConfig.PortForward) -> Bool { network.isConnected && network.mode != .gateway && isLocal(forward) }
            let kept = original.portForwards.filter(isKept)
            if !kept.isEmpty { notes.append(.portForwardsKept(kept)) }
            let others = original.portForwards.filter { !isKept($0) }.map { forward in
                var forward = forward
                forward.hostAddress = printable(forward.hostAddress, 50)
                return forward
            }
            if !others.isEmpty { notes.append(.portForwardsLeftOut(others)) }
            network.portForwards = kept
            config.network = network
        }

        private mutating func takeDisplay(_ original: VMConfig.DisplayConfig) throws {
            // Memory for the picture grows with it. `validate` checks the smallest size.
            guard original.widthPixels <= 16384, original.heightPixels <= 16384, (1...2000).contains(original.pixelsPerInch) else {
                throw VitrineError.invalidConfig("the display size in the settings is invalid")
            }
            var display = VMConfig.DisplayConfig(widthPixels: original.widthPixels, heightPixels: original.heightPixels,
                                                 pixelsPerInch: original.pixelsPerInch)
            display.autoResize = original.autoResize
            display.basicFramebuffer = original.basicFramebuffer
            display.acceleration3D = original.acceleration3D
            config.display = display
        }

        private mutating func takeFeatures(_ original: VMConfig.Features) {
            var features = VMConfig.Features()
            features.clipboard = original.clipboard
            features.coherence = original.coherence
            features.sound = original.sound
            features.closeAction = original.closeAction
            features.rosetta = original.rosetta
            features.timeSync = original.timeSync
            features.timeZone = original.timeZone // `validate` checks it
            features.nestedVirtualization = original.nestedVirtualization
            features.disposable = original.disposable
            features.swapCommandOption = original.swapCommandOption
            features.pixelPerfectScaling = original.pixelPerfectScaling
            features.secureBoot = original.secureBoot
            features.isolated = original.isolated
            features.usbConnect = original.usbConnect == .connect ? .ask : original.usbConnect
            var off: [Note.Feature] = []
            if original.microphone { off.append(.microphone) }
            if original.startWithVitrine { off.append(.startWithVitrine) }
            if original.usbConnect == .connect { off.append(.connectNewUSBDevices) }
            if original.gdbPort != nil { off.append(.gdbPort) }
            if !off.isEmpty { notes.append(.turnedOff(off)) }
            config.features = features
        }
    }
}

private extension VMConfig {
    /// The files in the package that the settings refer to.
    var packageFiles: [String] {
        var paths = disks.map(\.path) + (extraMedia ?? []) + [installMedia, driverMedia].compactMap { $0 }
        if case .kernel(let kernel, let initrd, _)? = boot { paths += [kernel] + [initrd].compactMap { $0 } }
        return paths.filter(SnapshotStore.isRelativePath)
    }
}
