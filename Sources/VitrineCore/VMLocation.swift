import Foundation

/// Where a VM is that was moved out of the library (docs/superpowers/specs/2026-12-29-vm-location-design.md).
/// A pointer stays in its place: a folder of the same name with `location.json`, which is this, and no settings.
/// The name stays taken that way for every check there is, and a VM whose disk isn't connected is still known.
public struct VMLocation: Codable, Equatable, Sendable {
    public static let fileName = "location.json"
    static let currentVersion = 1

    var version = VMLocation.currentVersion
    /// The VM's id. Whatever else is at `path` isn't it.
    public var vmID: UUID
    /// The volume it is on. Another one can have the same name, and one that is connected again can get another folder.
    public var volumeUUID: String
    public var volumeName: String
    /// Of the package, on the volume. Without symbolic links.
    public var path: String
    /// The VM's network settings when they were last saved, for whoever asks who uses a network while the
    /// disk isn't connected.
    public var network: VMConfig.NetworkConfig

    /// The location of the package at `url`; nil when its volume can't be recognized again.
    public init?(of url: URL, vmID: UUID, network: VMConfig.NetworkConfig) {
        guard let real = Self.realPath(url.path), let volume = Volume.containing(real), let path = volume.relativePath(of: real) else { return nil }
        self.vmID = vmID
        self.network = network
        volumeUUID = volume.uuid
        volumeName = volume.name
        self.path = path
    }

    static func realPath(_ path: String) -> String? {
        guard let found = realpath(path, nil) else { return nil }
        defer { free(found) }
        // The startup disk's data is joined to `/`; one spelling for one file.
        let path = String(cString: found), data = "/System/Volumes/Data/"
        return path.hasPrefix(data) ? String(path.dropFirst(data.count - 1)) : path
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        version = try values.decode(Int.self, forKey: .version)
        vmID = try values.decode(UUID.self, forKey: .vmID)
        volumeUUID = try values.decode(String.self, forKey: .volumeUUID)
        volumeName = try values.decode(String.self, forKey: .volumeName)
        path = try values.decode(String.self, forKey: .path)
        // A kind of network that this Vitrine doesn't know is no reason not to find the VM.
        network = (try? values.decode(VMConfig.NetworkConfig.self, forKey: .network)) ?? .init()
    }

    // MARK: Volumes

    /// A connected volume.
    public struct Volume: Equatable, Sendable {
        public var uuid: String
        public var name: String
        /// Where paths on it start: its mount point, or `/` for the startup disk's data, which is joined to `/`.
        public var root: String

        /// All connected volumes that can be recognized again. Not snapshots, which have the UUID of their volume.
        static func connected() -> [Volume] {
            var list: UnsafeMutablePointer<statfs>?
            let count = getmntinfo_r_np(&list, MNT_NOWAIT)
            guard count > 0, let list else { return [] }
            defer { free(list) }
            return (0..<Int(count)).compactMap { Volume(list[$0]) }
        }

        static func containing(_ path: String) -> Volume? {
            var info = statfs()
            return statfs(path, &info) == 0 ? Volume(info) : nil
        }

        private init?(_ info: statfs) {
            func text<T>(_ field: T) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
            guard info.f_flags & UInt32(MNT_LOCAL) != 0, text(info.f_mntfromname).hasPrefix("/dev/") else { return nil }
            let mountPoint = text(info.f_mntonname)
            // macOS itself, which says it has the UUID of its data's volume.
            if mountPoint == "/", info.f_flags & UInt32(MNT_RDONLY) != 0 { return nil }
            // A new URL each time: a URL keeps what it was told once.
            guard let values = try? URL(fileURLWithPath: mountPoint, isDirectory: true).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey]),
                  let uuid = values.volumeUUIDString else { return nil }
            self.uuid = uuid
            name = values.volumeName ?? (mountPoint as NSString).lastPathComponent
            root = mountPoint == "/System/Volumes/Data" ? "/" : mountPoint
        }

        init(uuid: String, name: String, root: String) {
            self.uuid = uuid
            self.name = name
            self.root = root
        }

        /// Empty for the volume's top folder.
        func relativePath(of real: String) -> String? {
            if real == root { return "" }
            if root == "/" { return String(real.drop { $0 == "/" }) }
            guard real.hasPrefix(root + "/") else { return nil }
            return String(real.dropFirst(root.count + 1))
        }

        func url(of relative: String) -> URL {
            URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(relative, isDirectory: true)
        }
    }

    // MARK: Finding the VM

    /// Why a moved VM can't be used now.
    public enum Problem: Equatable, Sendable {
        case notConnected(volume: String)
        /// Two connected volumes say they are the VM's: one is a copy of the other.
        case twoVolumes(volume: String)
        case missing(path: String)
        /// There is another VM at the path.
        case otherVM(path: String)
        /// The pointer's folder has another name than the VM.
        case renamed(name: String)
        /// The pointer can't be read.
        case unreadable(path: String)
        /// The VM's settings can't be read, so it isn't certain that it is this one.
        case unknownVM(path: String)
    }

    /// Where the package is, or would be: on each connected volume with the UUID. The startup disk gets another UUID when
    /// macOS is installed anew and everything brought over from a backup or another Mac: without a volume with the UUID,
    /// the VM is also taken from the same place there, when its id says that it is the one.
    func candidates(among volumes: [Volume]) -> [URL] { places(among: volumes).map(\.url) }

    private func places(among volumes: [Volume]) -> [(volume: Volume, url: URL)] {
        // One volume can be mounted once only, but may be listed twice.
        var seen = Set<String>()
        let places = volumes.filter { seen.insert($0.root).inserted }.map { (volume: $0, url: $0.url(of: path)) }
        let exact = places.filter { $0.volume.uuid == volumeUUID }
        return exact.isEmpty ? places.filter { $0.volume.root == "/" && VMBundle(url: $0.url).storedID == vmID } : exact
    }

    /// The VM, or why it can't be used. Settings that can't be read are let through unless `strict`: a
    /// snapshot restore that was cut short is undone when the VM is locked next, and `loadConfig` says what is wrong.
    func resolve(name: String, strict: Bool, among volumes: [Volume]) -> Result<VMBundle, ProblemError> {
        func problem(_ p: Problem) -> Result<VMBundle, ProblemError> { .failure(.init(name: name, problem: p)) }
        let places = places(among: volumes)
        guard let (volume, url) = places.first else { return problem(.notConnected(volume: volumeName)) }
        guard places.count == 1 else { return problem(.twoVolumes(volume: volumeName)) }
        let bundle = VMBundle(url: url)
        guard !path.split(separator: "/").contains(".."), bundle.url.pathExtension == VMBundle.pathExtension else {
            return problem(.unreadable(path: url.path))
        }
        // Nothing in between may have become a link: the path is one without any.
        var isFolder: ObjCBool = false
        guard let real = Self.realPath(url.path), real.lowercased() == url.path.lowercased(),
              FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue,
              Volume.containing(real)?.uuid == volume.uuid else { // not of another disk mounted in between
            return problem(.missing(path: url.path))
        }
        guard bundle.name == name else { return problem(.renamed(name: bundle.name)) }
        switch bundle.storedID {
        case vmID: return .success(bundle)
        case .some: return problem(.otherVM(path: url.path))
        case nil: return strict ? problem(.unknownVM(path: url.path)) : .success(bundle)
        }
    }

    public struct ProblemError: Error, LocalizedError, Equatable, Sendable {
        public var name: String
        public var problem: Problem

        public init(name: String, problem: Problem) {
            self.name = name
            self.problem = problem
        }

        public var errorDescription: String? {
            switch problem {
            case .notConnected(let volume): return "\(name) is on the disk “\(volume)”, which isn't connected"
            case .twoVolumes(let volume): return "\(name) is on the disk “\(volume)”, but two connected disks say they are it (one is a copy of the other); disconnect one"
            case .missing(let path): return "\(name) isn't at \(path) any more"
            case .otherVM(let path): return "\(name) isn't at \(path) any more; there is another VM"
            case .renamed(let old): return "the VM \(old) was moved to another folder, and its entry in the library was renamed to \(name); name it \(old) again"
            case .unreadable(let path): return "it isn't known where \(name) is: \(path) can't be read"
            case .unknownVM(let path): return "the settings in \(path) can't be read, so it isn't certain that this is \(name)"
            }
        }
    }

    // MARK: The pointer

    /// The file alone decides: an older Vitrine that still has the VM open where it was may save its settings there.
    static func isPointer(_ folder: URL) -> Bool {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(fileName).path)
    }

    static func read(from pointer: URL) -> VMLocation? {
        guard let data = try? Data(contentsOf: pointer.appendingPathComponent(fileName)),
              let location = try? JSONDecoder().decode(VMLocation.self, from: data), location.version <= currentVersion else { return nil }
        return location
    }

    /// Whole and on the disk itself once this returns.
    func write(to pointer: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try DurableFile.write(encoder.encode(self), to: pointer.appendingPathComponent(Self.fileName))
    }
}

/// Files that must be there after a power cut.
enum DurableFile {
    static func write(_ data: Data, to url: URL) throws {
        let new = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        do {
            try data.write(to: new, options: .withoutOverwriting)
            try sync(new)
            guard rename(new.path, url.path) == 0 else {
                throw VMMove.Failure.system(.write, url.path)
            }
            try sync(url.deletingLastPathComponent())
        } catch {
            unlink(new.path)
            throw error
        }
    }

    /// Gets a file, or a folder's list of names, out of every cache there is. fsync alone may leave it in the drive's.
    static func sync(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw VMMove.Failure.system(.open, url.path) }
        defer { close(fd) }
        guard fcntl(fd, F_FULLFSYNC) == 0 || fsync(fd) == 0 else {
            throw VMMove.Failure.system(.write, url.path)
        }
    }
}

public extension VMBundle {
    /// The VM that was here is in another folder now; what is left is the library's pointer to it.
    var isMovedAway: Bool { VMLocation.isPointer(url) }

    /// The VM's folder in the library, or what stands for it there: the same wherever the VM is moved to.
    var libraryURL: URL { VMLibrary.pointers(to: url).first.map { VMBundle(url: $0.url).url } ?? url }

    /// The id in the settings, also in those of a newer Vitrine; nil when they can't be read.
    internal var storedID: UUID? {
        struct Identity: Decodable { var id: UUID }
        guard let data = try? Data(contentsOf: configURL) else { return nil }
        return (try? JSONDecoder().decode(Identity.self, from: data))?.id
    }
}

// MARK: The library

/// A VM of the library that can't be used now, because it was moved to where it can't be found.
public struct UnavailableVM: Equatable, Sendable {
    /// Its folder in the library.
    public let pointer: URL
    public let location: VMLocation?
    public let error: VMLocation.ProblemError
    public var name: String { error.name }
}

public extension VMLibrary {
    enum Entry: Sendable {
        case vm(VMBundle)
        case unavailable(UnavailableVM)
    }

    /// Everything in the library in the order of the names, moved VMs where they are. Also VMs still being made.
    static func entries(in library: URL = root) -> [Entry] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: library, includingPropertiesForKeys: nil) else { return [] }
        var volumes: [VMLocation.Volume]?
        return items.filter { $0.pathExtension == VMBundle.pathExtension }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { url in
                guard VMLocation.isPointer(url) else { return .vm(VMBundle(url: url)) }
                if volumes == nil { volumes = VMLocation.Volume.connected() }
                return entry(pointer: url, strict: false, volumes: volumes!)
            }
    }

    private static func entry(pointer: URL, strict: Bool, volumes: [VMLocation.Volume]) -> Entry {
        let name = VMBundle(url: pointer).name
        guard let location = VMLocation.read(from: pointer) else {
            let file = pointer.appendingPathComponent(VMLocation.fileName).path
            return .unavailable(.init(pointer: pointer, location: nil, error: .init(name: name, problem: .unreadable(path: file))))
        }
        switch location.resolve(name: name, strict: strict, among: volumes) {
        case .success(let bundle): return .vm(bundle)
        case .failure(let error): return .unavailable(.init(pointer: pointer, location: location, error: error))
        }
    }

    /// The moved VMs that can't be used now.
    static func unavailable(in library: URL = root) -> [UnavailableVM] {
        entries(in: library).compactMap { if case .unavailable(let vm) = $0 { return vm } else { return nil } }
    }

    /// The VM that the folder `url` of the library is, or stands for.
    internal static func follow(_ url: URL, strict: Bool) throws -> VMBundle {
        guard VMLocation.isPointer(url) else { return VMBundle(url: url) }
        switch entry(pointer: url, strict: strict, volumes: VMLocation.Volume.connected()) {
        case .vm(let bundle): return bundle
        case .unavailable(let vm): throw vm.error
        }
    }

    /// The pointers in the library, with where they say their VM is.
    internal static func pointers(in library: URL = root) -> [(url: URL, location: VMLocation?)] {
        ((try? FileManager.default.contentsOfDirectory(at: library, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == VMBundle.pathExtension && VMLocation.isPointer($0) }
            .map { ($0, VMLocation.read(from: $0)) }
    }

    /// The pointers to the package at `url`, which may be gone by now.
    internal static func pointers(to url: URL, in library: URL = root) -> [(url: URL, location: VMLocation)] {
        let all = pointers(in: library).compactMap { p in p.location.map { (url: p.url, location: $0) } }
        guard !all.isEmpty else { return [] }
        let volumes = VMLocation.Volume.connected(), wanted = MCPPathPolicy.resolve(url.path).lowercased()
        return all.filter { p in
            p.location.candidates(among: volumes).contains { MCPPathPolicy.resolve($0.path).lowercased() == wanted }
        }
    }

    /// Where moved VMs are, or would be if they weren't missing, on the disks that are connected.
    static func movedPackages(in library: URL = root) -> [URL] {
        let locations = pointers(in: library).compactMap(\.location)
        guard !locations.isEmpty else { return [] }
        let volumes = VMLocation.Volume.connected()
        return locations.flatMap { $0.candidates(among: volumes) }
    }

    /// Whether a VM of the library has this id, or a moved one had it when it was last seen.
    internal static func hasVM(withID id: UUID, in library: URL = root) -> Bool {
        entries(in: library).contains {
            switch $0 {
            case .vm(let bundle): return bundle.storedID == id
            case .unavailable(let vm): return vm.location?.vmID == id
            }
        }
    }

    /// The network settings of all VMs, also of those whose disk isn't connected.
    static func networkSettings() -> [(name: String, network: VMConfig.NetworkConfig)] {
        entries().compactMap {
            switch $0 {
            case .vm(let bundle):
                if bundle.isInstalling { return nil }
                if let config = try? bundle.loadConfig() { return (bundle.name, config.network) }
                return pointers(to: bundle.url).first.map { (bundle.name, $0.location.network) }
            case .unavailable(let vm): return vm.location.map { (vm.name, $0.network) }
            }
        }
    }

    /// The VMs on the network `name`, with their network settings.
    static func users(ofNetwork name: String) -> [(name: String, network: VMConfig.NetworkConfig)] {
        networkSettings().filter { $0.network.mode == .network && $0.network.networkName == name }
    }

    /// Brings the pointers to a VM up to date: with its network settings, and with the volume that it is on now.
    internal static func refreshPointers(to bundle: VMBundle, library: URL = root) {
        let pointers = pointers(to: bundle.url, in: library)
        guard !pointers.isEmpty, let config = try? bundle.loadConfig() else { return }
        let volumes = VMLocation.Volume.connected()
        for pointer in pointers where pointer.location.vmID == config.id {
            var location = pointer.location
            location.network = config.network
            // A move that isn't over goes by the volume that is in the pointer.
            if !volumes.contains(where: { $0.uuid == location.volumeUUID }), !VMMove.isPending(in: library),
               let now = VMLocation(of: bundle.url, vmID: config.id, network: config.network) { location = now }
            guard location != pointer.location else { continue }
            do { try location.write(to: pointer.url) } catch {
                bundle.appendToLog("could not update \(pointer.url.path): \(error.localizedDescription)")
            }
        }
    }

    /// Forgets a VM that can't be used now. Nothing is touched but the pointer, and what an interrupted move left.
    static func remove(_ vm: UnavailableVM) throws {
        guard VMLocation.isPointer(vm.pointer) else { throw VMMove.Failure.isVM(path: vm.pointer.path) }
        let own = [VMLocation.fileName, "config.json", "run.lock", ".DS_Store"]
        let others = try FileManager.default.contentsOfDirectory(atPath: vm.pointer.path).filter { name in !own.contains(name) && !name.hasPrefix(".\(VMLocation.fileName).") }
        guard others.isEmpty else {
            throw VMMove.Failure.otherFiles(folder: vm.pointer.path, names: others.sorted().joined(separator: ", "))
        }
        try removePointer(vm.pointer)
        // A move to a disk that is gone for good: the original takes the VM's place again.
        VMMove.finishInterrupted(in: vm.pointer.deletingLastPathComponent())
    }

    /// Takes the pointer away in one step.
    internal static func removePointer(_ pointer: URL) throws {
        let retired = pointer.deletingLastPathComponent().appendingPathComponent(".vitrine-delete-\(UUID().uuidString)")
        try FileManager.default.moveItem(at: pointer, to: retired)
        try? FileManager.default.removeItem(at: retired)
    }
}
