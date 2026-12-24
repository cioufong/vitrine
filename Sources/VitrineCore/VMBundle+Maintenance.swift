import Foundation

public extension VMBundle {
    /// Removes or trashes a stopped package while retaining its ownership lock. When removing, moving
    /// it out of the library first prevents later find/start operations from opening the package being deleted.
    /// acquireRunLock also rejects a contender that opened the old lock inode before this move.
    /// Trashing keeps the package's name, so it can be found in the Trash and put back; the move
    /// to the Trash is itself what takes it out of the library. Returns where it went.
    @discardableResult
    func deleteSafely(trash: Bool = false, check: () throws -> Void = {}) throws -> URL? {
        try withExclusiveLock {
            try check()
            let fm = FileManager.default
            if trash { return try trashWhileLocked() } // its network's keys stay, as it can be put back
            let id = try? loadConfig().id
            let retired = url.deletingLastPathComponent().appendingPathComponent(".vitrine-delete-\(UUID().uuidString)")
            try fm.moveItem(at: url, to: retired)
            do {
                try fm.removeItemForcibly(at: retired)
                // A copy made in the Finder has the same ID, and uses the same item.
                if let id, !VMLibrary.list().contains(where: { (try? $0.loadConfig().id) == id }) { GatewaySecrets.forget(id) }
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
