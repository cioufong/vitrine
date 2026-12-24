import Foundation
import VitrineCore

/// Moves a Linux VM from Virtualization.framework to QEMU, in place, behind a snapshot that brings it back
/// (docs/superpowers/specs/2026-12-24-linux-to-qemu-design.md).
public enum LinuxToQEMU {
    public static let snapshotName = "Before moving to QEMU"

    public struct Result: Sendable {
        public var snapshot: Snapshot
        public var notes: [VMConfig.QEMUConversionNote]
    }

    /// Blocks; minutes for a large sparse (ASIF) disk. `progress` is only called for those, and only their
    /// copying can be cancelled. Then nothing has changed.
    public static func convert(_ bundle: VMBundle, cancellation: BackupCancellation = .init(), progress: (Double) -> Void = { _ in }) throws -> Result {
        _ = try QEMUEnvironment.detect() // or the VM couldn't start any more
        return try convert(bundle, freeSpace: DiskImage.freeSpace) { try cancellation.check(); progress($0) }
    }

    static func convert(_ bundle: VMBundle, freeSpace: (URL) -> UInt64?, progress: (Double) throws -> Void) throws -> Result {
        try bundle.withExclusiveLock {
            let before = try bundle.loadConfig()
            if let refusal = before.qemuConversionRefusal { throw VitrineError.invalidConfig(refusal) }
            try checkState(of: bundle)
            var after = before
            try after.convertToQEMU()
            try after.validate(bundle: bundle)
            try checkKernel(after, in: bundle)

            let sparse = after.disks.map(\.path).filter { DiskImage.format(of: bundle.resolve($0)) == .asif }
            // Only the VM's own files are replaced; the others, also behind a symlink, are the user's.
            if let outside = sparse.first(where: { !SnapshotStore.isInBundle($0, bundle) }) {
                throw VitrineError.unsupported("QEMU can't read \(outside), which isn't in the VM's folder: it has Apple's sparse image format (ASIF). Take that disk out of `disks` in the VM's config.json first")
            }
            let names = Set(after.disks.map { $0.path.lowercased() })
            for disk in sparse {
                for suffix in [DiskImage.unfinishedCopySuffix, DiskImage.attachedCloneSuffix] where names.contains("\(disk).\(suffix)".lowercased()) {
                    throw VitrineError.unsupported("the disk \(disk).\(suffix) has the name of a file the move needs; rename it first")
                }
            }
            let needed = sparse.reduce(UInt64(1) << 30) { $0 + DiskImage.allocatedSize(of: bundle.resolve($1)) }
            if !sparse.isEmpty, let free = freeSpace(bundle.url), free < needed {
                throw VitrineError.io("QEMU needs the disk of \(bundle.name) in another format, which takes up to \(formatBytes(needed)); only \(formatBytes(free)) is free")
            }

            let store = SnapshotStore(bundle: bundle, lockHeldByCaller: true)
            let snapshot = try store.create(name: snapshotName)
            do {
                guard Set(sparse).isSubset(of: snapshot.files) else { throw VitrineError.io("the snapshot of \(bundle.name) lacks a disk") }
                try replaceWithRaw(sparse.map(bundle.resolve), progress: progress)
                try writeBootEntries(bundle)
                try bundle.updateConfig { config in
                    // Settings can change without the VM's lock.
                    try config.convertToQEMU()
                    try config.validate(bundle: bundle)
                }
            } catch {
                try? store.delete(snapshot.id)
                throw error
            }
            return Result(snapshot: snapshot, notes: before.qemuConversionNotes)
        }
    }

    private static func checkState(of bundle: VMBundle) throws {
        if bundle.hasSavedState { throw VitrineError.invalidConfig("shut \(bundle.name) down (not suspend) before moving it to QEMU") }
        if bundle.isInstalling { throw VitrineError.invalidConfig("\(bundle.name) was never finished being created, so it can't be moved to QEMU") }
        // The next start would discard the move with that run's changes.
        if DisposableSession(bundle: bundle).baselineSnapshotID != nil {
            throw VitrineError.invalidConfig("the last disposable run of \(bundle.name) was cut short and its changes aren't discarded yet; start the VM and shut it down once before moving it to QEMU")
        }
    }

    /// QEMU gives the kernel to its UEFI firmware, which only starts EFI programs. Virtualization.framework
    /// VMs may have a compressed one, which Vitrine unpacks for them.
    private static func checkKernel(_ config: VMConfig, in bundle: VMBundle) throws {
        guard case .kernel(let kernel, _, _)? = config.boot else { return }
        let file = try FileHandle(forReadingFrom: bundle.resolve(kernel))
        defer { try? file.close() }
        guard try file.read(upToCount: 2) == Data("MZ".utf8) else {
            throw VitrineError.unsupported("QEMU can't start the kernel \(kernel): it needs an uncompressed one with an EFI stub")
        }
    }

    /// The raw copy takes the name of the old image: Virtualization.framework tells them apart by content,
    /// so the VM still starts if the rest doesn't happen, and going back to the snapshot leaves no file behind.
    /// No image is replaced before all are copied.
    private static func replaceWithRaw(_ disks: [URL], progress: (Double) throws -> Void) throws {
        let copies = disks.map { $0.appendingPathExtension(DiskImage.unfinishedCopySuffix) }
        defer { for copy in copies { unlink(copy.path) } } // those not in place yet
        for (i, disk) in disks.enumerated() {
            try DiskImage.copyASIFToRaw(disk, to: copies[i]) { try progress((Double(i) + $0) / Double(disks.count)) }
        }
        for (disk, copy) in zip(disks, copies) {
            guard rename(copy.path, disk.path) == 0 else { throw VitrineError.io("could not replace \(disk.lastPathComponent)") }
        }
    }

    /// QEMU's UEFI variables, with the boot entries the guest's systems made. Without any the firmware
    /// starts the loader at the fallback path.
    private static func writeBootEntries(_ bundle: VMBundle) throws {
        let old = (try? Data(contentsOf: bundle.nvramURL)) ?? Data()
        let fresh = bundle.url.appendingPathComponent("efivars.fd.new")
        try? FileManager.default.removeItem(at: fresh)
        try EFIBootEntries.writeArmStore(EFIBootEntries.portable(EFIBootEntries.variables(in: old)), to: fresh)
        guard rename(fresh.path, bundle.efiVarsURL.path) == 0 else { throw VitrineError.io("could not replace the UEFI variable store") }
    }
}
