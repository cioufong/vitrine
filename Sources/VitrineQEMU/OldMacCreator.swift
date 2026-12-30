import Foundation
import VitrineCore

/// Creates the VM of an old Mac (PowerPC). The system comes from the user's own disc, which stays where it is.
public enum OldMacCreator {
    public struct Options {
        public var name: String
        public var system: VMConfig.OldMacSystem
        public var disc: URL
        public var memoryMiB: UInt64
        public var diskBytes: UInt64
        public var bundleURL: URL?
        public init(name: String, system: VMConfig.OldMacSystem, disc: URL) {
            self.name = name; self.system = system; self.disc = disc
            memoryMiB = system.defaultMemoryMiB; diskBytes = system.defaultDiskBytes
        }
    }

    @discardableResult
    public static func create(_ o: Options) throws -> VMBundle {
        try OldMacDisc.checkInstaller(o.disc)
        guard (1 << 30...VMConfig.oldMacDiskLimit).contains(o.diskBytes) else {
            throw VitrineError.invalidConfig("an old Mac's disk has 1 GB to \(formatBytes(VMConfig.oldMacDiskLimit))")
        }
        var config = VMConfig.oldMac(name: o.name, system: o.system)
        config.memoryMiB = o.memoryMiB
        config.installMedia = o.disc.standardizedFileURL.path
        return try VMBundle.create(at: o.bundleURL ?? VMLibrary.bundleURL(named: o.name), config: config) { bundle, config in
            config.disks = [.init(path: try bundle.createMainDisk(sizeBytes: o.diskBytes, format: .raw))]
            try config.validate(bundle: bundle)
        }
    }
}
