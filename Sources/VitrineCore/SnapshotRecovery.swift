import Foundation

/// Finishes a snapshot restore that was cut short (the process killed, power lost).
///
/// A restore works in `.restore-<uuid>` inside the bundle: `new/` holds the snapshot's files until
/// they are moved into place, `old/` the VM's own files moved aside. Before the first move it writes
/// a plan there, and once every file is in place it renames the workspace to `.discarded-restore-<uuid>`.
/// So a `.restore-` workspace always means an unfinished restore, and it is undone: the VM's own
/// files go back. Everything is checked before anything moves; if a file isn't what the plan says,
/// nothing is touched and the VM stays blocked until someone sorts it out.
enum SnapshotRecovery {
    static let workPrefix = ".restore-"
    static let discardedPrefix = ".discarded-restore-"
    static let planName = "plan.json"

    /// What a file was when staged, to recognise it once moved into place. No device number: it can
    /// change with a reboot.
    struct Stamp: Codable, Equatable {
        var inode: UInt64
        var size: Int64
        var modifiedSeconds: Int
        var modifiedNanoseconds: Int

        static func read(_ url: URL) throws -> Stamp? {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw VitrineError.io("cannot inspect \(url.path): \(String(cString: strerror(errno)))")
            }
            return Stamp(inode: UInt64(info.st_ino), size: info.st_size,
                         modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec)
        }
    }

    struct Plan: Codable {
        /// The VM's files being moved aside, relative to the bundle.
        var originals: [String]
        /// The snapshot's files being moved into place.
        var installed: [String: Stamp]

        /// Whole and on the disk itself once this returns, or not there at all.
        func write(in work: URL) throws {
            let partial = work.appendingPathComponent(planName + ".new")
            try JSONEncoder().encode(self).write(to: partial)
            let file = try FileHandle(forWritingTo: partial)
            defer { try? file.close() }
            // fsync alone may leave it in the drive's cache, behind the moves that follow.
            if fcntl(file.fileDescriptor, F_FULLFSYNC) != 0 { try file.synchronize() }
            guard rename(partial.path, work.appendingPathComponent(planName).path) == 0 else {
                throw VitrineError.io("cannot write \(partial.path): \(String(cString: strerror(errno)))")
            }
        }
    }

    static func workspaces(in bundle: VMBundle, fileManager fm: FileManager = .default) throws -> [URL] {
        try fm.contentsOfDirectory(at: bundle.url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(workPrefix) }
    }

    /// Takes a finished (or undone) workspace out of the way, then deletes it. The rename is what
    /// counts: a deletion cut short is picked up by the next `run`.
    static func discard(_ work: URL, fileManager fm: FileManager) throws {
        let discarded = work.deletingLastPathComponent().appendingPathComponent(discardedPrefix + UUID().uuidString)
        try fm.moveItem(at: work, to: discarded)
        try? fm.removeItemForcibly(at: discarded)
    }

    /// Undoes every unfinished restore in `bundle`, whose lock the caller holds. Throws, having
    /// moved nothing of that restore, when one can't be undone safely.
    static func run(in bundle: VMBundle, fileManager fm: FileManager = .default) throws {
        for item in try fm.contentsOfDirectory(at: bundle.url, includingPropertiesForKeys: nil)
        where item.lastPathComponent.hasPrefix(discardedPrefix) {
            try? fm.removeItemForcibly(at: item)
        }
        for work in try workspaces(in: bundle, fileManager: fm) { try undo(work, in: bundle, fileManager: fm) }
    }

    private static func undo(_ work: URL, in bundle: VMBundle, fileManager fm: FileManager) throws {
        let name = work.lastPathComponent
        let old = work.appendingPathComponent("old"), new = work.appendingPathComponent("new")
        for part in [name, "\(name)/old", "\(name)/new", "\(name)/\(planName)"] {
            try SnapshotStore.validatePath(part, in: bundle.url)
        }
        guard let data = try? Data(contentsOf: work.appendingPathComponent(planName)),
              let plan = try? JSONDecoder().decode(Plan.self, from: data) else {
            // Cut short before the first move, unless originals say otherwise (an older Vitrine wrote
            // no plan). The VM's config.json always moves aside before anything is put in place.
            guard try files(in: old, fm).isEmpty else {
                throw VitrineError.io("the restore at \(work.path) has no readable plan to undo it by")
            }
            return try discard(work, fileManager: fm)
        }
        let originals = Set(plan.originals)

        var toWithdraw: [String] = [], toReturn: [String] = []
        for file in originals.union(plan.installed.keys).sorted() {
            guard SnapshotStore.isRestorable(file) else { throw VitrineError.io("unexpected \(file) in the plan at \(work.path)") }
            for path in [file, "\(name)/old/\(file)", "\(name)/new/\(file)"] {
                try SnapshotStore.validatePath(path, in: bundle.url, recursive: true)
            }
            let target = bundle.resolve(file)
            let current = try Stamp.read(target)
            let isInstalled = current != nil && current == plan.installed[file]
            let isAside = try Stamp.read(old.appendingPathComponent(file)) != nil
            // In place now: our copy (to withdraw), nothing, or an original that never left or is back.
            let expected = isInstalled || (originals.contains(file) && !isAside ? current != nil : current == nil)
            guard expected, !(isInstalled && originals.contains(file) && !isAside) else {
                throw VitrineError.io("\(target.path) is not as the interrupted restore left it")
            }
            if isInstalled { toWithdraw.append(file) }
            if isAside {
                guard originals.contains(file) else { throw VitrineError.io("unexpected \(file) in \(old.path)") }
                toReturn.append(file)
            }
        }
        // An original the plan doesn't mention would be deleted with the workspace.
        if let extra = try files(in: old, fm).first(where: { f in !originals.contains { f == $0 || f.hasPrefix($0 + "/") } }) {
            throw VitrineError.io("unexpected \(extra) in \(old.path)")
        }
        for file in toWithdraw {
            let staged = new.appendingPathComponent(file)
            try fm.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: bundle.resolve(file), to: staged)
        }
        for file in toReturn {
            let target = bundle.resolve(file)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: old.appendingPathComponent(file), to: target)
        }
        try discard(work, fileManager: fm)
        bundle.appendToLog("a snapshot restore had been interrupted; put the VM's files back as they were before it")
    }

    /// Everything but folders below `dir`, relative to it.
    private static func files(in dir: URL, _ fm: FileManager) throws -> [String] {
        guard fm.fileExists(atPath: dir.path) else { return [] }
        return try fm.subpathsOfDirectory(atPath: dir.path).filter {
            try fm.attributesOfItem(atPath: dir.appendingPathComponent($0).path)[.type] as? FileAttributeType != .typeDirectory
        }
    }
}
