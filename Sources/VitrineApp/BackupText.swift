import Foundation
import VitrineCore

/// What the export and import sheets say about backups, in the app's language: the engine words its errors and
/// notes in English. No `default` in here: a new note or error must not go unmentioned.
enum BackupText {
    // MARK: Errors

    /// `error` in words. Only `BackupError`s, those a user is likely to meet, are translated.
    static func message(for error: Error, bundle: Bundle = .main) -> String {
        (error as? OldMacSuspended).map { OldMacText.suspended($0.system, bundle: bundle) }
            ?? (error as? BackupError).map { message(for: $0, bundle: bundle) }
            ?? ImportIssueText.sentence(VMBackup.printable(error.localizedDescription, 2000, lines: true))
    }

    static func message(for error: BackupError, bundle: Bundle = .main) -> String {
        switch error {
        case .notABackup:
            return String(localized: "This file is not a Vitrine backup.", bundle: bundle)
        case .needsPassword:
            return String(localized: "This backup is protected with a password.", bundle: bundle)
        case .wrongPasswordOrDamaged:
            return String(localized: "The password is wrong, or the backup is damaged.", bundle: bundle)
        case .damaged(let reason):
            // The reason comes in English.
            return String(localized: "The backup is damaged.", bundle: bundle)
                + (reason.isEmpty ? "" : "\n" + ImportIssueText.sentence(VMBackup.printable(reason, 500)))
        case .newerVersion:
            return String(localized: "This backup was made by a newer version of Vitrine. Update Vitrine to restore it.", bundle: bundle)
        case .passwordTooShort:
            return String(localized: "The password must have at least \(BackupArchive.minimumPasswordLength) characters.", bundle: bundle)
        case .noSpace(let needed):
            return String(localized: "Not enough free disk space: \(formatBytes(needed)) needed.", bundle: bundle)
        case .exists(let path):
            return String(localized: "“\((path as NSString).lastPathComponent)” already exists, and Vitrine never replaces a file. Choose another name.", bundle: bundle)
        case .inUse:
            return String(localized: "The virtual machine is running or busy. Shut it down before exporting it.", bundle: bundle)
        case .suspended:
            return String(localized: "The virtual machine is suspended. Resume it and shut it down, or discard its suspended state, before exporting it.", bundle: bundle)
        case .tooBigForDisk:
            return String(localized: "The format of this disk can't hold files over 4 GB. Choose a disk formatted as APFS or ExFAT.", bundle: bundle)
        case .noPermission(let folder):
            return String(localized: "You have no permission to save files in “\((folder as NSString).lastPathComponent)”. Choose another folder.", bundle: bundle)
        case .readOnlyDisk(let folder):
            return String(localized: "“\((folder as NSString).lastPathComponent)” is on a disk that can only be read. Choose another folder.", bundle: bundle)
        case .diskTooLarge(let name, let size):
            return String(localized: "“\(VMBackup.printable(name, 100))” has a size of \(formatBytes(min(size, UInt64(Int64.max)))), but files and disks in a backup can have \(formatBytes(BackupArchive.maximumFileSize)) at most.", bundle: bundle)
        case .diskSizeUnknown(let name):
            return String(localized: "macOS can't read the size of the disk image “\(VMBackup.printable(name, 100))”, so the virtual machine can't be exported. Try again. If that doesn't help, start the virtual machine to see whether its disk still works, and install the updates for macOS.", bundle: bundle)
        }
    }

    // MARK: Contents

    /// What anyone can read in a backup without a password.
    static func label(for part: VMBackup.Readable, bundle: Bundle = .main) -> String {
        switch part {
        case .disks: return String(localized: "Everything on the virtual machine's disks", bundle: bundle)
        case .guestPassword: return String(localized: "The password of the guest's account", bundle: bundle)
        case .sharedFolders: return String(localized: "The names and locations of the shared folders", bundle: bundle)
        case .outsideFiles: return String(localized: "The names and locations of files used outside the virtual machine's package", bundle: bundle)
        }
    }

    /// Before a restore. The backup's description doesn't say whether the clipboard is shared or 3D is on.
    static func reviewWarning(bundle: Bundle = .main) -> String {
        String(localized: "A restored virtual machine runs whatever is in the backup, so be careful with one from someone else. What it had on stays on: with clipboard sharing, its guest can read what you copy on this Mac until you turn off “Share clipboard” under Configuration ▸ Options; with 3D acceleration, it can reach more of this Mac's graphics software until you turn off “3D acceleration” under Configuration ▸ Hardware ▸ Graphics.", bundle: bundle)
    }

    // MARK: After a restore

    /// Everything the user should know about a restored VM, and what to do about it.
    static func notes(for restored: VMBackup.Restored, bundle: Bundle = .main) -> [String] {
        var out = restored.notes.flatMap { lines(for: $0, vm: restored.bundle.name, bundle: bundle) }
        let config = try? restored.bundle.loadConfig()
        if config?.forRun.features.clipboard == true { out.append(clipboardNote(bundle: bundle)) }
        if config?.display.acceleration3D == true { out.append(acceleration3DNote(bundle: bundle)) }
        return out
    }

    static func clipboardNote(bundle: Bundle = .main) -> String {
        String(localized: "Clipboard sharing is on: while the VM's window is in front, its guest can read what you copy on this Mac. If the backup comes from someone else, you can turn off “Share clipboard” under Configuration ▸ Options.", bundle: bundle)
    }

    static func acceleration3DNote(bundle: Bundle = .main) -> String {
        String(localized: "3D acceleration is on: it gives the guest access to more of this Mac's graphics software. If the backup comes from someone else, you can turn off “3D acceleration” under Configuration ▸ Hardware ▸ Graphics.", bundle: bundle)
    }

    static func lines(for note: VMBackup.Note, vm: String, bundle: Bundle = .main) -> [String] {
        switch note {
        case .newIdentity:
            return [String(localized: "The VM got a new identity (ID, MAC address and machine identifier), because the library still has the original, or a VM whose settings can't be read and which may be the original. The guest may take this for a different computer. If its network settings name the old MAC address, it may have no network until you change them there. A restored VM keeps the old identity only when no other VM in the library may have it.", bundle: bundle)]
        case .sharesLeftOut(let names):
            return [String(localized: "Shared folders were left out: \(list(names)). Add the ones you want under Configuration ▸ Options.", bundle: bundle)]
        case .externalFilesLeftOut(let paths):
            return [String(localized: "Disks and discs outside the VM's package aren't in the backup and were left out: \(list(paths)). If you have such a file, start the VM and choose “Attach Disk Image as USB Drive…” in the Devices menu.", bundle: bundle)]
        case .networkReplaced(let old, let name, let new):
            return [networkReplaced(old, name, new, bundle)]
        case .portForwardsKept(let forwards):
            return [String(localized: "Programs on this Mac reach the guest through port forwards: \(list(forwards)). Remove the ones you don't want under Configuration ▸ Hardware ▸ Network.", bundle: bundle)]
        case .portForwardsLeftOut(let forwards):
            return [String(localized: "Port forwards were left out because they were open to more than this Mac, or need a network the VM no longer has: \(list(forwards)). Add the ones you want under Configuration ▸ Hardware ▸ Network.", bundle: bundle)]
        case .turnedOff(let features):
            return features.map { turnedOff($0, vm: vm, bundle) }
        case .cpusReduced(let from, let to):
            return [String(localized: "Reduced the processors from \(from) to \(to), the number this Mac has. You can change it under Configuration ▸ Hardware ▸ CPU & Memory.", bundle: bundle)]
        case .memoryReduced(let from, let to):
            return [String(localized: "Reduced the memory from \(ImportIssueText.memoryLabel(from, bundle: bundle)) to \(ImportIssueText.memoryLabel(to, bundle: bundle)), the amount this Mac has. Give the VM less under Configuration ▸ Hardware ▸ CPU & Memory, so that some is left for macOS.", bundle: bundle)]
        case .notProtected:
            return [String(localized: "You gave a password, but the backup isn't protected with one: anyone could have read or changed it. Only start the VM if you trust where the file comes from.", bundle: bundle)]
        }
    }

    private static func networkReplaced(_ old: VMBackup.Note.NetworkMode, _ name: String, _ new: VMBackup.Note.NetworkMode, _ bundle: Bundle) -> String {
        switch (old, new) {
        case (.network, .nat):
            return String(localized: "The VM was on the network “\(name)” and now uses the shared network (NAT). You can change it under Configuration ▸ Hardware ▸ Network.", bundle: bundle)
        case (.network, .none):
            return String(localized: "The VM was on the network “\(name)” and now has no network, because the old one had no internet access or that isn't known. Choose a network under Configuration ▸ Hardware ▸ Network.", bundle: bundle)
        case (.bridged, .nat):
            return String(localized: "The VM was bridged to “\(name)” and now uses the shared network (NAT). You can change it under Configuration ▸ Hardware ▸ Network.", bundle: bundle)
        // A restore makes none of these.
        case (.nat, _), (.hostOnly, _), (.none, _), (.gateway, _), (_, .gateway), (.bridged, .none), (_, .hostOnly), (_, .network), (_, .bridged):
            return String(localized: "The VM has another network now. You can change it under Configuration ▸ Hardware ▸ Network.", bundle: bundle)
        }
    }

    private static func turnedOff(_ feature: VMBackup.Note.Feature, vm: String, _ bundle: Bundle) -> String {
        switch feature {
        case .microphone:
            return String(localized: "The microphone was turned off. You can turn it on again under Configuration ▸ Hardware ▸ Sound & Camera.", bundle: bundle)
        case .startWithVitrine:
            return String(localized: "The VM no longer starts by itself. You can turn on “Start when Vitrine opens” again under Configuration ▸ Options.", bundle: bundle)
        case .connectNewUSBDevices:
            return String(localized: "New USB devices no longer go to the VM by themselves: Vitrine asks first. You can change that under Configuration ▸ Hardware ▸ USB & Bluetooth.", bundle: bundle)
        case .gdbPort:
            return String(localized: "The GDB port was turned off. You can turn it on again in Terminal: vitrinectl set \(vm) --gdb <PORT>", bundle: bundle)
        }
    }

    private static func list(_ forwards: [VMConfig.PortForward]) -> String {
        list(forwards.map { "\($0.proto.rawValue.uppercased()) \($0.hostAddress):\($0.hostPort) → \($0.guestPort)" })
    }

    /// A stranger's backup can have thousands.
    private static func list(_ items: [String]) -> String {
        items.prefix(20).joined(separator: ", ") + (items.count > 20 ? ", …" : "")
    }
}
