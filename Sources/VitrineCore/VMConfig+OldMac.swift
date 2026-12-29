import Foundation

/// Old Macs with a PowerPC processor (`GuestOS.oldMac`), emulated by QEMU as a Power Mac G4 (`mac99`).
public extension VMConfig {
    /// Which of the two system families an old Mac runs. They keep the clock differently, and Mac OS 9
    /// takes less memory.
    enum OldMacSystem: String, Codable, Sendable, CaseIterable {
        case os9, osx

        public var label: String {
            switch self {
            case .os9: "Mac OS 9"
            case .osx: "Mac OS X (PowerPC)"
            }
        }
        /// The machine takes 2 GB at most; more than 1 GB isn't promised for Mac OS 9.
        public var memoryLimits: ClosedRange<UInt64> { self == .os9 ? 128...1024 : 256...2048 }
        /// The menu with Shut Down and Restart in it.
        public var shutDownMenu: String { self == .os9 ? "Special" : "Apple" }
        public var defaultMemoryMiB: UInt64 { self == .os9 ? 512 : 1024 }
        public var defaultDiskBytes: UInt64 { (self == .os9 ? 10 : 40) << 30 }
    }

    /// Systems of that time can't address more on an IDE disk (the limit is 128 GiB).
    static let oldMacDiskLimit: UInt64 = 120 << 30

    /// Whether a Vitrine agent exists for this guest.
    var supportsAgent: Bool { guestOS != .oldMac }

    /// Whether Vitrine can have the guest shut down. Old Macs ignore the request: only their own menu does it.
    var canRequestShutdown: Bool { guestOS != .oldMac }

    /// What to do instead, for the command line and AI agents.
    var shutDownInGuest: String {
        "an old Mac can't be asked to shut down. Choose Shut Down in its \((oldMacSystem ?? .osx).shutDownMenu) menu; the VM then stops by itself. "
            + "Forcing it off is like pulling the power cord and can damage its disk"
    }

    /// The settings of a new old Mac: nothing on that needs an agent or a device these systems have no driver for.
    static func oldMac(name: String, system: OldMacSystem) -> VMConfig {
        var c = VMConfig(name: name, guestOS: .oldMac, cpuCount: 1, memoryMiB: system.defaultMemoryMiB)
        c.oldMacSystem = system
        c.backend = .qemu
        c.architecture = .ppc
        c.installedOS = system.label
        c.display = DisplayConfig(widthPixels: 1024, heightPixels: 768, pixelsPerInch: 72)
        c.display.autoResize = false
        c.features.clipboard = false
        c.features.coherence = false
        c.features.sound = false
        c.features.timeSync = false
        c.features.usbConnect = .keepOnMac
        return c
    }

    /// The part of `validate` about old Macs, and about their settings on other guests.
    internal func validateOldMac(bundle: VMBundle?) throws {
        guard guestOS == .oldMac else {
            if effectiveArchitecture == .ppc { throw VitrineError.invalidConfig("only old Mac VMs have a PowerPC processor") }
            if oldMacSystem != nil { throw VitrineError.invalidConfig("oldMacSystem only applies to old Mac VMs") }
            return
        }
        func refuse(_ condition: Bool, _ why: String) throws { if condition { throw VitrineError.invalidConfig(why) } }
        try refuse(effectiveBackend != .qemu || effectiveArchitecture != .ppc, "old Mac VMs run on the QEMU backend with a PowerPC processor")
        guard let system = oldMacSystem else { throw VitrineError.invalidConfig("choose whether the old Mac runs Mac OS 9 or Mac OS X") }
        try refuse(cpuCount != 1, "an old Mac VM has one processor (QEMU emulates no more)")
        let memory = system.memoryLimits
        try refuse(!memory.contains(memoryMiB), "\(system.label) takes \(memory.lowerBound) to \(memory.upperBound) MiB of memory")
        try refuse(display.widthPixels > 1920 || display.heightPixels > 1200, "an old Mac's display is at most 1920×1200")
        try refuse(disks.count > 2, "an old Mac VM takes two disks at most")
        try refuse(disks.contains(where: \.readOnly), "an old Mac's disks can't be read-only; insert the image as a disc instead")
        try refuse(!shares.isEmpty, "old Macs can't use shared folders; put the files on a disc image instead")
        try refuse(account != nil, "Vitrine can't set up an account on old Macs")
        try refuse(boot != nil || extraMedia != nil || driverMedia != nil, "old Macs start from their disk or from the disc in their drive")
        try refuse(display.autoResize, "an old Mac's display doesn't follow the window; its size is chosen in the guest")
        try refuse(pendingDiskGrow == true, "an old Mac's disk can't be enlarged")
        try refuse(features.sound || features.microphone, "Vitrine has no sound for old Macs yet")
        try refuse(features.clipboard || features.coherence || features.timeSync,
                   "clipboard sharing, seamless mode and setting the guest's clock need a Vitrine agent, which old Macs don't have")
        try refuse(features.usbConnect != .keepOnMac, "old Macs can't use the Mac's USB devices")
        if let bundle {
            for disk in disks {
                let size = DiskImage.virtualSize(of: bundle.resolve(disk.path).resolvingSymlinksInPath()) ?? 0
                try refuse(size > Self.oldMacDiskLimit, "an old Mac's disk is at most \(formatBytes(Self.oldMacDiskLimit))")
            }
        }
    }

    /// The disc in an old Mac's drive: nil also when its file is gone or can't be read, since the VM starts all the same.
    func oldMacDisc(in bundle: VMBundle) -> URL? {
        guard guestOS == .oldMac, let path = installMedia else { return nil }
        let url = bundle.resolve(path)
        return (try? OldMacDisc.check(url)) == nil ? nil : url
    }

    /// Whether the next start is from the disc: nothing was ever installed on the disk, and there is a disc.
    func oldMacNeedsDisc(in bundle: VMBundle) -> Bool {
        guard oldMacDisc(in: bundle) != nil, let disk = disks.first else { return false }
        return !DiskImage.hasApplePartitionMap(bundle.resolve(disk.path))
    }
}

/// What needs a VM that is off can't be done with a suspended one, and an old Mac is only shut down from its own menu.
public struct OldMacSuspended: Error, LocalizedError, Equatable {
    public let name: String
    public let system: VMConfig.OldMacSystem
    public init(name: String, system: VMConfig.OldMacSystem) { self.name = name; self.system = system }

    public var errorDescription: String? {
        "\(name) is suspended; resume it, choose Shut Down in its \(system.shutDownMenu) menu and try again"
    }
}

public extension VMBundle {
    /// To throw, for an old Mac, in place of what other suspended VMs say.
    var oldMacSuspended: OldMacSuspended? {
        guard hasSavedState, let config = try? loadConfig(), config.guestOS == .oldMac else { return nil }
        return OldMacSuspended(name: name, system: config.oldMacSystem ?? .osx)
    }
}

/// Disc images for old Macs.
public enum OldMacDisc {
    /// Why an image can't be used. The app has its own words for each.
    public struct Refusal: Error, LocalizedError, Equatable {
        public enum Reason: Sendable { case missing, unreadable, empty, dmg, rawCopy, notAMacDisc }
        public let reason: Reason
        public let url: URL
        public init(reason: Reason, url: URL) { self.reason = reason; self.url = url }

        /// What makes a .dmg usable.
        public var conversion: String {
            "hdiutil convert \(OldMacDisc.quoted(url.path)) -format UDTO -o \(OldMacDisc.quoted(url.deletingPathExtension().path))"
        }

        public var errorDescription: String? {
            let name = url.lastPathComponent
            return switch reason {
            case .missing: "File not found: \(url.path)"
            case .unreadable: "can't read \(url.path)"
            case .empty: "\(name) is empty"
            case .dmg: "\(name) is a .dmg image; convert it first: \(conversion)"
            case .rawCopy: "\(name) is a raw copy of a CD (2352-byte sectors, as in .bin/.cue); make an .iso or .cdr of it first"
            case .notAMacDisc: "\(name) doesn't look like the image of a Mac disc"
            }
        }
    }

    /// Throws a `Refusal` when QEMU can't use the image as it is.
    public static func check(_ url: URL) throws {
        func refuse(_ reason: Refusal.Reason) -> Refusal { Refusal(reason: reason, url: url) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { throw refuse(.missing) }
        guard !isFolder.boolValue, let h = try? FileHandle(forReadingFrom: url) else { throw refuse(.unreadable) }
        defer { try? h.close() }
        if DiskImage.isUDIF(url) { throw refuse(.dmg) }
        let start = (try? h.read(upToCount: 12)) ?? Data()
        guard start.count == 12 else { throw refuse(.empty) }
        // Every sector of a raw CD copy begins with this pattern, and takes 2352 bytes.
        if start == Data([0] + [UInt8](repeating: 0xFF, count: 10) + [0]) { throw refuse(.rawCopy) }
    }

    /// `check`, and that there is a Mac or ISO 9660 disc on it: what a new VM is installed from.
    public static func checkInstaller(_ url: URL) throws {
        try check(url)
        guard let h = try? FileHandle(forReadingFrom: url) else { throw Refusal(reason: .unreadable, url: url) }
        defer { try? h.close() }
        func bytes(_ offset: UInt64, _ count: Int) -> Data {
            guard (try? h.seek(toOffset: offset)) != nil else { return Data() }
            return (try? h.read(upToCount: count)) ?? Data()
        }
        let volume = bytes(1024, 2)
        guard bytes(0, 2) == Data("ER".utf8) || volume == Data("BD".utf8) || volume == Data("H+".utf8)
                || bytes(32769, 5) == Data("CD001".utf8) else {
            throw Refusal(reason: .notAMacDisc, url: url)
        }
    }

    fileprivate static func quoted(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
