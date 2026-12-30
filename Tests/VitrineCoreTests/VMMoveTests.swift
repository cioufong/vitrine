import XCTest
@testable import VitrineCore

/// Moving a VM out of the library and back, and what is left when that is cut short at any point.
final class VMMoveTests: XCTestCase {
    private var root: URL!, library: URL!, trash: URL!
    private var savedHome: String?
    private let fm = FileManager.default
    /// A disk of its own, made once for all tests.
    nonisolated(unsafe) private static var image: URL!, disk: URL!

    override class func setUp() {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("move-disk-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        image = base.appendingPathComponent("disk.sparseimage")
        disk = base.appendingPathComponent("mount")
        _ = try? hdiutil(["create", "-size", "2g", "-fs", "APFS", "-volname", "T7", "-type", "SPARSE", "-quiet", image.path])
        _ = try? attach()
    }

    override class func tearDown() {
        _ = try? detach()
        try? FileManager.default.removeItem(at: image.deletingLastPathComponent())
    }

    private static func attach() throws { try hdiutil(["attach", image.path, "-nobrowse", "-quiet", "-mountpoint", disk.path]) }
    /// By its device: on a busy Mac the volume can be unmounted and the image still be held for a moment, which hdiutil calls a failure.
    private static func detach() throws {
        var info = statfs()
        guard statfs(disk.path, &info) == 0 else { throw VitrineError.io("no disk at \(disk.path)") }
        let device = withUnsafeBytes(of: info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let mountPoint = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        // Never the Mac's own disk, when the image isn't attached.
        guard mountPoint.hasSuffix("/\(disk.deletingLastPathComponent().lastPathComponent)/mount") else { throw VitrineError.io("the disk isn't attached") }
        for attempt in 1... {
            do { return try hdiutil(["detach", device, "-force", "-quiet"]) } catch {
                if !FileManager.default.fileExists(atPath: device) { return }
                if attempt == 20 { throw error }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }
    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw VitrineError.io("hdiutil \(arguments.first ?? "") failed") }
    }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("move-\(UUID().uuidString)")
        library = root.appendingPathComponent("library")
        trash = root.appendingPathComponent("trash")
        for folder in [library!, trash!, near, far, farTrash] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", library.path, 1)
        // Whoever takes a VM's lock clears up too, and must not use the user's Trash.
        VMMove.Hooks.standard = hooks()
    }

    override func tearDownWithError() throws {
        VMMove.Hooks.standard = .init()
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        for folder in [root!, far, farTrash] { try? fm.removeItemForcibly(at: folder) }
    }

    /// On the library's disk, and on another.
    private var near: URL { root.appendingPathComponent("near") }
    private var far: URL { Self.disk.appendingPathComponent("VMs") }
    private var farTrash: URL { Self.disk.appendingPathComponent("Trash") }

    private func makeVM(_ name: String = "dev") throws -> VMBundle {
        var config = VMConfig(name: name)
        config.disks = [.init(path: "disk.img")]
        let bundle = try VMBundle.create(at: VMLibrary.bundleURL(named: name), config: config)
        // Data, a hole, zeros that were written, and data at an odd end.
        let disk = bundle.url.appendingPathComponent("disk.img")
        XCTAssertTrue(fm.createFile(atPath: disk.path, contents: Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })))
        let handle = try FileHandle(forWritingTo: disk)
        try handle.seek(toOffset: 40 << 20)
        try handle.write(contentsOf: Data(count: 2 << 20))
        try handle.seek(toOffset: 100 << 20)
        try handle.write(contentsOf: Data("the end".utf8))
        try handle.close()
        try fm.createDirectory(at: bundle.url.appendingPathComponent("tpm/deep"), withIntermediateDirectories: true)
        try Data("secret".utf8).write(to: bundle.url.appendingPathComponent("tpm/deep/state"))
        chmod(bundle.url.appendingPathComponent("tpm/deep/state").path, 0o600)
        try fm.createSymbolicLink(atPath: bundle.url.appendingPathComponent("tpm/link").path, withDestinationPath: "deep/state")
        XCTAssertEqual(setxattr(bundle.url.appendingPathComponent("tpm").path, "test.note", "abc", 3, 0, 0), 0)
        chmod(bundle.url.appendingPathComponent("tpm/deep").path, 0o500)
        try Data("not for a copy".utf8).write(to: bundle.lockURL)
        return bundle
    }

    /// All files but the lock, with what is in them.
    private func contents(_ url: URL) throws -> [String: Data] {
        var found: [String: Data] = [:]
        for path in try fm.subpathsOfDirectory(atPath: url.path) where path != "run.lock" && path != "vitrine.log" {
            var isFolder: ObjCBool = false
            _ = fm.fileExists(atPath: url.appendingPathComponent(path).path, isDirectory: &isFolder)
            found[path] = isFolder.boolValue ? Data() : try Data(contentsOf: url.appendingPathComponent(path))
        }
        return found
    }

    private func hooks(crashAfter step: VMMove.Hooks.Step? = nil) -> VMMove.Hooks {
        var hooks = VMMove.Hooks()
        hooks.after = { if $0 == step { throw VMMove.Hooks.Crash() } }
        let trash = trash!, farTrash = farTrash, disk = MCPPathPolicy.resolve(Self.disk.path)
        hooks.trash = { url in
            // Each disk has its own, as for the Finder.
            let to = (MCPPathPolicy.isInside(MCPPathPolicy.resolve(url.path), disk) ? farTrash : trash)
                .appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        return hooks
    }

    private func move(_ bundle: VMBundle, to folder: URL?, _ hooks: VMMove.Hooks? = nil) throws -> VMMove.Outcome {
        try VMMove.move(bundle, to: folder, library: library, cancellation: .init(), hooks: hooks ?? self.hooks(), progress: { _ in })
    }

    /// The folders of the library and the destinations have nothing hidden left in them.
    private func checkClean(_ message: String) throws {
        for folder in [library!, near, far] {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".") }, [], "\(message): \(folder.lastPathComponent)")
        }
    }

    func testThereAndBack() throws {
        let vm = try makeVM(), before = try contents(vm.url), size = DiskImage.allocatedSize(of: vm.url.appendingPathComponent("disk.img"))
        for (step, folder) in [far, near, nil, near, far, nil].enumerated() {
            let from = try VMLibrary.find("dev")
            var seen: [VMMove.Progress] = []
            let outcome = try VMMove.move(from, to: folder, library: library, cancellation: .init(), hooks: hooks()) { seen.append($0) }
            XCTAssertNil(outcome.problem)
            XCTAssertEqual(MCPPathPolicy.resolve(outcome.bundle.url.path), MCPPathPolicy.resolve((folder ?? library).appendingPathComponent("dev.vitrinevm").path))
            XCTAssertEqual(MCPPathPolicy.resolve(try VMLibrary.find("dev").url.path), MCPPathPolicy.resolve(outcome.bundle.url.path))
            XCTAssertEqual(try contents(outcome.bundle.url), before, "\(step)")
            XCTAssertEqual(try contents(try XCTUnwrap(outcome.trashed)), before, "\(step)")
            // The hole stays one, and so do zeros that had room.
            XCTAssertLessThanOrEqual(DiskImage.allocatedSize(of: outcome.bundle.url.appendingPathComponent("disk.img")), size)
            let mode = try fm.attributesOfItem(atPath: outcome.bundle.url.appendingPathComponent("tpm/deep/state").path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o600)
            let deep = try fm.attributesOfItem(atPath: outcome.bundle.url.appendingPathComponent("tpm/deep").path)[.posixPermissions] as? Int
            XCTAssertEqual(deep, 0o500)
            XCTAssertEqual(getxattr(outcome.bundle.url.appendingPathComponent("tpm").path, "test.note", nil, 0, 0, 0), 3)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: outcome.bundle.url.appendingPathComponent("tpm/link").path), "deep/state")
            XCTAssertEqual(seen.last, .init(stage: .checking, fraction: 1))
            XCTAssertFalse(outcome.bundle.isLocked)
            try outcome.bundle.withExclusiveLock {}
            try checkClean("\(step)")
            for other in [far, near] where other != folder { XCTAssertEqual(try fm.contentsOfDirectory(atPath: other.path), []) }
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: library.path), ["dev.vitrinevm"])
    }

    /// Not in a folder of the disk: what most people choose.
    func testToTheTopOfADisk() throws {
        let vm = try makeVM(), before = try contents(vm.url)
        let moved = try move(vm, to: Self.disk).bundle
        XCTAssertEqual(MCPPathPolicy.resolve(moved.url.path), MCPPathPolicy.resolve(Self.disk.appendingPathComponent("dev.vitrinevm").path))
        XCTAssertEqual(VMLocation.read(from: vm.url)?.path, "dev.vitrinevm")
        XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before)
        XCTAssertThrowsError(try move(moved, to: far, hooks(crashAfter: .named)))
        try VMLibrary.find("dev").withExclusiveLock {}
        XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before)
        _ = try move(try VMLibrary.find("dev"), to: nil)
        XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before)
        XCTAssertFalse(fm.fileExists(atPath: Self.disk.appendingPathComponent("dev.vitrinevm").path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: Self.disk.path).filter { $0.hasPrefix(VMMove.prefix) }, [])
    }

    /// Killed after each step of each kind of move: there is one VM, whole, and the next look clears up.
    func testKilledAtEveryStep() throws {
        let ways: [(name: String, from: URL?, to: URL?)] = [("out", nil, far), ("back", far, nil), ("across", far, near), ("near", nil, near)]
        for way in ways {
            for step in VMMove.Hooks.Step.allCases where step != .undoing {
                let label = "\(way.name), \(step)"
                let original = try makeVM(), id = try original.loadConfig().id
                let before = try contents(original.url)
                var vm = original
                if let from = way.from { vm = try move(vm, to: from).bundle }
                XCTAssertThrowsError(try move(vm, to: way.to, hooks(crashAfter: step)), label) { XCTAssertTrue($0 is VMMove.Hooks.Crash, "\(label): \($0)") }

                // Before anything is cleared up: the library already has the VM, whole.
                let found = try VMLibrary.find("dev")
                XCTAssertEqual(try found.loadConfig().id, id, label)
                XCTAssertEqual(try contents(found.url).filter { $0.key != VMMove.markerName }, before, label)
                XCTAssertEqual(VMLibrary.list().count, 1, label)

                // Whoever uses it next clears up.
                try found.withExclusiveLock {}
                XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [], label)
                XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before, label)
                try checkClean(label)
                let packages = try [library!, near, far].flatMap { try fm.contentsOfDirectory(atPath: $0.path) }
                let isAway = !VMLocation.isPointer(VMLibrary.bundleURL(named: "dev"))
                XCTAssertEqual(packages.count, isAway ? 1 : 2, "\(label): \(packages)")

                try VMLibrary.find("dev").deleteSafely()
                XCTAssertEqual(try fm.contentsOfDirectory(atPath: library.path), [], label)
            }
        }
    }

    /// Killed while a move that failed is undone.
    func testKilledInTheUndo() throws {
        let vm = try makeVM(), before = try contents(vm.url)
        for folder in [far, near] {
            var hooks = hooks()
            hooks.after = {
                if $0 == .named { throw VitrineError.io("a failure") }
                if $0 == .undoing { throw VMMove.Hooks.Crash() }
            }
            XCTAssertThrowsError(try move(vm, to: folder, hooks))
            XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before)
            XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: self.hooks()), [])
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [])
            try checkClean("undo")
        }
    }

    /// The pointer was renamed and its name given to a new VM: that one is not the moved VM's place.
    func testANewVMWithTheNameOfAMovedOneIsLeftAlone() throws {
        let moved = try move(try makeVM(), to: far).bundle, entry = VMLibrary.bundleURL(named: "dev")
        try fm.moveItem(at: entry, to: library.appendingPathComponent("dev-old.vitrinevm"))
        let new = try makeVM(), before = try contents(new.url)
        for folder in [near, nil] { XCTAssertThrowsError(try move(moved, to: folder)) }
        XCTAssertThrowsError(try VMMove.plan(moved, to: near, library: library))
        XCTAssertEqual(try contents(new.url), before)
        XCTAssertTrue(fm.fileExists(atPath: moved.configURL.path))
        try checkClean("renamed")

        // It happens during the move.
        try fm.removeItemForcibly(at: new.url)
        try fm.moveItem(at: library.appendingPathComponent("dev-old.vitrinevm"), to: entry)
        var hooks = hooks()
        let library = library!
        hooks.after = {
            guard $0 == .ready else { return }
            try FileManager.default.moveItem(at: entry, to: library.appendingPathComponent("dev-old.vitrinevm"))
            _ = try VMBundle.create(at: entry, config: VMConfig(name: "dev"))
        }
        XCTAssertThrowsError(try move(moved, to: near, hooks))
        XCTAssertNoThrow(try VMBundle(url: entry).loadConfig())
        XCTAssertFalse(VMLocation.isPointer(entry))
        XCTAssertTrue(fm.fileExists(atPath: moved.configURL.path))
    }

    /// After the switch the pointer went, and a VM of the same id is in its place: both the copy and the original stay.
    func testAVMOfTheSameIDInTheLibraryUndoesNothing() throws {
        let vm = try makeVM(), before = try contents(vm.url), entry = vm.url
        let backup = trash.appendingPathComponent("backup.vitrinevm")
        try fm.copyItem(at: entry, to: backup)
        XCTAssertThrowsError(try move(vm, to: far, hooks(crashAfter: .switched)))
        try fm.removeItem(at: entry)
        try fm.moveItem(at: backup, to: entry)
        for _ in 0..<2 {
            let problems = VMMove.finishInterrupted(in: library, hooks: hooks())
            XCTAssertEqual(problems.count, 1)
            XCTAssertTrue(problems.first?.localizedDescription.contains("original is in") == true, "\(problems)")
        }
        XCTAssertEqual(try contents(far.appendingPathComponent("dev.vitrinevm")).filter { $0.key != VMMove.markerName }, before)
        let work = try XCTUnwrap(try fm.contentsOfDirectory(atPath: library.path).first { $0.hasPrefix(VMMove.prefix) })
        XCTAssertEqual(try contents(library.appendingPathComponent(work).appendingPathComponent("dev.vitrinevm")), before)
        // Another move would only add to it.
        XCTAssertThrowsError(try move(VMBundle(url: entry), to: near))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: near.path), [])
    }

    /// A move back was cut short, the VM was forgotten while its disk was away, and a backup with its id restored: the VM on the
    /// disk is not the original of a move that is done.
    func testARestoredBackupIsNotAFinishedMoveBack() throws {
        for step in [VMMove.Hooks.Step.noted, .copying, .checked, .ready] {
            let vm = try makeVM(), entry = vm.url, backup = trash.appendingPathComponent("backup.vitrinevm")
            try fm.copyItem(at: entry, to: backup)
            let moved = try move(vm, to: far).bundle, before = try contents(moved.url)
            XCTAssertThrowsError(try move(moved, to: nil, hooks(crashAfter: step)))
            try fm.removeItem(at: entry)
            try fm.moveItem(at: backup, to: entry)
            let trashed = try fm.contentsOfDirectory(atPath: farTrash.path).count
            XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [], "\(step)")
            XCTAssertEqual(try contents(moved.url), before, "\(step)")
            XCTAssertEqual(try contents(entry), before, "\(step)")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: farTrash.path).count, trashed, "\(step)")
            try checkClean("\(step)")
            for url in [moved.url, entry] { try fm.removeItemForcibly(at: url) }
        }
    }

    /// APFS fills short gaps between writes: a copy made without giving them back takes much more space than the VM did.
    func testTheCopyTakesNoMoreSpace() throws {
        let vm = try makeVM(), disk = vm.url.appendingPathComponent("disk.img")
        let file = try FileHandle(forWritingTo: disk), size: UInt64 = 64 << 20
        try file.truncate(atOffset: 0)
        try file.truncate(atOffset: size)
        for offset in stride(from: 0, to: size, by: 1 << 19) {
            try file.seek(toOffset: offset)
            try file.write(contentsOf: Data(repeating: UInt8(offset >> 19) | 1, count: 1 << 16))
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(offset) + (1 << 16), fp_length: (1 << 19) - (1 << 16))
            XCTAssertEqual(fcntl(file.fileDescriptor, F_PUNCHHOLE, &hole), 0)
        }
        try file.close()
        func allocated(_ url: URL) -> Int64 { var info = stat(); return lstat(url.path, &info) == 0 ? info.st_blocks * 512 : -1 }
        let before = try Data(contentsOf: disk)
        let moved = try move(vm, to: far).bundle
        XCTAssertLessThan(allocated(moved.url.appendingPathComponent("disk.img")), 16 << 20)
        // The disk with the temporary folder does it; a small new one may not.
        let back = try move(moved, to: nil).bundle.url.appendingPathComponent("disk.img")
        XCTAssertEqual(try Data(contentsOf: back), before)
        XCTAssertLessThan(allocated(back), 16 << 20)
    }

    /// Killed while the old pointer was being removed: its folder is there, empty.
    func testTheEmptyFolderOfTheOldPointerIsNoObstacle() throws {
        let moved = try move(try makeVM(), to: far).bundle
        XCTAssertThrowsError(try move(moved, to: nil, hooks(crashAfter: .trashed)))
        let work = try XCTUnwrap(try fm.contentsOfDirectory(atPath: library.path).first { $0.hasPrefix(".vitrine-move-") })
        try fm.removeItem(at: library.appendingPathComponent(work).appendingPathComponent("dev.vitrinevm/location.json"))
        XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [])
        XCTAssertEqual(VMLibrary.list().map(\.name), ["dev"])
        try checkClean("empty folder")
    }

    /// Another folder took the VM's place during the move, with the same settings: it is not what was copied.
    func testADuplicateThatTookThePlaceIsLeftAlone() throws {
        let vm = try makeVM(), other = trash.appendingPathComponent("other.vitrinevm"), away = trash.appendingPathComponent("away.vitrinevm")
        try fm.copyItem(at: vm.url, to: other)
        var hooks = hooks()
        let fm = fm
        hooks.after = {
            guard $0 == .ready else { return }
            try fm.moveItem(at: vm.url, to: away)
            try fm.moveItem(at: other, to: vm.url)
        }
        XCTAssertThrowsError(try move(vm, to: far, hooks)) { XCTAssertTrue($0.localizedDescription.contains("changed"), "\($0)") }
        XCTAssertFalse(VMLocation.isPointer(vm.url))
        XCTAssertNoThrow(try vm.loadConfig())
    }

    func testTheNameInAnotherCase() throws {
        _ = try makeVM()
        _ = try move(try VMLibrary.find("DEV"), to: far)
        XCTAssertEqual(VMLibrary.list().map(\.name), ["dev"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: far.path), ["dev.vitrinevm"])
    }

    func testCloningFromAnotherDiskCanBeStopped() throws {
        let vm = try move(try makeVM(), to: far).bundle, dest = VMLibrary.bundleURL(named: "copy"), cancellation = BackupCancellation()
        try fm.removeItem(at: vm.url.appendingPathComponent("tpm/link")) // no VM of Vitrine has one, and a clone refuses it
        XCTAssertNotNil(VMCloner.fullCopySize(of: vm))
        cancellation.cancel()
        XCTAssertThrowsError(try VMCloner.clone(vm, to: dest, newName: "copy", cancellation: cancellation))
        XCTAssertFalse(fm.fileExists(atPath: dest.path))
        let copy = try VMCloner.clone(vm, to: dest, newName: "copy")
        XCTAssertFalse(copy.isInstalling)
        XCTAssertFalse(copy.isLocked)
        XCTAssertEqual(try Data(contentsOf: dest.appendingPathComponent("disk.img")), try Data(contentsOf: vm.url.appendingPathComponent("disk.img")))
    }

    func testAMoveThatIsJustBeginningIsLeftAlone() throws {
        let young = library.appendingPathComponent(VMMove.newPrefix + "1"), old = library.appendingPathComponent(VMMove.newPrefix + "2")
        for folder in [young, old] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: old.path)
        XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: library.path), [young.lastPathComponent])
    }

    /// The disk is gone when it is time to clear up: nothing is removed, until it is back.
    func testClearingUpWaitsForTheDisk() throws {
        for step in [VMMove.Hooks.Step.copied, .named, .switched] {
            let vm = try makeVM(), before = try contents(vm.url)
            XCTAssertThrowsError(try move(vm, to: far, hooks(crashAfter: step)))
            try Self.detach()
            XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()).count, 1, "\(step)")
            if step == .switched {
                // Both are kept: the copy on the disk, and the original beside the pointer.
                XCTAssertThrowsError(try VMLibrary.find("dev"))
                let work = try XCTUnwrap(try fm.contentsOfDirectory(atPath: library.path).first { $0.hasPrefix(VMMove.prefix) })
                XCTAssertEqual(try contents(library.appendingPathComponent(work).appendingPathComponent("dev.vitrinevm")), before)
            } else {
                try VMLibrary.find("dev").withExclusiveLock {}
            }
            try Self.attach()
            XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [], "\(step)")
            XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before, "\(step)")
            try checkClean("\(step)")
            try VMLibrary.find("dev").deleteSafely()
        }
    }

    /// The disk that the VM was just moved to never comes back: taken out of the library, the VM is what it was before.
    func testTheOriginalComesBackWhenTheDiskIsGoneForGood() throws {
        for (step, wasMoved) in [(VMMove.Hooks.Step.switched, false), (.switched, true), (.unmarked, false), (.unmarked, true)] {
            let label = "\(step), \(wasMoved)"
            var vm = try makeVM()
            if wasMoved { vm = try move(vm, to: near).bundle }
            let before = try contents(vm.url)
            XCTAssertThrowsError(try move(vm, to: far, hooks(crashAfter: step)))
            try Self.detach()
            let problems = VMMove.finishInterrupted(in: library, hooks: hooks())
            guard case .waiting(_, _, let original?, .forget)? = problems.first, problems.count == 1 else { XCTFail("\(label): \(problems)"); continue }
            XCTAssertEqual(try contents(URL(fileURLWithPath: original)), before, label)
            try VMLibrary.remove(try XCTUnwrap(VMLibrary.unavailable().first))
            VMMove.finishInterrupted(in: library, hooks: hooks())
            let found = try VMLibrary.find("dev")
            XCTAssertEqual(MCPPathPolicy.resolve(found.url.path), MCPPathPolicy.resolve(vm.url.path), label)
            XCTAssertEqual(try contents(found.url), before, label)
            // Only the note of the copy is left, which says what to delete.
            guard case .remains(_, _, _, let note)? = VMMove.finishInterrupted(in: library, hooks: hooks()).first else { XCTFail(label); continue }
            XCTAssertFalse(fm.fileExists(atPath: note + "/dev.vitrinevm"), label)
            // It comes back after all. A copy that nobody can have used goes; one that was a VM already stays.
            try Self.attach()
            XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [], label)
            XCTAssertEqual(fm.fileExists(atPath: far.appendingPathComponent("dev.vitrinevm").path), step == .unmarked, label)
            XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before, label)
            try checkClean(label)
            try VMLibrary.find("dev").deleteSafely()
            try? fm.removeItemForcibly(at: far.appendingPathComponent("dev.vitrinevm"))
        }
    }

    /// The VM was on the disk that is gone, and the move off it didn't end: nothing can bring it back, and that is what is said.
    func testAMoveOffADiskThatIsGoneForGood() throws {
        let vm = try move(try makeVM(), to: far).bundle
        XCTAssertThrowsError(try move(vm, to: nil, hooks(crashAfter: .checked)))
        try Self.detach()
        let problems = VMMove.finishInterrupted(in: library, hooks: hooks())
        guard case .waiting(_, _, nil, .delete(let note, hasCopy: true))? = problems.first else { return XCTFail("\(problems)") }
        XCTAssertTrue(fm.fileExists(atPath: note + "/dev.vitrinevm/disk.img"))
        try VMLibrary.remove(try XCTUnwrap(VMLibrary.unavailable().first))
        VMMove.finishInterrupted(in: library, hooks: hooks())
        XCTAssertTrue(fm.fileExists(atPath: note + "/dev.vitrinevm/disk.img"))
        XCTAssertEqual(VMLibrary.list(), [])
        try Self.attach()
    }

    /// The moved VM is deleted while its original still waits for the Trash: the original doesn't become the VM again.
    func testADeletedVMDoesNotComeBack() throws {
        XCTAssertThrowsError(try move(try makeVM(), to: far, hooks(crashAfter: .unmarked)))
        var failing = hooks()
        failing.trash = { _ in throw VitrineError.io("no Trash") }
        VMMove.Hooks.standard = failing
        try fm.removeItem(at: library.appendingPathComponent("dev.vitrinevm"))
        try fm.removeItemForcibly(at: far.appendingPathComponent("dev.vitrinevm"))
        guard case .onlyOriginal(_, let original)? = VMMove.finishInterrupted(in: library, hooks: failing).first else { return XCTFail() }
        XCTAssertTrue(fm.fileExists(atPath: original + "/disk.img"))
        XCTAssertEqual(VMLibrary.list(), [])
        // What the message says to do works.
        try fm.moveItem(atPath: original, toPath: library.appendingPathComponent("dev.vitrinevm").path)
        XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [])
        try VMLibrary.find("dev").withExclusiveLock {}
        try checkClean("original")
    }

    /// The VM was forgotten and its original deleted: a copy that the move left is never removed unasked, and without one nothing is left to say.
    func testAForgottenVMWhoseOriginalIsDeleted() throws {
        for step in [VMMove.Hooks.Step.switched, .unmarked, .copied, .ready] {
            XCTAssertThrowsError(try move(try makeVM(), to: far, hooks(crashAfter: step)))
            let entry = library.appendingPathComponent("dev.vitrinevm"), copy = far.appendingPathComponent("dev.vitrinevm")
            try fm.removeItemForcibly(at: entry)
            if step == .switched || step == .unmarked {
                guard case .onlyOriginal(_, let original)? = VMMove.finishInterrupted(in: library, hooks: hooks()).first else { return XCTFail("\(step)") }
                try fm.removeItemForcibly(at: URL(fileURLWithPath: original))
            }
            let problems = VMMove.finishInterrupted(in: library, hooks: hooks())
            if step == .unmarked {
                XCTAssertEqual(problems, []) // it is a VM as any other
                XCTAssertTrue(fm.fileExists(atPath: copy.path))
            } else {
                guard case .left(_, let path)? = problems.first else { return XCTFail("\(step): \(problems)") }
                XCTAssertTrue(fm.fileExists(atPath: path + "/disk.img"), path)
                try fm.removeItemForcibly(at: URL(fileURLWithPath: path))
                XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [], "\(step)")
            }
            try checkClean("\(step)")
            try? fm.removeItemForcibly(at: copy)
        }
    }

    func testARunningVMIsRefused() throws {
        let vm = try makeVM()
        try vm.acquireRunLock()
        defer { vm.releaseRunLock() }
        for attempt in [{ _ = try VMMove.plan(vm, to: self.far, library: self.library) }, { _ = try self.move(vm, to: self.far) }] {
            XCTAssertThrowsError(try attempt()) { guard case VMMove.Refusal.inUse = $0 else { return XCTFail("\($0)") } }
        }
    }

    /// The disk of a running VM is pulled out, and is back at once under the same name: what was open on it is dead all the same.
    func testALostDiskIsNoticed() throws {
        let vm = try move(try makeVM(), to: far).bundle
        XCTAssertFalse(vm.hasLostItsDisk)
        try vm.acquireRunLock()
        XCTAssertFalse(vm.hasLostItsDisk)
        try Self.detach()
        XCTAssertTrue(vm.hasLostItsDisk)
        try Self.attach()
        XCTAssertTrue(vm.hasLostItsDisk)
        vm.releaseRunLock()
        try VMLibrary.find("dev").withExclusiveLock { XCTAssertFalse(vm.hasLostItsDisk) }
    }

    func testTheUnfinishedCopyCannotBeStartedByItsPath() throws {
        let vm = try makeVM()
        XCTAssertThrowsError(try move(vm, to: near, hooks(crashAfter: .named)))
        let copy = VMBundle(url: near.appendingPathComponent("dev.vitrinevm"))
        // In a library that knows nothing of the move, as another Mac's.
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        setenv("VITRINE_HOME", other.path, 1)
        XCTAssertThrowsError(try copy.withExclusiveLock {}) { XCTAssertTrue($0.localizedDescription.contains(VMMove.markerName)) }
        XCTAssertTrue(fm.fileExists(atPath: copy.configURL.path))
        setenv("VITRINE_HOME", library.path, 1)
        // In its own it is what a move that didn't happen left.
        XCTAssertThrowsError(try copy.withExclusiveLock {})
        XCTAssertFalse(fm.fileExists(atPath: copy.url.path))
        XCTAssertNoThrow(try VMLibrary.find("dev").withExclusiveLock {})
    }

    func testCancelAndErrorsLeaveTheVMWhereItWas() throws {
        let vm = try makeVM(), before = try contents(vm.url)
        for stage in [VMMove.Progress.Stage.copying, .checking] {
            let cancellation = BackupCancellation()
            XCTAssertThrowsError(try VMMove.move(vm, to: far, library: library, cancellation: cancellation, hooks: hooks()) {
                if $0.stage == stage { cancellation.cancel() }
            })
            XCTAssertEqual(try contents(try VMLibrary.find("dev").url), before)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: far.path), [])
            try checkClean("\(stage)")
        }
        // What was written isn't what is read back.
        var faulty = hooks()
        let far = far
        faulty.after = { step in
            guard step == .copied else { return }
            let work = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: far.path).first { $0.hasPrefix(VMMove.prefix) })
            let handle = try FileHandle(forUpdating: far.appendingPathComponent(work).appendingPathComponent("dev.vitrinevm/disk.img"))
            try handle.seek(toOffset: 50 << 20)
            try handle.write(contentsOf: Data([1]))
            try handle.close()
        }
        XCTAssertThrowsError(try move(vm, to: far, faulty)) { XCTAssertTrue($0.localizedDescription.contains("faulty"), "\($0)") }
        // Settings that change during the move.
        var changing = hooks()
        changing.after = { if $0 == .checked { try vm.updateConfig { $0.cpuCount += 1 } } }
        XCTAssertThrowsError(try move(vm, to: far, changing)) { XCTAssertTrue($0.localizedDescription.contains("changed"), "\($0)") }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: far.path), [])
        try checkClean("errors")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trash.path), [])
        XCTAssertFalse(vm.isLocked)
    }

    func testNothingIsReplaced() throws {
        let vm = try makeVM(), there = far.appendingPathComponent("dev.vitrinevm")
        try Data("mine".utf8).write(to: there)
        XCTAssertThrowsError(try move(vm, to: far))
        try fm.removeItem(at: there)
        // It appears only during the move.
        var hooks = hooks()
        hooks.after = { if $0 == .checked { try Data("mine".utf8).write(to: there) } }
        XCTAssertThrowsError(try move(vm, to: far, hooks))
        XCTAssertEqual(try Data(contentsOf: there), Data("mine".utf8))
        XCTAssertNoThrow(try VMLibrary.find("dev").loadConfig())
        try checkClean("replaced")
    }

    func testTheOriginalStaysWhenItCannotGoToTheTrash() throws {
        let vm = try makeVM()
        var failing = hooks()
        failing.trash = { _ in throw VitrineError.io("no Trash") }
        let outcome = try move(vm, to: far, failing)
        XCTAssertTrue(try XCTUnwrap(outcome.problem).localizedDescription.contains("no Trash"))
        XCTAssertNil(outcome.trashed)
        try VMLibrary.find("dev").withExclusiveLock {}
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trash.path), [])
        XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()), [])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: trash.path).count, 1)
        try checkClean("trash")
    }

    /// The library's folder is another VM by now: neither it nor what the move left is touched.
    func testAnotherVMInTheLibraryIsLeftAlone() throws {
        let vm = try makeVM()
        XCTAssertThrowsError(try move(vm, to: near, hooks(crashAfter: .named)))
        try fm.moveItem(at: vm.url, to: trash.appendingPathComponent("dev.vitrinevm"))
        let other = try VMBundle.create(at: vm.url, config: VMConfig(name: "dev"))
        XCTAssertEqual(VMMove.finishInterrupted(in: library, hooks: hooks()).count, 1)
        XCTAssertNoThrow(try other.loadConfig())
        XCTAssertTrue(fm.fileExists(atPath: near.appendingPathComponent("dev.vitrinevm/disk.img").path))
    }

    func testWhatCannotBeMoved() throws {
        let vm = try makeVM()
        func refused(_ text: String, to folder: URL? = nil, line: UInt = #line) {
            XCTAssertThrowsError(try move(vm, to: folder ?? near), line: line) { XCTAssertTrue($0.localizedDescription.contains(text), "\($0.localizedDescription)", line: line) }
        }
        refused("in the VM library", to: library)
        let inside = near.appendingPathComponent("other.vitrinevm")
        try fm.createDirectory(at: inside, withIntermediateDirectories: false)
        refused("in a VM", to: inside)
        try fm.removeItem(at: inside)
        refused("there is no folder", to: root.appendingPathComponent("nowhere"))
        XCTAssertThrowsError(try move(vm, to: nil))
        try Data().write(to: vm.savedStateURL)
        refused("suspended")
        try fm.removeItem(at: vm.savedStateURL)
        try vm.updateConfig { $0.disks[0].path = vm.url.appendingPathComponent("disk.img").path }
        refused("full path")
        try Data().write(to: library.appendingPathComponent("beside.img"))
        try vm.updateConfig { $0.disks[0].path = "../beside.img" }
        refused("next to the VM")
        try fm.removeItem(at: library.appendingPathComponent("beside.img"))
        try vm.updateConfig { $0.disks[0].path = "disk.img" }
        try vm.acquireRunLock()
        refused("already in use")
        vm.releaseRunLock()
        var full = hooks()
        full.freeSpace = { _ in 600 << 20 }
        XCTAssertNoThrow(try VMMove.plan(vm, to: far, library: library, hooks: full))
        full.freeSpace = { _ in 501 << 20 }
        XCTAssertThrowsError(try move(vm, to: far, full))
        XCTAssertNil(try VMMove.plan(vm, to: near, library: library, hooks: full).size)
        try checkClean("refused")
    }

    /// Whoever still has the VM where it was can't write into the pointer.
    func testTheOldPlaceIsNotWrittenTo() throws {
        let vm = try makeVM(), config = try vm.loadConfig()
        _ = try move(vm, to: far)
        XCTAssertThrowsError(try vm.saveConfig(config))
        XCTAssertThrowsError(try vm.acquireRunLock())
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: vm.url.path), [VMLocation.fileName])
    }
}
