import Foundation
import XCTest
@testable import VitrineCore

final class BackupExportTests: XCTestCase {
    private var root: URL!
    private var library: URL!
    /// Where backups go.
    private var folder: URL!
    private let fm = FileManager.default
    private let password = "correct horse"

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-backup-export-\(UUID())")
        library = root.appendingPathComponent("library")
        folder = root.appendingPathComponent("backups")
        for url in [library!, folder!] { try fm.createDirectory(at: url, withIntermediateDirectories: true) }
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    // MARK: Helpers

    private func random(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
        return data
    }

    private func put(_ path: String, _ data: Data, in bundle: VMBundle) throws {
        let url = bundle.url.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private static let exported = ["aux-storage.bin", "config.json", "disk.img", "efivars.fd", "efivars.secureboot", "guest-account.secret",
                                   "hardware-model.bin", "machine-identifier.bin", "nvram.bin", "tpm/state/permall", "tpm/tpm2-00.permall"]

    /// A VM with every file that Vitrine puts in a package; the disk is sparse.
    private func makeVM(in library: URL? = nil, diskData: Int = 9 << 20) throws -> VMBundle {
        var config = VMConfig(name: "work")
        config.disks = [.init(path: "disk.img")]
        config.installedOS = "macOS 27.2"
        let bundle = try VMBundle.create(at: (library ?? self.library).appendingPathComponent("work.vitrinevm"), config: config)
        for path in Self.exported where path != "config.json" && path != "disk.img" { try put(path, random(500), in: bundle) }
        try put("disk.img", random(diskData), in: bundle)
        truncate(bundle.resolve("disk.img").path, off_t(diskData) + 64 << 20)
        for path in ["snapshots/\(UUID())/disk.img", "snapshots/\(UUID())/snapshot.json", "vitrine.log", "console.log", "qemu.log", "vitrinectl-run.log",
                     "agent.token", "thumbnail.png", "transfer/holiday.jpg", "cache/x", "ssh_known_hosts", "state.qemusave.partial", "usb-attachments.json"] {
            try put(path, random(100), in: bundle)
        }
        return bundle
    }

    /// Exports to `<name>` in the backup folder and returns the steps reported.
    @discardableResult
    private func export(_ bundle: VMBundle, to url: URL? = nil, password: String? = nil, library: URL? = nil,
                        cancellation: BackupCancellation = .init(), hooks: VMBackup.Hooks = .init(),
                        progress: (VMBackup.Progress) throws -> Void = { _ in }) throws -> [VMBackup.Progress] {
        var steps: [VMBackup.Progress] = []
        try VMBackup.export(bundle, to: url ?? backup, password: password, vitrineVersion: "0.5.0", library: library ?? self.library,
                            cancellation: cancellation, hooks: hooks) {
            steps.append($0)
            do { try progress($0) } catch { XCTFail("\(error)") }
        }
        return steps
    }

    private var backup: URL { folder.appendingPathComponent("work.vitrinebackup") }

    /// Unpacks a backup; returns its folder.
    private func unpack(_ url: URL? = nil, password: String? = nil) throws -> (manifest: BackupManifest, files: URL) {
        let target = root.appendingPathComponent("unpacked-\(UUID())")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        return (try BackupArchive.read(url ?? backup, password: password, into: target), target)
    }

    private func names(_ url: URL) throws -> [String] { try fm.contentsOfDirectory(atPath: url.path).sorted() }

    /// Nothing is left of an export, neither beside the destination nor in the library, and the VM is free.
    private func assertNothingLeft(_ bundle: VMBundle, in folder: URL? = nil, expected: [String] = [], _ message: String = "",
                                   file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try names(folder ?? self.folder), expected, message, file: file, line: line)
        XCTAssertEqual(try names(library), ["work.vitrinevm"], message, file: file, line: line)
        XCTAssertFalse(bundle.isLocked, message, file: file, line: line)
    }

    private func assertFails(_ bundle: VMBundle, _ words: String..., password: String? = nil, to url: URL? = nil,
                             hooks: VMBackup.Hooks = .init(), file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try export(bundle, to: url, password: password, hooks: hooks), file: file, line: line) {
            for word in words { XCTAssertTrue($0.localizedDescription.contains(word), "\(word): \($0.localizedDescription)", file: file, line: line) }
        }
    }

    /// Contents, sizes, modes and times of all files in the package but the lock.
    private func state(_ bundle: VMBundle) throws -> [String: String] {
        var state: [String: String] = [:]
        for case let path as String in try XCTUnwrap(fm.enumerator(atPath: bundle.url.path)) where path != "run.lock" {
            var info = stat()
            XCTAssertEqual(lstat(bundle.url.appendingPathComponent(path).path, &info), 0)
            let isFile = info.st_mode & S_IFMT == S_IFREG
            let contents = isFile ? try Data(contentsOf: bundle.url.appendingPathComponent(path)).hashValue : 0
            state[path] = "\(info.st_ino) \(info.st_size) \(info.st_mode) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(contents)"
        }
        return state
    }

    /// A small disk of its own, detached when the test ends.
    private func attachDisk(_ format: String, size: String) throws -> URL {
        let image = root.appendingPathComponent("\(UUID()).sparseimage"), mount = root.appendingPathComponent("disk-\(UUID())")
        guard try runTool("/usr/bin/hdiutil", ["create", "-quiet", "-type", "SPARSE", "-size", size, "-fs", format, "-volname", "VITRINETEST", image.path]) == 0,
              try runTool("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path]) == 0
        else { throw XCTSkip("can't make a disk image here") }
        addTeardownBlock { _ = try? runTool("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        return mount
    }

    // MARK: What is in it

    func testLeavesOutSnapshotsLogsAndToken() throws {
        let bundle = try makeVM()
        for password in [nil, password] {
            try? fm.removeItem(at: backup)
            let steps = try export(bundle, password: password)
            try assertNothingLeft(bundle, expected: ["work.vitrinebackup"])
            XCTAssertEqual(try fm.attributesOfItem(atPath: backup.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(try BackupArchive.isEncrypted(backup), password != nil)

            let (manifest, files) = try unpack(password: password)
            XCTAssertEqual(manifest.files.map(\.path).sorted(), Self.exported)
            for path in Self.exported {
                XCTAssertTrue(fm.contentsEqual(atPath: files.appendingPathComponent(path).path, andPath: bundle.resolve(path).path), path)
            }
            let config = try bundle.loadConfig()
            XCTAssertEqual(manifest.vmID, config.id)
            XCTAssertEqual([manifest.name, manifest.guestOS, manifest.architecture, manifest.backend, manifest.installedOS, manifest.vitrineVersion],
                           ["work", "macOS", "aarch64", "vz", "macOS 27.2", "0.5.0"])

            // Every stage from 0 to 1, forwards.
            var stages: [VMBackup.Progress.Stage] = []
            for step in steps where stages.last != step.stage { stages.append(step.stage) }
            XCTAssertEqual(stages, [.preparing, .writing, .checking])
            for stage in stages {
                let fractions = steps.filter { $0.stage == stage }.map(\.fraction)
                XCTAssertEqual(fractions, fractions.sorted())
                XCTAssertEqual([fractions.first, fractions.last], [0, 1])
            }
            XCTAssertGreaterThan(steps.count, 8)
        }
    }

    func testIncludesEveryReferencedFile() throws {
        let bundle = try makeVM()
        let outside = root.appendingPathComponent("installer.iso").path
        try Data("iso".utf8).write(to: URL(fileURLWithPath: outside))
        let clean = try bundle.loadConfig()
        let settings: [(String, (inout VMConfig, String) -> Void)] = [
            ("read-only disk", { $0.disks.append(.init(path: $1, readOnly: true)) }),
            ("installMedia", { $0.installMedia = $1 }),
            ("extraMedia", { $0.extraMedia = ["seed.iso", $1] }),
            ("driverMedia", { $0.driverMedia = $1 }),
            ("kernel", { $0.boot = .kernel(kernel: $1, initrd: nil, commandLine: "") }),
            ("initrd", { $0.boot = .kernel(kernel: "vmlinuz", initrd: $1, commandLine: "") }),
        ]
        func set(_ change: (inout VMConfig, String) -> Void, _ path: String) throws {
            var config = clean
            change(&config, path)
            try bundle.saveConfig(config)
        }
        for path in ["seed.iso", "vmlinuz"] { try put(path, random(300), in: bundle) }
        try fm.createSymbolicLink(at: bundle.resolve("link.bin"), withDestinationURL: URL(fileURLWithPath: outside))
        try fm.createDirectory(at: bundle.resolve("folder"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: bundle.resolve("linked"), withDestinationURL: root)

        for (name, change) in settings {
            try put("boot/file.bin", random(300), in: bundle)
            try set(change, "boot/file.bin")
            try? fm.removeItem(at: backup)
            try export(bundle)
            let (manifest, files) = try unpack()
            XCTAssertTrue(manifest.files.contains { $0.path == "boot/file.bin" }, name)
            XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent("boot/file.bin")), try Data(contentsOf: bundle.resolve("boot/file.bin")), name)

            // Files elsewhere stay out, there or not; the settings keep them as they are.
            for path in [outside, "/nowhere/x.iso", "../../installer.iso", "~/nowhere.iso"] {
                try set(change, path)
                try? fm.removeItem(at: backup)
                try export(bundle)
                let (manifest, files) = try unpack()
                XCTAssertFalse(manifest.files.contains { $0.path.contains("installer") || $0.path.contains("nowhere") }, name)
                XCTAssertEqual(try VMBundle(url: files).loadConfig(), try bundle.loadConfig(), name)
            }

            try fm.removeItem(at: backup)
            try fm.removeItem(at: bundle.resolve("boot"))
            for path in ["boot/file.bin", "link.bin", "linked/installer.iso", "folder", "snapshots/x.img", "state.usb", "run.lock",
                         "./seed.iso", "folder/../seed.iso", bundle.resolve("seed.iso").path] {
                try set(change, path)
                assertFails(bundle, path)
            }
            try assertNothingLeft(bundle, name)
        }

        // Writable disks have to be in the package, and there.
        for path in ["missing.img", "link.bin", outside, "../../installer.iso"] {
            try set({ $0.disks.append(.init(path: $1)) }, path)
            assertFails(bundle, path)
        }
        // A link among the files that aren't in the settings.
        try bundle.saveConfig(clean)
        try fm.removeItem(at: bundle.nvramURL)
        try fm.createSymbolicLink(at: bundle.nvramURL, withDestinationURL: URL(fileURLWithPath: outside))
        assertFails(bundle, "nvram.bin")
        try assertNothingLeft(bundle)
    }

    func testSourceUnchanged() throws {
        let bundle = try makeVM()
        let before = try state(bundle)
        try export(bundle)
        try fm.removeItem(at: backup)
        // Without clones.
        try export(bundle, hooks: .init(freeSpace: { [library] in $0 == library ? 0 : nil }))
        XCTAssertThrowsError(try export(bundle))
        XCTAssertEqual(try state(bundle), before)
    }

    /// A file locked in the Finder has a locked clone.
    func testLockedFiles() throws {
        let bundle = try makeVM()
        try put("seed.iso", random(300), in: bundle)
        var config = try bundle.loadConfig()
        config.extraMedia = ["seed.iso"]
        try bundle.saveConfig(config)
        XCTAssertEqual(chflags(bundle.resolve("seed.iso").path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(bundle.resolve("seed.iso").path, 0) }
        try export(bundle)
        try assertNothingLeft(bundle, expected: ["work.vitrinebackup"])
    }

    // MARK: The VM meanwhile

    func testRefusesRunningAndSuspended() throws {
        let bundle = try makeVM()
        let running = open(bundle.lockURL.path, O_RDWR | O_CREAT, 0o600)
        XCTAssertEqual(flock(running, LOCK_EX | LOCK_NB), 0)
        assertFails(bundle, "running")
        close(running)

        for state in [bundle.savedStateURL, bundle.qemuStateURL] {
            try Data("ram".utf8).write(to: state)
            assertFails(bundle, "suspended")
            try fm.removeItem(at: state)
        }
        try Data().write(to: bundle.installingMarkerURL)
        assertFails(bundle, "never finished")
        try fm.removeItem(at: bundle.installingMarkerURL)

        let workspace = bundle.url.appendingPathComponent(SnapshotRecovery.workPrefix + "x")
        try fm.createDirectory(at: workspace.appendingPathComponent("old"), withIntermediateDirectories: true)
        try Data("the VM's own".utf8).write(to: workspace.appendingPathComponent("old/disk.img")) // and no plan to undo it by
        assertFails(bundle, "unfinished snapshot restore")
        try fm.removeItem(at: workspace)

        let marker = DisposableSession(bundle: bundle).markerURL
        try Data(#"{"snapshot": "\#(UUID())"}"#.utf8).write(to: marker)
        assertFails(bundle, "disposable")
        try fm.removeItem(at: marker)

        try assertNothingLeft(bundle)
        XCTAssertNoThrow(try export(bundle))
    }

    func testVMCanStartWhileExporting() throws {
        let bundle = try makeVM()
        let disk = try Data(contentsOf: bundle.resolve("disk.img"))
        var started = false
        try export(bundle) { step in
            guard step.stage == .writing, !started else { return }
            started = true
            try bundle.acquireRunLock()
            try Data("changed".utf8).write(to: bundle.nvramURL)
            let handle = try FileHandle(forWritingTo: bundle.resolve("disk.img"))
            try handle.write(contentsOf: Data(count: 9 << 20))
            try handle.close()
        }
        XCTAssertTrue(started)
        // The lock is the VM's now.
        XCTAssertTrue(bundle.holdsRunLock)
        bundle.releaseRunLock()
        let files = try unpack().files
        XCTAssertEqual(try Data(contentsOf: files.appendingPathComponent("disk.img")), disk)
        XCTAssertNotEqual(try Data(contentsOf: files.appendingPathComponent("nvram.bin")), Data("changed".utf8))
    }

    /// Where files can't be cloned they are read in place, and the VM can't start until that is done.
    func testDisksWithoutClones() throws {
        let disk = try attachDisk("ExFAT", size: "2g")
        for (place, name) in [(disk.appendingPathComponent("library"), "exFAT"), (root.appendingPathComponent("elsewhere"), "another volume")] {
            // The second time only the library is on the other disk.
            let bundle = try makeVM(in: place)
            let library = disk.appendingPathComponent("library"), url = disk.appendingPathComponent("\(name).vitrinebackup")
            var hooks = VMBackup.Hooks()
            hooks.freeSpace = { _ in 100 << 30 }
            var stagesLocked: [VMBackup.Progress.Stage: Set<Bool>] = [:]
            try export(bundle, to: url, library: library, hooks: hooks) { step in
                if step.fraction < 1 { stagesLocked[step.stage, default: []].insert(bundle.isLocked) }
                XCTAssertFalse(try self.names(library).contains { $0.hasPrefix(".vitrine-export-") })
            }
            XCTAssertEqual(stagesLocked[.writing], [true], name)
            XCTAssertEqual(stagesLocked[.checking], [false], name)
            XCTAssertEqual(try unpack(url).manifest.files.map(\.path).sorted(), Self.exported, name)

            // This format can't rename without replacing in one step.
            let existing = try Data(contentsOf: url)
            XCTAssertThrowsError(try export(bundle, to: url, library: library, hooks: hooks)) { XCTAssertEqual($0 as? BackupError, .exists(url.path)) }
            let late = disk.appendingPathComponent("late.vitrinebackup")
            hooks.beforeCheck = { _ in try existing.prefix(10).write(to: late) }
            XCTAssertThrowsError(try export(bundle, to: late, library: library, hooks: hooks)) { XCTAssertEqual($0 as? BackupError, .exists(late.path)) }
            XCTAssertEqual(try Data(contentsOf: url), existing)
            XCTAssertEqual(try Data(contentsOf: late), existing.prefix(10))
            XCTAssertFalse(try names(disk).contains { $0.contains("partial") }, name)
            XCTAssertFalse(bundle.isLocked)
            try fm.removeItem(at: late)
        }
    }

    func testSettingsThatChangeMeanwhile() throws {
        let bundle = try makeVM()
        try bundle.updateConfig { $0.notes = "a" }
        func assertChanged(hooks: VMBackup.Hooks, line: UInt = #line, progress: (VMBackup.Progress) throws -> Void = { _ in }) throws {
            XCTAssertThrowsError(try export(bundle, hooks: hooks, progress: progress), line: line) {
                XCTAssertTrue($0.localizedDescription.contains("settings of work changed"), "\($0)", line: line)
            }
            try assertNothingLeft(bundle)
        }
        // The same size as before.
        try assertChanged(hooks: .init(beforeClones: { try bundle.updateConfig { $0.notes = "b" } }))
        // Without clones.
        try assertChanged(hooks: .init(freeSpace: { [library] in $0 == library ? 0 : nil })) {
            if $0.stage == .writing { try bundle.updateConfig { $0.notes = "c" } }
        }
    }

    // MARK: The destination

    func testNeverReplaces() throws {
        let bundle = try makeVM()
        let mine = Data("mine".utf8)
        try mine.write(to: backup)
        XCTAssertThrowsError(try export(bundle)) { XCTAssertEqual($0 as? BackupError, .exists(backup.path)) }
        XCTAssertEqual(try Data(contentsOf: backup), mine)

        // A link to nothing counts too.
        try fm.removeItem(at: backup)
        let elsewhere = root.appendingPathComponent("elsewhere")
        try fm.createSymbolicLink(at: backup, withDestinationURL: elsewhere)
        XCTAssertThrowsError(try export(bundle)) { XCTAssertEqual($0 as? BackupError, .exists(backup.path)) }
        XCTAssertFalse(fm.fileExists(atPath: elsewhere.path))

        // One that appears while the backup is made.
        try fm.removeItem(at: backup)
        XCTAssertThrowsError(try export(bundle, hooks: .init(beforeCheck: { [backup] _ in try mine.write(to: backup) }))) {
            XCTAssertEqual($0 as? BackupError, .exists(backup.path))
        }
        XCTAssertEqual(try Data(contentsOf: backup), mine)
        try assertNothingLeft(bundle, expected: ["work.vitrinebackup"])
    }

    func testFoldersThatCannotTakeIt() throws {
        let bundle = try makeVM()
        assertFails(bundle, "/missing", to: folder.appendingPathComponent("missing/x.vitrinebackup"))
        assertFails(bundle, "inside the VM", to: bundle.url.appendingPathComponent("x.vitrinebackup"))
        assertFails(bundle, "inside the VM", to: bundle.url.appendingPathComponent("snapshots/x.vitrinebackup"))
        assertFails(bundle, "too long", to: folder.appendingPathComponent(String(repeating: "x", count: 300)))
        chmod(folder.path, 0o500)
        assertFails(bundle, "no permission", folder.path)
        chmod(folder.path, 0o700)
        try assertNothingLeft(bundle)

        // As long as a name can be.
        let long = String(repeating: "x", count: 255)
        try export(bundle, to: folder.appendingPathComponent(long))
        try assertNothingLeft(bundle, expected: [long])
    }

    func testDamageWhileWritingIsFound() throws {
        let bundle = try makeVM()
        for password in [nil, password] {
            let hooks = VMBackup.Hooks(beforeCheck: { url in
                let handle = try FileHandle(forUpdating: url)
                let middle = try handle.seekToEnd() / 2
                try handle.seek(toOffset: middle)
                let byte = try XCTUnwrap(handle.read(upToCount: 1)?.first)
                try handle.seek(toOffset: middle)
                try handle.write(contentsOf: Data([byte ^ 1]))
                try handle.close()
            })
            assertFails(bundle, "read back", "faulty", password: password, hooks: hooks)
            try assertNothingLeft(bundle)
        }
        // Another backup, undamaged.
        let other = root.appendingPathComponent("other")
        try export(bundle, to: other)
        try put("nvram.bin", random(501), in: bundle)
        assertFails(bundle, "read back", hooks: .init(beforeCheck: { try Data(contentsOf: other).write(to: $0) }))
        try assertNothingLeft(bundle)
    }

    // MARK: Failures

    func testFailureLeavesNothing() throws {
        let bundle = try makeVM()
        // Cancelled at every step.
        let steps = try export(bundle).count
        try fm.removeItem(at: backup)
        for step in 0..<steps - 1 { // the last one comes when the backup is there
            let cancellation = BackupCancellation()
            var count = 0
            XCTAssertThrowsError(try export(bundle, cancellation: cancellation) { _ in
                if count == step { cancellation.cancel() }
                count += 1
            }, "step \(step)") { XCTAssertEqual($0 as? VitrineError, .cancelled) }
            try assertNothingLeft(bundle, "step \(step)")
        }
        let cancelled = BackupCancellation()
        cancelled.cancel()
        XCTAssertThrowsError(try export(bundle, cancellation: cancelled))

        XCTAssertThrowsError(try export(bundle, password: "short")) { XCTAssertEqual($0 as? BackupError, .passwordTooShort) }
        // A file that can't be cloned, after others were.
        chmod(bundle.resolve("guest-account.secret").path, 0)
        XCTAssertThrowsError(try export(bundle))
        chmod(bundle.resolve("guest-account.secret").path, 0o600)
        // An error between two steps.
        XCTAssertThrowsError(try export(bundle, hooks: .init(beforeCheck: { _ in throw VitrineError.io("x") })))
        // The folder gets another name, and a link takes its place.
        let moved = root.appendingPathComponent("moved"), other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        XCTAssertThrowsError(try export(bundle, hooks: .init(beforeCheck: { [fm, folder] _ in
            try fm.moveItem(at: folder!, to: moved)
            try fm.createSymbolicLink(at: folder!, withDestinationURL: other)
        })))
        XCTAssertEqual(try names(moved), [])
        XCTAssertEqual(try names(other), [])
        try assertNothingLeft(bundle)
    }

    func testSpace() throws {
        let bundle = try makeVM()
        let gigabyte: UInt64 = 1 << 30
        func assertNoSpace(_ needed: ClosedRange<UInt64>, to url: URL? = nil, hooks: VMBackup.Hooks, line: UInt = #line) {
            XCTAssertThrowsError(try export(bundle, to: url, hooks: hooks), line: line) {
                guard case BackupError.noSpace(let bytes)? = $0 as? BackupError else { return XCTFail("\($0)", line: line) }
                XCTAssertTrue(needed.contains(bytes), "\(bytes)", line: line)
            }
        }
        let onLibraryDisk = 5 * gigabyte + 9 << 20...5 * gigabyte + 11 << 20
        // On the library's disk: before, and once it fills up.
        assertNoSpace(onLibraryDisk, hooks: .init(freeSpace: { _ in 5 * gigabyte }))
        var free = 5 * gigabyte + 20 << 20, asked = 0
        assertNoSpace(onLibraryDisk, hooks: .init(freeSpace: { _ in free -= 1 << 20; asked += 1; return free }))
        XCTAssertGreaterThan(asked, 10)
        try assertNothingLeft(bundle)
        // A disk that doesn't say.
        XCTAssertNoThrow(try export(bundle, hooks: .init(freeSpace: { _ in nil })))
        try fm.removeItem(at: backup)

        // On another disk 500 MB are enough to be left, and it is that disk's space that counts.
        let disk = try attachDisk("APFS", size: "40m"), url = disk.appendingPathComponent("x.vitrinebackup")
        let before = try names(disk)
        assertNoSpace(509 << 20...511 << 20, to: url, hooks: .init())
        XCTAssertNoThrow(try export(bundle, to: url, hooks: .init(freeSpace: { $0 == disk ? 510 << 20 : 100 * gigabyte })))
        try fm.removeItem(at: url)
        // The clones may not fill the library's disk either.
        var questions = 0
        XCTAssertThrowsError(try export(bundle, to: url, hooks: .init(freeSpace: {
            if $0 != disk { questions += 1 }
            return $0 == disk || questions < 3 ? 100 * gigabyte : 4 * gigabyte
        }))) { XCTAssertTrue($0.localizedDescription.contains("VM library"), "\($0)") }
        try assertNothingLeft(bundle)
        // Without room from the start there are none.
        try export(bundle, to: url, hooks: .init(freeSpace: { $0 == disk ? 100 * gigabyte : 4 * gigabyte })) {
            if $0.stage == .writing, $0.fraction < 1 { XCTAssertTrue(bundle.isLocked) }
        }
        try fm.removeItem(at: url)

        // The disk is full although it said otherwise.
        try put("big.img", random(50 << 20), in: bundle)
        try bundle.updateConfig { $0.disks.append(.init(path: "big.img")) }
        assertNoSpace(558 << 20...561 << 20, to: url, hooks: .init(freeSpace: { _ in 100 * gigabyte }))
        XCTAssertEqual(try names(disk), before)
        try assertNothingLeft(bundle)
    }

    /// The system's volume and the user's are two volumes that share one disk's space.
    func testVolumesThatShareTheirSpace() throws {
        let system = URL(fileURLWithPath: "/"), data = URL(fileURLWithPath: "/System/Volumes/Data")
        XCTAssertNotNil(VMBackup.disk(of: system))
        XCTAssertEqual(VMBackup.disk(of: system), VMBackup.disk(of: data))
    }

    func testFileTooBigForTheDisk() {
        let error = VMBackup.writeFailure(POSIXError(.EFBIG), noSpace: .noSpace(needed: 1), folder: folder)
        XCTAssertTrue(error.localizedDescription.contains("4 GB"), error.localizedDescription)
        XCTAssertEqual(VMBackup.writeFailure(VitrineError.cancelled, noSpace: .noSpace(needed: 1), folder: folder) as? VitrineError, .cancelled)
    }

    func testLeftovers() throws {
        let bundle = try makeVM()
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appendingPathComponent("keep"))
        func leftover(lockFile: Bool = true) throws -> URL {
            let url = library.appendingPathComponent(".vitrine-export-\(UUID())")
            try fm.createDirectory(at: url.appendingPathComponent("files/tpm"), withIntermediateDirectories: true)
            try random(100).write(to: url.appendingPathComponent("files/disk.img"))
            if lockFile { try Data().write(to: url.appendingPathComponent("lock")) }
            return url
        }
        let free = try leftover(), used = try leftover(), unlocked = try leftover(lockFile: false)
        chflags(free.appendingPathComponent("files/disk.img").path, UInt32(UF_IMMUTABLE))
        try fm.createSymbolicLink(at: free.appendingPathComponent("files/link"), withDestinationURL: outside)
        let lock = open(used.appendingPathComponent("lock").path, O_RDWR)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_EX | LOCK_NB), 0)
        // Not ours: a link, a file and other names.
        let link = library.appendingPathComponent(".vitrine-export-\(UUID())")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        let file = library.appendingPathComponent(".vitrine-export-\(UUID())")
        try Data().write(to: file)
        let named = library.appendingPathComponent(".vitrine-export-notes")
        try fm.createDirectory(at: named, withIntermediateDirectories: true)

        VMBackup.removeLeftovers(in: library)
        XCTAssertEqual(try names(library), [used, link, file, named, bundle.url].map(\.lastPathComponent).sorted())
        XCTAssertFalse(fm.fileExists(atPath: unlocked.path))
        XCTAssertEqual(try names(outside), ["keep"])
        XCTAssertTrue(fm.fileExists(atPath: used.appendingPathComponent("files/disk.img").path))

        // An export begins with it, and another one meanwhile leaves its clones alone.
        flock(lock, LOCK_UN)
        var second = false
        try export(bundle) { step in
            guard step.stage == .writing, !second else { return }
            second = true
            XCTAssertFalse(self.fm.fileExists(atPath: used.path))
            try self.export(bundle, to: self.folder.appendingPathComponent("second"))
        }
        XCTAssertEqual(try names(folder), ["second", "work.vitrinebackup"])
        XCTAssertEqual(try names(library), [link, file, named, bundle.url].map(\.lastPathComponent).sorted())
    }
}
