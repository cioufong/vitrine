import Foundation
import Darwin

/// Full Disk Access lets commands and file copies for the host reach protected folders
/// (Desktop, Documents, Downloads, other apps' data) without a prompt. There is no API to ask
/// for it or to read it: the agent probes a file only it unlocks, and the user switches it on in
/// System Settings.
enum FullDiskAccess {
    static var isGranted: Bool {
        let tcc = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        let fd = open(tcc, O_RDONLY)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }
}
