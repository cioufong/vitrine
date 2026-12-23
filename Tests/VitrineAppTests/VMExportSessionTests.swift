import Foundation
import XCTest
@testable import VitrineApp
@testable import VitrineCore
import VitrineVZ

/// The export sheet's steps, without a window. The library is a temporary folder.
@MainActor
final class VMExportSessionTests: XCTestCase {
    private var root: URL!
    private var savedHome: String?
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-export-\(UUID())")
        try fm.createDirectory(at: root.appendingPathComponent("library"), withIntermediateDirectories: true)
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", root.appendingPathComponent("library").path, 1)
    }

    override func tearDown() async throws {
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        try? fm.removeItem(at: root)
    }

    private var file: URL { root.appendingPathComponent("box.vitrinebackup") }

    /// A session at the setup, with a file and a password.
    private func ready(_ bundle: VMBundle, engine: @escaping VMExportSession.Engine = VMExportSession.export) -> VMExportSession {
        let session = VMExportSession(engine: engine)
        session.begin(bundle)
        session.choose(file)
        session.password = "long enough"
        session.repeated = "long enough"
        return session
    }

    // MARK: Setup

    func testDefaultFileName() throws {
        let date = Date(timeIntervalSince1970: 1_798_070_400) // 2026-12-24 00:00 UTC
        XCTAssertEqual(VMExportSession.defaultFileName(for: "box", on: date, in: try XCTUnwrap(TimeZone(identifier: "UTC"))), "box 2026-12-24.vitrinebackup")
        XCTAssertEqual(VMExportSession.defaultFileName(for: "box", on: date, in: try XCTUnwrap(TimeZone(identifier: "America/New_York"))), "box 2026-12-23.vitrinebackup")
    }

    func testPasswordHints() {
        func problem(_ a: String, _ b: String) -> VMExportSession.PasswordProblem? { VMExportSession.passwordProblem(a, repeated: b) }
        XCTAssertNil(problem("", ""))
        XCTAssertEqual(problem("1234567", ""), .tooShort)
        XCTAssertNil(problem("12345678", ""))
        XCTAssertEqual(problem("12345678", "1234567"), .different)
        XCTAssertEqual(problem("", "1"), .different)
        XCTAssertNil(problem("12345678", "12345678"))
    }

    func testStartNeedsAFileAndAPasswordOrNone() throws {
        let session = VMExportSession { _, _, _, _, _ in XCTFail("started") }
        session.begin(try makeVM(in: root))
        XCTAssertTrue(session.usesPassword)
        XCTAssertFalse(session.canStart)
        session.usesPassword = false
        XCTAssertFalse(session.canStart)
        session.choose(root.appendingPathComponent("no extension"))
        XCTAssertEqual(session.destination?.lastPathComponent, "no extension.vitrinebackup")
        XCTAssertTrue(session.canStart)
        session.usesPassword = true
        XCTAssertFalse(session.canStart)
        session.password = "long enough"
        XCTAssertFalse(session.canStart)
        session.repeated = "long enougH"
        XCTAssertFalse(session.canStart)
        session.start()
        XCTAssertEqual(session.step, .setup)
        session.repeated = "long enough"
        XCTAssertTrue(session.canStart)
        session.cancel()
        XCTAssertFalse(session.isActive)
        XCTAssertEqual([session.password, session.repeated], ["", ""])
    }

    /// The save panel lets the user "replace" a file, which the engine never does.
    func testExistingFileIsRefusedBeforeTheWork() throws {
        try Data("mine".utf8).write(to: file)
        let session = ready(try makeVM(in: root)) { _, _, _, _, _ in XCTFail("started") }
        XCTAssertTrue(session.destinationProblem?.contains("box.vitrinebackup") == true)
        XCTAssertFalse(session.canStart)
        session.start()
        XCTAssertEqual(session.step, .setup)
        XCTAssertEqual(try Data(contentsOf: file), Data("mine".utf8))

        // Also one that came after the panel, and a link to nothing.
        try fm.removeItem(at: file)
        session.choose(file)
        XCTAssertNil(session.destinationProblem)
        try fm.createSymbolicLink(atPath: file.path, withDestinationPath: "/missing")
        session.start()
        XCTAssertEqual(session.step, .setup)
        XCTAssertNotNil(session.destinationProblem)
    }

    func testWhichVMsCanBeExported() {
        func blocker(_ state: VirtualMachineController.RunState, live: Bool = false, elsewhere: Bool = false, installing: Bool = false) -> VMExportSession.Blocker? {
            VMExportSession.blocker(state: state, hasLiveBackend: live, runsElsewhere: elsewhere, isInstalling: installing)
        }
        XCTAssertNil(blocker(.stopped))
        XCTAssertNil(blocker(.error))
        for state in [VirtualMachineController.RunState.starting, .running, .paused, .suspending, .stopping] { XCTAssertEqual(blocker(state), .inUse, "\(state)") }
        XCTAssertEqual(blocker(.suspended), .suspended)
        XCTAssertEqual(blocker(.stopped, live: true), .inUse)
        XCTAssertEqual(blocker(.stopped, elsewhere: true), .inUse)
        XCTAssertEqual(blocker(.stopped, installing: true), .unfinished)
    }

    // MARK: Exporting

    func testExportWithAPassword() async throws {
        let session = ready(try makeVM(in: root))
        session.start()
        XCTAssertTrue(session.isBusy)
        // One at a time, and no closing.
        session.close()
        session.begin(try makeVM(in: root, name: "other"))
        XCTAssertEqual(session.bundle?.name, "box")
        await waitUntil { !session.isBusy }
        guard case .finished(let url, let size) = session.step else { return XCTFail("\(String(describing: session.step))") }
        XCTAssertEqual(url, file)
        XCTAssertTrue(session.canStartVM)
        XCTAssertEqual(size, UInt64(try Data(contentsOf: file).count))
        XCTAssertEqual([session.password, session.repeated], ["", ""])
        XCTAssertTrue(try BackupArchive.isEncrypted(file))
        XCTAssertEqual(try BackupArchive.readManifest(file, password: "long enough").name, "box")
        session.close()
        XCTAssertFalse(session.isActive)
    }

    func testExportWithoutAPassword() async throws {
        let session = ready(try makeVM(in: root))
        XCTAssertEqual(session.readable, [.disks])
        // What was typed before the choice doesn't count.
        session.usesPassword = false
        session.start()
        await waitUntil { !session.isBusy }
        XCTAssertFalse(try BackupArchive.isEncrypted(file))
    }

    func testWarningNamesWhatTheBackupHolds() throws {
        let vm = try makeVM(in: root)
        var config = try vm.loadConfig()
        config.shares = [.init(hostPath: "/docs", name: "docs")]
        config.installMedia = "/elsewhere/installer.iso"
        try vm.saveConfig(config)
        let session = VMExportSession()
        session.begin(vm)
        XCTAssertEqual(session.readable, [.disks, .sharedFolders, .outsideFiles])
    }

    func testStagesAndWhenTheVMIsFree() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<9 { gate.signal() } }
        let session = ready(try makeVM(in: root)) { bundle, _, _, _, progress in
            try bundle.acquireRunLock(role: .operation)
            progress(.init(stage: .preparing, fraction: 0.5))
            gate.wait()
            progress(.init(stage: .writing, fraction: 0.1)) // files that can't be cloned: still locked
            gate.wait()
            bundle.releaseRunLock()
            progress(.init(stage: .writing, fraction: 0.2))
            gate.wait()
            progress(.init(stage: .checking, fraction: 0.3))
            gate.wait()
        }
        session.start()
        await waitUntil { session.progress?.stage == .preparing }
        XCTAssertFalse(session.canStartVM)
        gate.signal()
        await waitUntil { session.progress?.fraction == 0.1 }
        XCTAssertFalse(session.canStartVM)
        gate.signal()
        await waitUntil { session.progress?.fraction == 0.2 }
        XCTAssertTrue(session.canStartVM)
        gate.signal()
        await waitUntil { session.progress?.stage == .checking }
        gate.signal()
        await waitUntil { !session.isBusy }
    }

    func testOnlyVisibleProgressIsPassedOn() {
        var shown: [Double] = []
        let show = BackupProgress.steps { shown.append($0.fraction) }
        for i in 0...1000 { show(.init(stage: .writing, fraction: Double(i) / 1000)) }
        show(.init(stage: .checking, fraction: 1))
        XCTAssertEqual(shown.count, 102)
    }

    func testCancelWaitsForTheCleanUp() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let session = ready(try makeVM(in: root)) { _, _, _, cancellation, _ in
            while !cancellation.isCancelled { usleep(1000) }
            gate.wait() // cleaning up
            throw VitrineError.cancelled
        }
        session.start()
        session.cancel()
        XCTAssertTrue(session.cancelling)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(session.isBusy)
        gate.signal()
        await waitUntil { !session.isActive }
        XCTAssertEqual([session.password, session.repeated], ["", ""])
    }

    /// Quitting: the real engine, stopped while it writes.
    func testCancelAndWaitLeavesNothingBehind() async throws {
        let vm = try makeVM(in: root)
        let before = try fm.contentsOfDirectory(atPath: root.path).sorted()
        let session = ready(vm) { bundle, url, password, cancellation, progress in
            try VMExportSession.export(bundle, to: url, password: password, cancellation: cancellation) {
                if $0.stage == .writing { while !cancellation.isCancelled { usleep(1000) } }
                progress($0)
            }
        }
        session.start()
        await session.cancelAndWait()
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), before)
        XCTAssertFalse(vm.isLocked)
    }

    /// The VM was started after the sheet opened.
    func testEngineRefusalIsShownAndBackKeepsTheEntries() async throws {
        let vm = try makeVM(in: root)
        let session = ready(vm)
        try vm.acquireRunLock()
        session.start()
        await waitUntil { !session.isBusy }
        XCTAssertEqual(session.step, .failed(VMExportSession.text(for: .inUse)))
        vm.releaseRunLock()
        session.back()
        XCTAssertEqual(session.step, .setup)
        XCTAssertEqual(session.password, "long enough")
        XCTAssertEqual(session.destination, file)
        try Data().write(to: vm.savedStateURL)
        session.start()
        await waitUntil { !session.isBusy }
        XCTAssertEqual(session.step, .failed(VMExportSession.text(for: .suspended)))
        session.close()
        XCTAssertEqual(session.password, "")
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    /// The Control Center shows one sheet at a time.
    func testNotTogetherWithAnImport() async throws {
        let model = AppModel()
        let vm = try makeVM(in: root)
        try VMBackup.export(vm, to: file, password: nil, vitrineVersion: "1", cancellation: BackupCancellation()) { _ in }
        model.beginExport(vm)
        XCTAssertTrue(model.exportSession.isActive)
        XCTAssertNotNil(model.startImport(file))
        XCTAssertFalse(model.importSession.isActive)
        model.exportSession.close()
        XCTAssertNil(model.startImport(file))
        XCTAssertTrue(model.importSession.isActive)
        model.beginExport(vm)
        XCTAssertFalse(model.exportSession.isActive)
        await waitUntil { !model.importSession.isBusy }
        model.importSession.close()
    }
}

/// A stopped VM with a small disk, in the library under `root`.
func makeVM(in root: URL, name: String = "box") throws -> VMBundle {
    var config = VMConfig(name: name, guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
    config.disks = [.init(path: "disk.img")]
    try VMBundle.create(at: VMLibrary.bundleURL(named: name), config: config) { bundle, _ in
        try Data(repeating: 7, count: 1 << 20).write(to: bundle.resolve("disk.img"))
    }
    return VMBundle(url: VMLibrary.bundleURL(named: name))
}

@MainActor
func waitUntil(_ what: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    let end = Date().addingTimeInterval(20)
    while !what() {
        guard Date() < end else { return XCTFail("timed out", file: file, line: line) }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
}
