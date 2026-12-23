import Combine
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

    func testHintGoesWhenTheVMIsStarted() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { for _ in 0..<9 { gate.signal() } }
        let isStopped = CurrentValueSubject<Bool, Never>(true)
        var released = false
        let session = VMExportSession { _, _, _, _, progress in
            progress(.init(stage: .writing, fraction: 0.1))
            gate.wait()
            progress(.init(stage: .writing, fraction: 0.2))
            gate.wait()
        }
        session.begin(try makeVM(in: root), isStopped: isStopped.handleEvents(receiveCancel: { released = true }).eraseToAnyPublisher())
        session.choose(file)
        session.usesPassword = false
        session.start()
        await waitUntil { session.canStartVM }
        isStopped.send(false)
        XCTAssertFalse(session.canStartVM)
        // Not back with the next step.
        gate.signal()
        await waitUntil { session.progress?.fraction == 0.2 }
        XCTAssertFalse(session.canStartVM)
        isStopped.send(true)
        XCTAssertTrue(session.canStartVM)
        gate.signal()
        await waitUntil { !session.isBusy }
        XCTAssertFalse(released)
        session.close()
        XCTAssertTrue(released)
    }

    func testProgressAfterTheEndIsIgnored() async throws {
        let late = Box<((VMBackup.Progress) -> Void)?>(nil)
        let session = ready(try makeVM(in: root)) { _, _, _, _, progress in
            progress(.init(stage: .writing, fraction: 0.1))
            late.value = progress
            throw BackupError.damaged("")
        }
        session.start()
        await waitUntil { !session.isBusy }
        let shown = session.progress
        late.value?(.init(stage: .checking, fraction: 0.9))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(session.progress?.stage, shown?.stage)
        XCTAssertNotEqual(session.progress?.stage, .checking)
    }

    func testMacStaysAwakeWhileExporting() async throws {
        let awake = Awake()
        let ends: [(Error?, VMExportSession.Step?)] = [(nil, .finished(file, size: 0)), (VitrineError.cancelled, nil), (BackupError.damaged(""), .failed("The backup is damaged."))]
        for (error, step) in ends {
            let gate = DispatchSemaphore(value: 0)
            let session = VMExportSession(engine: { _, _, _, _, _ in gate.wait(); if let error { throw error } }, keepAwake: awake.hook)
            session.begin(try makeVM(in: root, name: "vm\(awake.begun)"))
            session.choose(file)
            session.usesPassword = false
            XCTAssertEqual(awake.held, 0)
            session.start()
            XCTAssertEqual(awake.held, 1)
            gate.signal()
            await waitUntil { !session.isBusy && awake.held == 0 }
            XCTAssertEqual(session.step, step)
        }
        XCTAssertEqual(awake.begun, 3)
    }

    // MARK: In the app

    /// Alerts and quitting are only recorded.
    private func makeModel(importSession: VMImportSession? = nil, exportSession: VMExportSession? = nil) -> (AppModel, Box<[AppModel.AlertItem]>) {
        let model = AppModel(importSession: importSession, exportSession: exportSession)
        let alerts = Box<[AppModel.AlertItem]>([])
        model.showAlert = { alerts.value.append($0) }
        model.terminate = { XCTFail("quit") }
        model.openControlCenter = {}
        return (model, alerts)
    }

    private func makeBackup(of vm: VMBundle) throws {
        try VMBackup.export(vm, to: file, password: nil, vitrineVersion: "1", cancellation: BackupCancellation()) { _ in }
    }

    /// The Control Center shows one sheet at a time.
    func testNotTogetherWithAnImport() async throws {
        let (model, alerts) = makeModel()
        let vm = try makeVM(in: root)
        try makeBackup(of: vm)
        model.beginExport(vm)
        XCTAssertTrue(model.exportSession.isActive)
        model.beginImport(file)
        XCTAssertEqual(alerts.value.count, 1)
        model.chooseImportSource()
        XCTAssertEqual(alerts.value.count, 2)
        XCTAssertFalse(model.importSession.isActive)
        model.exportSession.close()
        model.beginImport(file)
        XCTAssertTrue(model.importSession.isActive)
        XCTAssertEqual(alerts.value.count, 2)
        model.beginExport(vm)
        XCTAssertFalse(model.exportSession.isActive)
        XCTAssertEqual(alerts.value.count, 3)
        XCTAssertTrue(alerts.value.last?.title.contains("box") == true)
        await waitUntil { !model.importSession.isBusy }
        model.importSession.close()
    }

    /// Opened in the Finder before any window could hand over how the Control Center is opened.
    func testOpenedBackupWaitsForTheWindow() async throws {
        let (model, alerts) = makeModel()
        try makeBackup(of: try makeVM(in: root))
        model.openControlCenter = nil
        model.handle(url: file)
        XCTAssertFalse(model.importSession.isActive)
        var opened = 0
        // One more meanwhile: only the first is kept.
        model.handle(url: root.appendingPathComponent("b.vitrinebackup"))
        XCTAssertEqual(alerts.value.count, 1)
        XCTAssertTrue(alerts.value.last?.message.contains("b.vitrinebackup") == true)
        model.openControlCenter = { opened += 1 }
        // Not while the window that hands it over still appears.
        XCTAssertEqual(opened, 0)
        await waitUntil { opened == 1 }
        XCTAssertTrue(model.importSession.isActive)
        await waitUntil { !model.importSession.isBusy }
        model.importSession.close()
        // Only once.
        model.openControlCenter = { opened += 1 }
        // What it put on the main queue has run then.
        let ran = expectation(description: "main queue")
        DispatchQueue.main.async { ran.fulfill() }
        await fulfillment(of: [ran], timeout: 20)
        XCTAssertEqual(opened, 1)
        XCTAssertFalse(model.importSession.isActive)
        model.handle(urls: [file])
        XCTAssertEqual(opened, 2)
        XCTAssertTrue(model.importSession.isActive)
        XCTAssertEqual(alerts.value.count, 1)
        await waitUntil { !model.importSession.isBusy }
        model.importSession.close()
    }

    func testSeveralOpenedFilesAreRefused() throws {
        let (model, alerts) = makeModel()
        model.handle(urls: [file, root.appendingPathComponent("b.vitrinebackup")])
        XCTAssertFalse(model.importSession.isActive)
        XCTAssertEqual(alerts.value.count, 1)
    }

    /// Set by the Control Center's cards, for the menu bar icon's menu.
    func testVMsThatRunElsewhere() throws {
        let (model, _) = makeModel()
        let vm = try makeVM(in: root)
        XCTAssertFalse(model.runsElsewhere(vm))
        model.setRunsElsewhere(vm, true)
        XCTAssertTrue(model.runsElsewhere(vm))
        model.setRunsElsewhere(vm, false)
        XCTAssertFalse(model.runsElsewhere(vm))
    }

    /// An export that ends only when it is cancelled, and then takes a moment to clean up.
    private func exporting(_ cleanedUp: Box<Bool>) throws -> VMExportSession {
        let session = ready(try makeVM(in: root)) { _, _, _, cancellation, _ in
            while !cancellation.isCancelled { usleep(1000) }
            usleep(50_000)
            cleanedUp.value = true
            throw VitrineError.cancelled
        }
        session.start()
        return session
    }

    func testQuitFromTheMenu() async throws {
        let cleanedUp = Box(false), quit = Box(false)
        let (model, _) = makeModel(exportSession: try exporting(cleanedUp))
        var asked = 0
        model.askBeforeStopping = { asked += 1; return false }
        model.requestQuit()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(asked, 1)
        XCTAssertTrue(model.exportSession.isBusy)
        XCTAssertFalse(model.exportSession.cancelling)

        model.askBeforeStopping = { true }
        model.terminate = { XCTAssertTrue(cleanedUp.value); XCTAssertFalse(model.exportSession.isActive); quit.value = true }
        model.requestQuit()
        await waitUntil { quit.value }
        model.terminate = {}
    }

    /// The Dock's Quit, logging out: AppKit asks the delegate.
    func testTerminate() async throws {
        let cleanedUp = Box(false), reply = Box<Bool?>(nil)
        let (model, _) = makeModel(exportSession: try exporting(cleanedUp))
        let delegate = AppDelegate()
        delegate.replyToTerminate = { XCTAssertTrue(cleanedUp.value); reply.value = $0 }
        model.askBeforeStopping = { false }
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateCancel)
        XCTAssertTrue(model.exportSession.isBusy)
        model.askBeforeStopping = { true }
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateLater)
        await waitUntil { reply.value != nil }
        XCTAssertEqual(reply.value, true)
        XCTAssertFalse(model.exportSession.isActive)
        XCTAssertEqual(delegate.applicationShouldTerminate(.shared), .terminateNow)
    }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

/// Counts what holds the Mac awake.
final class Awake {
    private(set) var begun = 0, held = 0
    lazy var hook: KeepAwake = { [unowned self] _ in
        begun += 1; held += 1
        return { self.held -= 1 }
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
