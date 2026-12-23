import Foundation
import VitrineCore

/// What a file or folder handed to Vitrine for import is, and so which importer takes it: the same
/// dispatch as `vitrinectl import` (backups first, then whole VMs, then UTM bundles, then single disk images).
public enum ImportSource: Equatable, Sendable {
    /// An OVA/OVF package or a VMware, Parallels or VirtualBox VM (`WholeVMImporter`).
    case wholeVM(ImportPlan.SourceFormat)
    /// A UTM virtual machine bundle (`UTMImporter`).
    case utm
    /// A single disk image (`VMImporter.importDisk`).
    case diskImage
    /// A VM exported by Vitrine (`VMBackup.restore`).
    case backup

    /// Extensions of whole-VM sources (files and bundle folders) that `WholeVMImporter` reads.
    public static let wholeVMExtensions = ["ova", "ovf", "vmx", "vmwarevm", "pvm", "vbox"]
    /// Disk image files `VMImporter.importDisk` converts with qemu-img.
    public static let diskImageExtensions = ["qcow2", "qcow", "vmdk", "vhd", "vhdx", "vdi", "img", "raw"]
    /// Every extension of the other tools' files, which an open panel should offer besides backups (folders are offered as well: a .pvm or
    /// .vmwarevm is a plain folder when Parallels or VMware isn't installed).
    public static let allExtensions = wholeVMExtensions + ["utm"] + diskImageExtensions

    /// The kind of `url`, or nil when it is none Vitrine imports (a plain folder without a VM in it,
    /// an ISO, …). Throws when it looks like a VM that can't be read as one (a folder with two .vmx
    /// files, a .vmwarevm without one) or doesn't exist.
    public static func classify(_ url: URL) throws -> ImportSource? {
        if isBackup(url) {
            guard FileManager.default.fileExists(atPath: url.path) else { throw VitrineError.fileNotFound(url.path) }
            return .backup
        }
        if let format = try WholeVMImporter.detectFormat(url) { return .wholeVM(format) }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw VitrineError.fileNotFound(url.path)
        }
        let ext = url.pathExtension.lowercased()
        if isDir.boolValue { return ext == "utm" ? .utm : nil }
        return diskImageExtensions.contains(ext) ? .diskImage : nil
    }

    /// Whether `url` is to be restored as a backup: by its extension, or by its contents for a file that no
    /// other importer knows by its extension. No disk image starts as an Apple Archive does.
    public static func isBackup(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == VMBackup.pathExtension { return true }
        if allExtensions.contains(ext) { return false }
        do { _ = try BackupArchive.readManifest(url, password: nil) } catch BackupError.needsPassword, BackupError.newerVersion { return true } catch { return false }
        return true
    }

    /// Whether an open panel should let the user pick `url`: a source of a known kind, or a folder
    /// (to look inside, or to import when it holds a VM).
    public static func isSelectable(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        return isDir.boolValue || (allExtensions + [VMBackup.pathExtension]).contains(url.pathExtension.lowercased())
    }

    /// The name a disk image import suggests: its file name made into a valid VM name.
    public static func suggestedName(for url: URL) -> String {
        VMImportName.sanitize(url.deletingPathExtension().lastPathComponent)
    }
}
