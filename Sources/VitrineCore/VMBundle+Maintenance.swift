import Foundation

public extension VMBundle {
    /// Removes or trashes a stopped package while retaining its ownership lock. When removing, moving
    /// it out of the library first prevents later find/start operations from opening the package being deleted.
    /// acquireRunLock also rejects a contender that opened the old lock inode before this move.
    /// Trashing keeps the package's name, so it can be found in the Trash and put back; the move
    /// to the Trash is itself what takes it out of the library. A VM that was moved to another folder is
    /// forgotten too; put back, it is there again, and in the library once it is dragged into the library's folder.
    /// Returns where it went.
    @discardableResult
    func deleteSafely(trash: Bool = false, check: () throws -> Void = {}) throws -> URL? {
        try withExclusiveLock {
            try check()
            let fm = FileManager.default
            // Of a VM that was moved out of the library. They go last: until then the VM is there, or known to be missing.
            let pointers = VMLibrary.pointers(to: url).filter { [id = storedID] in id == nil || $0.location.vmID == id }.map(\.url)
            func removePointers() { for pointer in pointers { try? VMLibrary.removePointer(pointer) } }
            if trash { // its network's keys stay, as it can be put back
                let trashed = try trashWhileLocked()
                removePointers()
                return trashed
            }
            let id = try? loadConfig().id
            let retired = url.deletingLastPathComponent().appendingPathComponent(".vitrine-delete-\(UUID().uuidString)")
            try fm.moveItem(at: url, to: retired)
            do {
                try fm.removeItemForcibly(at: retired)
                removePointers()
                // A copy made in the Finder has the same ID, and uses the same item.
                if let id, !VMLibrary.hasVM(withID: id) { GatewaySecrets.forget(id) }
            } catch {
                // Preserve the recoverable package if deletion fails. Never overwrite a new VM
                // that another creator has meanwhile installed under the old name.
                if !fm.fileExists(atPath: url.path) { try? fm.moveItem(at: retired, to: url) }
                throw error
            }
            return nil
        }
    }

    /// Moves the package to the Trash; the caller holds its lock.
    internal func trashWhileLocked() throws -> URL? {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }
}
