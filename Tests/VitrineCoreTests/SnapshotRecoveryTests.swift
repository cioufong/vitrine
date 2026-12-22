import XCTest
@testable import VitrineCore

/// A restore cut short (the process killed, power lost) must not leave the VM unstartable or half
/// reverted: the next lock puts the original files back, or finishes the clean-up.
final class SnapshotRecoveryTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("snapshot-recovery-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    /// A VM whose snapshot has saved RAM and a nested disk the VM no longer has, and that has gained
    /// firmware state the snapshot lacks: every kind of move a restore makes.
    private func makeCase(_ name: String) throws -> (VMBundle, Snapshot) {
        var config = VMConfig(name: "vm")
        config.disks = [.init(path: "disk.img"), .init(path: "sub/data.img")]
        let bundle = try VMBundle.create(at: root.appendingPathComponent("\(name).vitrinevm"), config: config)
        try fm.createDirectory(at: bundle.resolve("sub"), withIntermediateDirectories: true)
        for f in ["disk.img", "sub/data.img"] { try Data("snap \(f)".utf8).write(to: bundle.resolve(f)) }
        try Data("snap ram".utf8).write(to: bundle.savedStateURL)
        let snapshot = try SnapshotStore(bundle: bundle).create(name: "s")
        try fm.removeItem(at: bundle.savedStateURL)
        for f in ["disk.img", "sub/data.img", "efivars.fd"] { try Data("now \(f)".utf8).write(to: bundle.resolve(f)) }
        try fm.createDirectory(at: bundle.resolve("tpm"), withIntermediateDirectories: true)
        try Data("now tpm".utf8).write(to: bundle.resolve("tpm/state"))
        return (bundle, snapshot)
    }

    /// Every file of the VM itself: path → contents (not the snapshots, lock and log).
    private func contents(_ bundle: VMBundle) throws -> [String: Data] {
        var out: [String: Data] = [:]
        for case let rel as String in try XCTUnwrap(fm.enumerator(atPath: bundle.url.path)) {
            var dir: ObjCBool = false
            guard !rel.hasPrefix("snapshots"), rel != bundle.lockURL.lastPathComponent, rel != bundle.logURL.lastPathComponent,
                  fm.fileExists(atPath: bundle.resolve(rel).path, isDirectory: &dir), !dir.boolValue else { continue }
            out[rel] = try Data(contentsOf: bundle.resolve(rel))
        }
        return out
    }

    private func reverted(_ bundle: VMBundle, _ snapshot: Snapshot) throws -> [String: Data] {
        let dir = bundle.snapshotsDirectory.appendingPathComponent(snapshot.id.uuidString)
        return try Dictionary(uniqueKeysWithValues: snapshot.files.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0))) })
    }

    func testEveryInterruptionPointRecovers() throws {
        var completed = false, interruptions = 0
        for n in 0..<40 where !completed {
            let (bundle, snapshot) = try makeCase("n\(n)")
            let before = try contents(bundle)
            let store = SnapshotStore(bundle: bundle, fileManagerFactory: { DyingFileManager(after: n) })
            do {
                try store.restore(snapshot.id)
                completed = true
            } catch {
                interruptions += 1
            }
            for role: VMBundle.LockRole in [.app, .operation] {
                XCTAssertNoThrow(try bundle.acquireRunLock(role: role), "after \(n) moves")
                bundle.releaseRunLock()
            }
            XCTAssertEqual(try contents(bundle), completed ? try reverted(bundle, snapshot) : before, "after \(n) moves")
        }
        XCTAssertTrue(completed)
        XCTAssertGreaterThan(interruptions, 8) // 5 files aside, 4 in place
    }

    /// The recovery itself can be cut short too.
    func testAnInterruptedRecoveryIsPickedUpAgain() throws {
        for restoreMoves in [3, 5, 7, 9] {
            for recoveryMoves in 0..<12 {
                let (bundle, snapshot) = try makeCase("r\(restoreMoves)-\(recoveryMoves)")
                let before = try contents(bundle)
                XCTAssertThrowsError(try SnapshotStore(bundle: bundle, fileManagerFactory: { DyingFileManager(after: restoreMoves) }).restore(snapshot.id))
                try? SnapshotRecovery.run(in: bundle, fileManager: DyingFileManager(after: recoveryMoves))
                try bundle.acquireRunLock(role: .cli)
                bundle.releaseRunLock()
                XCTAssertEqual(try contents(bundle), before, "\(restoreMoves), \(recoveryMoves)")
            }
        }
    }

    /// Killed while the snapshot was still being copied: nothing of the VM had moved.
    func testAWorkspaceWithoutOriginalsIsDiscarded() throws {
        let (bundle, snapshot) = try makeCase("early")
        let before = try contents(bundle)
        let work = bundle.url.appendingPathComponent(".restore-\(UUID().uuidString)")
        try fm.createDirectory(at: work.appendingPathComponent("old"), withIntermediateDirectories: true)
        try fm.createDirectory(at: work.appendingPathComponent("new"), withIntermediateDirectories: true)
        try Data("part".utf8).write(to: work.appendingPathComponent("new/disk.img"))
        XCTAssertNoThrow(try SnapshotStore(bundle: bundle).restore(snapshot.id))
        XCTAssertFalse(fm.fileExists(atPath: work.path))
        XCTAssertNotEqual(try contents(bundle), before)
    }

    /// Killed while writing the plan: nothing had moved yet either.
    func testAHalfWrittenPlanIsDiscarded() throws {
        for (i, data) in [Data(), Data(#"{"originals":["disk"#.utf8)].enumerated() {
            let (bundle, _) = try makeCase("plan\(i)")
            let before = try contents(bundle)
            let work = bundle.url.appendingPathComponent(".restore-\(UUID().uuidString)")
            try fm.createDirectory(at: work.appendingPathComponent("old"), withIntermediateDirectories: true)
            try data.write(to: work.appendingPathComponent(SnapshotRecovery.planName))
            XCTAssertNoThrow(try bundle.acquireRunLock(role: .cli))
            bundle.releaseRunLock()
            XCTAssertEqual(try contents(bundle), before)
        }
    }

    /// With originals moved aside, an unreadable plan is left for someone to sort out.
    func testAnUnreadablePlanWithOriginalsIsRefused() throws {
        let (bundle, _) = try makeCase("lost")
        let old = bundle.url.appendingPathComponent(".restore-x/old")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try fm.moveItem(at: bundle.resolve("disk.img"), to: old.appendingPathComponent("disk.img"))
        try Data().write(to: bundle.url.appendingPathComponent(".restore-x/\(SnapshotRecovery.planName)"))
        XCTAssertThrowsError(try bundle.acquireRunLock(role: .cli))
        XCTAssertTrue(fm.fileExists(atPath: old.appendingPathComponent("disk.img").path))
    }

    /// Only files a restore moves may be named: withdrawing the lock file would let a second
    /// process take the same VM.
    func testAPlanCannotNameTheLockFile() throws {
        let (bundle, _) = try makeCase("lockfile")
        try bundle.acquireRunLock(role: .cli); bundle.releaseRunLock()
        let work = bundle.url.appendingPathComponent(".restore-x")
        try fm.createDirectory(at: work.appendingPathComponent("old"), withIntermediateDirectories: true)
        let before = try XCTUnwrap(SnapshotRecovery.Stamp.read(bundle.lockURL))
        try SnapshotRecovery.Plan(originals: [], installed: ["run.lock": before]).write(in: work)
        XCTAssertThrowsError(try SnapshotRecovery.run(in: bundle))
        XCTAssertEqual(try SnapshotRecovery.Stamp.read(bundle.lockURL), before)
    }

    /// An original the plan doesn't mention is never deleted with the workspace.
    func testAnOriginalMissingFromThePlanIsKept() throws {
        let (bundle, _) = try makeCase("extra")
        let work = bundle.url.appendingPathComponent(".restore-x"), extra = work.appendingPathComponent("old/other.img")
        try fm.createDirectory(at: extra.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("only copy".utf8).write(to: extra)
        try fm.moveItem(at: bundle.resolve("disk.img"), to: work.appendingPathComponent("old/disk.img"))
        try SnapshotRecovery.Plan(originals: ["disk.img"], installed: [:]).write(in: work)
        XCTAssertThrowsError(try bundle.acquireRunLock(role: .cli))
        XCTAssertTrue(fm.fileExists(atPath: extra.path))
        XCTAssertFalse(fm.fileExists(atPath: bundle.resolve("disk.img").path), "nothing may have moved")
    }

    /// A file changed since the interruption is someone's work: nothing is moved, starting is refused.
    func testAChangedFileStopsTheRecoveryBeforeAnythingMoves() throws {
        let (bundle, snapshot) = try makeCase("changed")
        XCTAssertThrowsError(try SnapshotStore(bundle: bundle, fileManagerFactory: { DyingFileManager(after: 7) }).restore(snapshot.id))
        try Data("edited".utf8).write(to: bundle.resolve("disk.img"), options: .atomic)
        let before = try contents(bundle)
        XCTAssertThrowsError(try bundle.acquireRunLock(role: .cli))
        XCTAssertThrowsError(try SnapshotStore(bundle: bundle).restore(snapshot.id))
        XCTAssertEqual(try contents(bundle), before)
    }

    /// The plan comes from the bundle, which may come from anyone: its paths can't leave the bundle.
    func testACraftedPlanCannotMoveFilesOutsideTheBundle() throws {
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        for path in ["../outside/target", "link/target"] {
            let (bundle, _) = try makeCase("crafted-\(path.hashValue)")
            try fm.createSymbolicLink(at: bundle.resolve("link"), withDestinationURL: outside)
            let work = bundle.url.appendingPathComponent(".restore-x"), old = work.appendingPathComponent("old")
            try fm.createDirectory(at: old.appendingPathComponent("link"), withIntermediateDirectories: true)
            try fm.createDirectory(at: work.appendingPathComponent("outside"), withIntermediateDirectories: true)
            try Data("evil".utf8).write(to: old.appendingPathComponent(path))
            try JSONEncoder().encode(SnapshotRecovery.Plan(originals: [path], installed: [:]))
                .write(to: work.appendingPathComponent(SnapshotRecovery.planName))
            XCTAssertThrowsError(try bundle.acquireRunLock(role: .cli), path)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [], path)
        }
    }
}

/// Fails every move once `after` have succeeded, rollback included, and deletes nothing from then on:
/// the disk is left as a process killed at that point would leave it.
private final class DyingFileManager: FileManager {
    private var left: Int
    private var dead = false
    init(after n: Int) { left = n; super.init() }

    override func moveItem(at source: URL, to destination: URL) throws {
        guard left > 0 else { dead = true; throw CocoaError(.fileWriteUnknown) }
        left -= 1
        try super.moveItem(at: source, to: destination)
    }

    override func removeItem(at url: URL) throws {
        if dead { throw CocoaError(.fileWriteUnknown) }
        try super.removeItem(at: url)
    }
}
