import XCTest
@testable import VitrineApp
@testable import VitrineCore

/// Moving VMs in the app.
@MainActor
final class VMMovesTests: XCTestCase {
    private var root: URL!, library: URL!, elsewhere: URL!
    private var savedHome: String?
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-moves-\(UUID())")
        library = root.appendingPathComponent("library")
        elsewhere = root.appendingPathComponent("elsewhere")
        for folder in [library!, elsewhere!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", library.path, 1)
    }

    override func tearDown() async throws {
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        VMMove.Hooks.standard = .init()
        try? fm.removeItem(at: root)
    }

    private func makeVM(_ name: String = "dev") throws -> VMBundle {
        try VMBundle.create(at: VMLibrary.bundleURL(named: name), config: VMConfig(name: name, guestOS: .linux, cpuCount: 2, memoryMiB: 2048))
    }

    /// As VMMove.move, but the original goes to a folder of the test.
    private func engineWithoutTrash() -> VMMoves.Engine {
        let trash = root.appendingPathComponent("trash")
        try? fm.createDirectory(at: trash, withIntermediateDirectories: true)
        return { bundle, folder, cancellation, progress in
            var hooks = VMMove.Hooks()
            hooks.trash = { url in
                let to = trash.appendingPathComponent(UUID().uuidString)
                try FileManager.default.moveItem(at: url, to: to)
                return to
            }
            VMMove.Hooks.standard = hooks // also for whoever clears up when it takes the lock
            return try VMMove.move(bundle, to: folder, library: VMLibrary.root, cancellation: cancellation, hooks: hooks, progress: progress)
        }
    }

    func testAMovedVMStaysInTheAppAndComesBack() async throws {
        let vm = try makeVM(), moves = VMMoves(engine: engineWithoutTrash()), model = AppModel()
        XCTAssertNotNil(model.controller(for: vm))
        let identity = GuestAppDock.identity(vm)
        let outcome = try await moves.run(vm, to: elsewhere)
        XCTAssertNotNil(outcome)
        XCTAssertFalse(moves.isBusy)
        XCTAssertEqual(moves.progress, [:])
        model.refresh()
        let moved = try XCTUnwrap(model.bundles.first)
        XCTAssertEqual(model.bundles.count, 1)
        XCTAssertNotEqual(moved.url, vm.url)
        // Windows of the old place close; launchers and Dock icons know it as before.
        XCTAssertTrue(vm.isMissing)
        XCTAssertNil(model.controller(for: vm))
        XCTAssertNotNil(model.controller(for: moved))
        XCTAssertEqual(GuestAppDock.identity(moved), identity)
        XCTAssertNotEqual(moved.libraryURL, moved.url)

        _ = try await moves.run(moved, to: nil)
        model.refresh()
        XCTAssertEqual(model.bundles.first?.libraryURL, model.bundles.first?.url)
        XCTAssertEqual(model.bundles.first.map(GuestAppDock.identity), identity)
        XCTAssertFalse(try XCTUnwrap(model.bundles.first).isMissing)
    }

    func testAVMThatIsGoneIsShownAndCanBeForgotten() async throws {
        let vm = try makeVM(), model = AppModel()
        _ = try await VMMoves(engine: engineWithoutTrash()).run(vm, to: elsewhere)
        try fm.removeItem(at: elsewhere.appendingPathComponent("dev.vitrinevm"))
        model.refresh()
        XCTAssertEqual(model.bundles, [])
        XCTAssertEqual(model.unavailable.map(\.name), ["dev"])
        try VMLibrary.remove(try XCTUnwrap(model.unavailable.first))
        model.refresh()
        XCTAssertEqual(model.unavailable, [])
    }

    func testCancelling() async throws {
        let vm = try makeVM()
        let moves = VMMoves { _, _, cancellation, progress in
            progress(.init(stage: .copying, fraction: 0.5))
            while true { try cancellation.check(); usleep(1000) }
        }
        let run = Task { try await moves.run(vm, to: nil) }
        while moves.progress[vm.url.path]?.fraction != 0.5 { await Task.yield() }
        XCTAssertTrue(moves.isMoving(vm))
        let second = try await moves.run(vm, to: nil)
        XCTAssertNil(second)
        await moves.cancelAndWait()
        let outcome = try await run.value
        XCTAssertNil(outcome)
        XCTAssertFalse(moves.isBusy)
    }

    func testTexts() throws {
        let refusals: [VMMove.Refusal] = [
            .isInLibrary, .notInLibrary, .installing, .suspended, .unfinishedRestore(path: "/a/b"), .unfinishedDisposableRun, .namesItsOwnFile(path: "/a/b"), .namesFileBeside(path: "/a/b"),
            .noFolder(path: "/a/b"), .exists(path: "/a/b"), .network, .readOnly, .notAPFS, .noPermission, .unrecognizable, .twoDisks,
            .insideLibrary, .insideVM, .insideTrash, .synced, .inUse(detail: "the VM is running"),
        ]
        let problems: [VMLocation.Problem] = [
            .notConnected(volume: "T7"), .twoVolumes(volume: "T7"), .missing(path: "/a/b.vitrinevm"), .otherVM(path: "/a/b.vitrinevm"),
            .renamed(name: "dev"), .unreadable(path: "/a/b"),
        ]
        let away = VMLocation.ProblemError(name: "dev", problem: .notConnected(volume: "T7"))
        let leftovers: [VMMove.Leftover] = [
            .waiting(name: "dev", reason: away, original: "/a/b", ifGone: .forget), .replaced(name: "dev", by: "/a/b", left: "/a/c"), .putAside(name: "dev", original: "/a/b"),
            .original(name: "dev", volume: "T7", twice: false, note: "/a/b"), .original(name: "dev", volume: "T7", twice: true, note: "/a/b"),
            .remains(name: "dev", volume: "T7", twice: false, note: "/a/b"), .notTrashed(path: "/a/b", reason: .other("T7")), .left(name: "dev", path: "/a/b"),
            .unreadable(path: "/a/b"), .failed(name: "dev", reason: .other("T7")),
            .onlyOriginal(name: "dev", original: "/a/b"),
            .waiting(name: "dev", reason: away, original: nil, ifGone: .delete(note: "/a/b", hasCopy: false)),
            .waiting(name: "dev", reason: away, original: nil, ifGone: .delete(note: "/a/b", hasCopy: true)),
        ]
        let codes: [Int32] = [ENOSPC, EACCES, EROFS, EIO, ENOENT, EEXIST]
        var failures: [VMMove.Failure] = codes.map { .file(.write, path: "/a/b", code: $0) }
        failures += [
            .file(.read, path: "/a/b", code: EIO), .file(.remove, path: "/a/b", code: EIO), .unrecognizable(path: "/a/b"), .faultyDisk(path: "/a/b"), .incomplete,
            .fileChanged(path: "/a/b"), .settingsChanged(name: "dev"), .entryChanged(name: "dev", path: "/a/b"), .wasCopy(name: "dev", path: "/a/b"),
            .isBeingMoved(name: "dev", path: "/a/b"), .strayCopy(name: "dev", path: "/a/b"), .isVM(path: "/a/b"), .otherFiles(folder: "/a/b", names: "T7"),
        ]
        let others: [Error] = [VMMove.NotOver(name: "dev", problems: []), VMMove.Unfinished(reason: .incomplete, left: .unreadable(path: "/a/b"))]
        func texts(_ bundle: Bundle) -> [String] {
            var all = refusals.map { VMMoveText.message(for: $0, bundle: bundle) }
            all += problems.map { VMMoveText.message(for: VMLocation.ProblemError(name: "dev", problem: $0), bundle: bundle) }
            all += leftovers.map { VMMoveText.message(for: $0, bundle: bundle) }
            all += failures.map { VMMoveText.message(for: $0, bundle: bundle) }
            all += others.map { VMMoveText.message(for: $0, bundle: bundle) }
            all += [.diskLost, .didNotStop].map { VMMoveText.message(for: $0, name: "dev", bundle: bundle) }
            let far = VMMove.Plan(size: 5 << 30, isUnencrypted: true, ignoresOwnership: true, volume: "T7")
            all += VMMoveText.confirmation(far, toLibrary: false, bundle: bundle).components(separatedBy: "\n\n")
            all += VMMoveText.confirmation(.init(size: nil, isUnencrypted: true, ignoresOwnership: true, volume: "T7"), toLibrary: true, bundle: bundle)
                .components(separatedBy: "\n\n")
            return all
        }
        let english = texts(Bundle(for: VMMovesTests.self))
        XCTAssertEqual(english.count, 21 + 6 + 13 + 19 + 2 + 2 + 4 + 1)
        XCTAssertEqual(Set(english).count, english.count)
        for language in ["ja", "zh-Hans", "zh-Hant"] {
            let translated = try texts(Catalog.bundle(language))
            for (a, b) in zip(english, translated) {
                XCTAssertNotEqual(a, b, language)
                XCTAssertFalse(b.contains("%"), b)
                for part in ["/a/b", "T7", "dev"] where a.contains(part) { XCTAssertTrue(b.contains(part), b) }
            }
        }
    }
}
