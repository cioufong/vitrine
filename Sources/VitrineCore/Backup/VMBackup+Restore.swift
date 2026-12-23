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
        /// The library still has the original, so the VM got a new id, MAC address and machine identifier.
        case newIdentity
        /// Names of shared folders.
        case sharesLeftOut([String])
        /// Paths of read-only disks and discs outside the package.
        case externalFilesLeftOut([String])
        /// The VM was on a named network or bridged to an interface (`name`); it now uses the shared network (NAT).
        case networkReplaced(NetworkMode, name: String)
        /// Port forwards that listened on more than this Mac.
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
        // Without holes in files (a disk formatted as ExFAT) the disks take their full size.
        let hasHoles = pathconf(library.path, _PC_MIN_HOLE_SIZE) > 0
        let size = manifest.files.reduce(0) { $0 + (hasHoles ? $1.dataBytes : $1.size) }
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
            let original = try VMBundle(url: unpacked).loadConfig()
            guard original.id == manifest.vmID, original.guestOS.rawValue == manifest.guestOS,
                  original.effectiveArchitecture.rawValue == manifest.architecture, original.effectiveBackend.rawValue == manifest.backend else {
                throw BackupError.damaged("its settings don't match its description")
            }
            let reviewed = try Reviewed(original, files: manifest.files.map(\.path), hooks: hooks)
            var config = reviewed.config
            notes += reviewed.notes
            try checkPackage(unpacked, manifest: manifest, config: config, hooks: hooks)
            config.rename(to: name)

            // Saved before looking: whoever restores the same backup at the same time finds this VM.
            try withIdentityLock(in: library, lock: hooks.lock) {
                try bundle.saveConfig(config)
                if try hasVM(config.id, in: library, except: bundle) {
                    config.takeNewIdentity()
                    notes.insert(.newIdentity, at: 0)
                    try bundle.saveConfig(config)
                }
            }
            try cancellation.check()
            for path in manifest.files.map(\.path) where path != "config.json" {
                // As VMCloner: two VMs with the same machine identifier must never run together.
                if path == "machine-identifier.bin", notes.contains(.newIdentity) { continue }
                let target = bundle.url.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: unpacked.appendingPathComponent(path), to: target)
            }
            try FileManager.default.removeItem(at: unpacked)
            try config.validate(bundle: bundle, hostCPUs: hooks.hostCPUs, hostMemoryMiB: hooks.hostMemoryMiB)
            try hooks.beforeFinish(bundle)
            try syncTree(bundle.url, cancellation: cancellation)
            try cancellation.check()
            try bundle.finishCreation()
        } catch {
            bundle.abandonCreation()
            throw error
        }
        // Without the marker's removal on the disk, a power cut would make the VM look unfinished again.
        try? sync(bundle.url, full: true)
        try? sync(library, full: false)
        progress(.init(stage: .checking, fraction: 1))
        return Restored(bundle: bundle, notes: notes)
    }

    // MARK: Files

    /// Files that Vitrine reads into memory; none is anywhere near this size.
    private static let smallFiles = ["config.json", GuestCredentialStore.fileName, "machine-identifier.bin", "hardware-model.bin", "efivars.secureboot"]

    /// What can be refused before anything is unpacked.
    private static func checkFiles(of manifest: BackupManifest) throws {
        guard manifest.files.contains(where: { $0.path.utf8.elementsEqual("config.json".utf8) }) else {
            throw BackupError.damaged("it has no settings")
        }
        for file in manifest.files where smallFiles.contains(file.path) && file.size > 1 << 20 {
            throw BackupError.damaged("\(file.path) is too large")
        }
    }

    /// Names in a package that mean something to Vitrine but are never in a backup.
    private static let reservedNames = SnapshotStore.memoryFiles + [
        ".installing", "run.lock", "snapshots", "snapshot.json", "disposable-session.json", "agent.token", "ssh_known_hosts", "cache",
        "transfer", "thumbnail.png", "vitrine.log", "console.log", "qemu.log", "vitrinectl-run.log", "state.qemusave.partial", "efivars.fd.new",
    ]

    /// The files are those that an export writes, and nothing else; disks have a format this macOS can open.
    private static func checkPackage(_ folder: URL, manifest: BackupManifest, config: VMConfig, hooks: Hooks) throws {
        let referenced = config.packageFiles
        for file in manifest.files {
            let path = file.path
            let isKnown = SnapshotStore.persistentFiles.contains(path) && path != "tpm" || path == GuestCredentialStore.fileName
                || path.utf8.starts(with: "tpm/".utf8)
            guard isKnown || referenced.contains(where: { $0.utf8.elementsEqual(path.utf8) }) else {
                throw BackupError.damaged("it has a file that doesn't belong to the VM: \(printable(path, 100))")
            }
        }
        // Asked of the file system, which has its own idea of which names are the same.
        for name in reservedNames {
            var info = stat()
            guard lstat(folder.appendingPathComponent(name).path, &info) != 0 else {
                throw BackupError.damaged("it has a file with a name that Vitrine uses itself: \(name)")
            }
        }
        for path in config.disks.map(\.path) where !hooks.supportsASIF && DiskImage.format(of: folder.appendingPathComponent(path)) == .asif {
            throw VitrineError.unsupported("the disk \(path) has Apple's sparse image format (ASIF), which needs macOS 26 or later")
        }
    }

    // MARK: Identity

    /// One restore at a time decides about the identity in a library, so that one of two keeps it. Where
    /// folders can't be locked it goes on without: then both may get a new one, but never the same.
    private static func withIdentityLock(in library: URL, lock: (Int32) -> Int32, _ body: () throws -> Void) throws {
        let fd = open(library.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw VitrineError.io("cannot open \(library.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        // Held only for a moment by anyone.
        while lock(fd) != 0, errno == EWOULDBLOCK || errno == EINTR { usleep(2000) }
        try body()
    }

    /// Whether another VM in the library has this id, also one that is suspended or not finished yet.
    /// Settings of a newer Vitrine count too; a VM whose settings can't be read can't run either.
    private static func hasVM(_ id: UUID, in library: URL, except own: VMBundle) throws -> Bool {
        struct Identity: Decodable { var id: UUID }
        return try FileManager.default.contentsOfDirectory(atPath: library.path).contains { name in
            let url = library.appendingPathComponent(name, isDirectory: true)
            guard url.pathExtension == VMBundle.pathExtension, name != own.url.lastPathComponent,
                  let data = try? Data(contentsOf: VMBundle(url: url).configURL) else { return false }
            return (try? JSONDecoder().decode(Identity.self, from: data))?.id == id
        }
    }

    // MARK: Getting it onto the disk

    private static func syncTree(_ root: URL, cancellation: BackupCancellation) throws {
        for case let path as String in FileManager.default.enumerator(atPath: root.path) ?? .init() {
            try cancellation.check()
            try sync(root.appendingPathComponent(path), full: false)
        }
        try sync(root, full: true)
    }

    /// `full` also empties the disk's own cache, with all that was synced before.
    private static func sync(_ url: URL, full: Bool) throws {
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
    fileprivate static func printable(_ text: String, _ limit: Int, lines: Bool = false) -> String {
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

        /// `files` are those in the backup.
        init(_ original: VMConfig, files: [String], hooks: Hooks) throws {
            config = VMConfig(name: original.name, guestOS: original.guestOS, cpuCount: original.cpuCount, memoryMiB: original.memoryMiB)
            config.id = original.id
            config.backend = original.backend
            config.architecture = original.architecture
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
            try takeNetwork(original.network)
            try takeDisplay(original.display)
            takeFeatures(original.features)
            if let account = original.account {
                // `validate` checks which characters it has.
                guard account.username.utf8.count <= 255 else { throw BackupError.damaged("the user name in its settings is too long") }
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
                    throw BackupError.damaged("its settings refer to a file with an invalid name")
                }
                guard SnapshotStore.isDiskPath(path), files.contains(where: { $0.utf8.elementsEqual(path.utf8) }) else {
                    throw BackupError.damaged("its settings refer to \(printable(path, 100)), which isn't one of its files")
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
                        throw VitrineError.unsupported("the VM needs the disk \(printable(disk.path, 1000)), which isn't in the backup")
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
                    throw VitrineError.unsupported("the VM starts from \(printable(path, 1000)), which isn't in the backup")
                }
                // QEMU takes what follows a comma for another file, anywhere on this Mac.
                guard initrd?.utf8.contains(UInt8(ascii: ",")) != true else {
                    throw VitrineError.unsupported("the VM starts from a file with a comma in its name")
                }
                guard commandLine.utf8.count <= 4096, !commandLine.unicodeScalars.contains(where: isControl) else {
                    throw BackupError.damaged("the kernel's command line in its settings is invalid")
                }
                config.boot = .kernel(kernel: kernel, initrd: initrd, commandLine: commandLine)
            }
            if !outside.isEmpty { notes.append(.externalFilesLeftOut(outside)) }
        }

        private mutating func takeNetwork(_ original: VMConfig.NetworkConfig) throws {
            var network = VMConfig.NetworkConfig()
            switch original.mode {
            case .nat, .hostOnly, .none: network.mode = original.mode
            case .network, .bridged:
                // Neither has to exist here, and one that does is this Mac's: a stranger's VM mustn't join it unasked.
                network.mode = .nat
                let name = original.mode == .network ? original.networkName : original.bridgeInterface
                notes.append(.networkReplaced(original.mode, name: printable(name ?? "", 100)))
            }
            // `validate` checks the format. A group address (the lowest bit) can't belong to a single machine.
            if let first = UInt8(original.macAddress.prefix(2), radix: 16), first & 1 != 0 {
                throw BackupError.damaged("the MAC address in its settings is invalid")
            }
            network.macAddress = original.macAddress
            func isLocal(_ forward: VMConfig.PortForward) -> Bool {
                VMConfig.PortForward.isListenAddress(forward.hostAddress) && (forward.hostAddress == "::1" || forward.hostAddress.hasPrefix("127."))
            }
            network.portForwards = original.portForwards.filter(isLocal)
            let others = original.portForwards.filter { !isLocal($0) }.map { forward in
                var forward = forward
                forward.hostAddress = printable(forward.hostAddress, 50)
                return forward
            }
            if !others.isEmpty { notes.append(.portForwardsLeftOut(others)) }
            config.network = network
        }

        private mutating func takeDisplay(_ original: VMConfig.DisplayConfig) throws {
            // Memory for the picture grows with it. `validate` checks the smallest size.
            guard original.widthPixels <= 16384, original.heightPixels <= 16384, (1...2000).contains(original.pixelsPerInch) else {
                throw BackupError.damaged("the display size in its settings is invalid")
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
            features.nestedVirtualization = original.nestedVirtualization
            features.disposable = original.disposable
            features.swapCommandOption = original.swapCommandOption
            features.pixelPerfectScaling = original.pixelPerfectScaling
            features.secureBoot = original.secureBoot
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
