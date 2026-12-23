import Foundation
import XCTest
@testable import VitrineApp
@testable import VitrineCore
import VitrineVZ

/// The import sheet's non-UI logic: name checks, which plan warnings stay visible, guesses for disk
/// images and the engine's progress lines.
final class VMImportSessionTests: XCTestCase {
    func testNameProblemsFollowTheEngineRule() {
        let none: (String) -> Bool = { _ in false }
        XCTAssertEqual(VMImportSession.nameProblem("", exists: none), .empty)
        XCTAssertNil(VMImportSession.nameProblem("debian-12.12_arm", exists: none))
        for bad in ["My VM", ".hidden", "-x", "a/b", "../x", "名前", String(repeating: "a", count: 65)] {
            XCTAssertEqual(VMImportSession.nameProblem(bad, exists: none), .invalid, bad)
            XCTAssertFalse(VMCreationJob.isValidVMName(bad), bad)
        }
        XCTAssertEqual(VMImportSession.nameProblem("Taken", exists: { $0 == "Taken" }), .taken)
    }

    func testNameWarningsAreWorkedOutLive() {
        var plan = ImportPlan(format: .parallels, source: URL(fileURLWithPath: "/x.pvm"), sourceRoot: URL(fileURLWithPath: "/"),
                              name: "My-VM", cpuCount: 2, memoryMiB: 4096)
        plan.warn(.nameChanged, "named the VM My-VM")
        plan.warn(.nameTaken, "a VM named My-VM already exists")
        plan.warn(.emulated, "x86_64 guests are emulated")
        XCTAssertEqual(VMImportSession.visibleWarnings(plan, name: "My-VM").map(\.code), [.nameChanged, .emulated])
        XCTAssertEqual(VMImportSession.visibleWarnings(plan, name: "Other").map(\.code), [.emulated])
    }

    func testDiskImageGuesses() {
        XCTAssertTrue(VMImportSession.guessGuest(fromFileName: "debian-12-generic-arm64.qcow2") == (.linux, .aarch64))
        XCTAssertTrue(VMImportSession.guessGuest(fromFileName: "jammy-server-cloudimg-amd64.img") == (.linux, .x86_64))
        XCTAssertTrue(VMImportSession.guessGuest(fromFileName: "Win11_24H2_x64.vhdx") == (.windows, .x86_64))
        XCTAssertTrue(VMImportSession.guessGuest(fromFileName: "Windows11_InsiderPreview_Client_ARM64.vhdx") == (.windows, .aarch64))
        XCTAssertTrue(VMImportSession.guessGuest(fromFileName: "disk.vmdk") == (.linux, .aarch64))
        // "windowmaker" and "x64ish" words don't count as Windows or x86_64.
        XCTAssertTrue(VMImportSession.guessGuest(fromFileName: "darwin-box.qcow2") == (.linux, .aarch64))
    }

    func testProgressLines() {
        XCTAssertEqual(VMImportSession.localizedStatus("converting disk 2 of 3 (sata0:0, vmdk, 64.0 GiB)", kind: .wholeVM(.vmware)),
                       "Converting disk 2 of 3…")
        XCTAssertEqual(VMImportSession.localizedStatus("something new", kind: .wholeVM(.ova)), "something new")
        XCTAssertEqual(VMImportSession.localizedStatus("", kind: .diskImage), "Converting the disk…")
        XCTAssertEqual(VMImportSession.localizedStatus("", kind: .utm), "Copying the virtual machine…")
    }

    @MainActor func testUnimportableSourcesAreRefusedWithAReason() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-session-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let iso = dir.appendingPathComponent("installer.iso")
        try Data("x".utf8).write(to: iso)
        let session = VMImportSession()
        var problem: String?
        XCTAssertFalse(session.begin(iso, problem: &problem))
        XCTAssertNotNil(problem)
        XCTAssertFalse(session.isActive)
    }
}

/// Restoring a Vitrine backup in the import sheet. The library is a temporary folder.
@MainActor
final class BackupImportSessionTests: XCTestCase {
    private var root: URL!
    private var savedHome: String?
    private let fm = FileManager.default

    override func setUp() async throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-restore-\(UUID())")
        try fm.createDirectory(at: root.appendingPathComponent("library"), withIntermediateDirectories: true)
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", root.appendingPathComponent("library").path, 1)
    }

    override func tearDown() async throws {
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        try? fm.removeItem(at: root)
    }

    /// A backup of a VM that is then gone, or stays.
    private func backup(password: String?, name: String = "box.vitrinebackup", clipboard: Bool = false, keepsVM: Bool = false) throws -> URL {
        let vm = try makeVM(in: root)
        var config = try vm.loadConfig()
        config.features.clipboard = clipboard
        try vm.saveConfig(config)
        let url = root.appendingPathComponent(name)
        try VMBackup.export(vm, to: url, password: password, vitrineVersion: "1", cancellation: BackupCancellation()) { _ in }
        if !keepsVM { try fm.removeItem(at: vm.url) }
        return url
    }

    private func begin(_ session: VMImportSession, _ url: URL) async {
        var problem: String?
        XCTAssertTrue(session.begin(url, problem: &problem), problem ?? "")
        await waitUntil { !session.isBusy }
    }

    private func review(of session: VMImportSession) throws -> VMImportSession.Review {
        guard case .review(let review) = session.step else { throw VitrineError.io("unexpected step \(String(describing: session.step))") }
        return review
    }

    private func asksForPassword(_ session: VMImportSession) -> String? {
        if case .password(_, let isWrong) = session.step { return isWrong ? "again" : "first" }
        return nil
    }

    private func failure(_ session: VMImportSession) -> String? {
        if case .failed(let message, _) = session.step { return message }
        return nil
    }

    func testRestoreWithoutPasswordOrNotes() async throws {
        let session = VMImportSession()
        var imported: VMBundle?
        session.onImported = { imported = $0 }
        await begin(session, try backup(password: nil))
        let review = try review(of: session)
        XCTAssertEqual(review.kind, .backup)
        XCTAssertEqual(review.backup?.manifest.name, "box")
        XCTAssertEqual(review.backup?.isProtected, false)
        XCTAssertEqual(session.name, "box")
        session.name = "restored"
        session.startImport()
        await waitUntil { !session.isBusy }
        XCTAssertNil(session.step)
        XCTAssertEqual(imported?.name, "restored")
        XCTAssertEqual(VMLibrary.list(includingInstalling: true).map(\.name), ["restored"])
    }

    func testWrongPasswordAsksAgain() async throws {
        let session = VMImportSession()
        let url = try backup(password: "long enough", name: "box.bak", clipboard: true, keepsVM: true)
        await begin(session, url)
        XCTAssertEqual(asksForPassword(session), "first")
        session.submitPassword() // nothing entered
        XCTAssertEqual(asksForPassword(session), "first")
        session.password = "long enougH"
        session.submitPassword()
        await waitUntil { !session.isBusy }
        XCTAssertEqual(asksForPassword(session), "again")
        XCTAssertEqual(session.password, "")
        session.password = "long enough"
        session.submitPassword()
        await waitUntil { !session.isBusy }
        XCTAssertEqual(try review(of: session).backup?.isProtected, true)
        // The original is still there.
        XCTAssertEqual(session.name, "box-2")
        session.name = "box"
        XCTAssertEqual(session.nameProblem, .taken)
        session.startImport()
        XCTAssertFalse(session.isBusy)
        session.name = "box-2"
        session.startImport()
        await waitUntil { !session.isBusy }
        guard case .finished(let name, let notes) = session.step else { return XCTFail("\(String(describing: session.step))") }
        XCTAssertEqual(name, "box-2")
        XCTAssertEqual(notes.count, 2)
        XCTAssertTrue(notes.first?.contains("new identity") == true)
        XCTAssertTrue(notes.last?.contains("Clipboard") == true)
        XCTAssertEqual(session.password, "")
        session.close()
        XCTAssertFalse(session.isActive)
    }

    func testCancelledPasswordIsGone() async throws {
        let session = VMImportSession()
        await begin(session, try backup(password: "long enough"))
        session.password = "long enough"
        session.cancel()
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.password, "")
    }

    /// Quitting: the real engine, stopped while it unpacks.
    func testCancelAndWaitLeavesNoVM() async throws {
        let session = VMImportSession(restore: { url, name, password, cancellation, progress in
            try VMBackup.restore(url, name: name, password: password, cancellation: cancellation) {
                if $0.stage == .writing { while !cancellation.isCancelled { usleep(1000) } }
                progress($0)
            }
        })
        await begin(session, try backup(password: nil))
        session.startImport()
        await waitUntil { session.isBusy }
        await session.cancelAndWait()
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: VMLibrary.root.path), [])
    }

    func testProgressAndCancelWhileRestoring() async throws {
        let session = VMImportSession(restore: { _, _, _, cancellation, progress in
            progress(.init(stage: .writing, fraction: 0.4))
            while !cancellation.isCancelled { usleep(1000) }
            throw VitrineError.cancelled
        })
        await begin(session, try backup(password: nil))
        session.startImport()
        await waitUntil { session.progress?.fraction == 0.4 }
        session.cancel()
        XCTAssertTrue(session.cancelling)
        await waitUntil { !session.isActive }
    }

    /// The password opened the backup before, so it isn't the password.
    func testDamageFoundWhileRestoringIsNotAWrongPassword() async throws {
        let session = VMImportSession(restore: { _, _, _, _, _ in throw BackupError.wrongPasswordOrDamaged })
        await begin(session, try backup(password: nil))
        session.startImport()
        await waitUntil { !session.isBusy }
        XCTAssertEqual(failure(session), "The backup is damaged.")
        session.back()
        XCTAssertEqual(try review(of: session).kind, .backup)
    }

    /// Without a password there is none that could be wrong.
    func testDamageWithoutAPasswordIsNotAWrongPassword() async throws {
        let session = VMImportSession(readManifest: { _, _ in throw BackupError.wrongPasswordOrDamaged })
        await begin(session, try backup(password: nil))
        XCTAssertEqual(failure(session), "The backup is damaged.")
    }

    func testCancelWhileThePasswordIsTried() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let session = VMImportSession(readManifest: { _, password in
            guard password != nil else { throw BackupError.needsPassword }
            gate.wait()
            throw BackupError.wrongPasswordOrDamaged
        })
        await begin(session, try backup(password: "long enough"))
        session.password = "wrong one"
        session.submitPassword()
        XCTAssertTrue(session.isBusy)
        session.cancel()
        XCTAssertTrue(session.cancelling)
        XCTAssertTrue(session.isBusy)
        gate.signal()
        await waitUntil { !session.isBusy }
        // Closed, and doesn't ask again.
        XCTAssertFalse(session.isActive)
        XCTAssertEqual(session.password, "")
    }

    func testProgressAfterTheEndIsIgnored() async throws {
        let late = Box<((VMBackup.Progress) -> Void)?>(nil)
        let session = VMImportSession(restore: { _, _, _, _, progress in
            progress(.init(stage: .writing, fraction: 0.4))
            late.value = progress
            throw BackupError.damaged("")
        })
        await begin(session, try backup(password: nil))
        session.startImport()
        await waitUntil { !session.isBusy }
        late.value?(.init(stage: .checking, fraction: 0.9))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotEqual(session.progress?.stage, .checking)
    }

    func testMacStaysAwakeWhileRestoring() async throws {
        let awake = Awake()
        let url = try backup(password: nil)
        for error in [nil, VitrineError.cancelled, BackupError.damaged("")] as [Error?] {
            let gate = DispatchSemaphore(value: 0)
            let session = VMImportSession(restore: { url, name, password, cancellation, progress in
                gate.wait()
                if let error { throw error }
                return try VMBackup.restore(url, name: name, password: password, cancellation: cancellation, progress: progress)
            }, keepAwake: awake.hook)
            await begin(session, url)
            XCTAssertEqual(awake.held, 0)
            session.startImport()
            XCTAssertEqual(awake.held, 1)
            gate.signal()
            await waitUntil { !session.isBusy && awake.held == 0 }
        }
        XCTAssertEqual(awake.begun, 3)
    }

    func testFileThatIsNoBackup() async throws {
        let url = root.appendingPathComponent("fake.vitrinebackup")
        try Data("no backup".utf8).write(to: url)
        let session = VMImportSession()
        await begin(session, url)
        XCTAssertEqual(failure(session), "This file is not a Vitrine backup.")
        var problem: String?
        XCTAssertFalse(VMImportSession().begin(root.appendingPathComponent("missing.vitrinebackup"), problem: &problem))
        XCTAssertNotNil(problem)
    }

    func testWhatTheReviewShows() {
        func manifest(_ os: String, _ installed: String?, _ arch: String = "aarch64") -> BackupManifest {
            .init(created: Date(), vitrineVersion: "1", vmID: UUID(), name: "x", guestOS: os, architecture: arch, backend: "vz",
                  installedOS: installed, files: [.init(path: "a", size: UInt64.max, dataBytes: UInt64.max)])
        }
        XCTAssertEqual(VMImportSession.guestLabel(of: manifest("linux", nil)), "Linux")
        XCTAssertEqual(VMImportSession.guestLabel(of: manifest("linux", "Debian 13")), "Linux (Debian 13)")
        XCTAssertEqual(VMImportSession.guestLabel(of: manifest("windows", "Windows 11")), "Windows 11")
        XCTAssertFalse(VMImportSession.guestLabel(of: manifest("x\u{202E}y", "a\nb")).unicodeScalars.contains { $0 == "\u{202E}" || $0 == "\n" })
        XCTAssertFalse(VMImportSession.sizeLabel(of: manifest("linux", nil)).isEmpty)
        XCTAssertNil(VMImportSession.fullSizeLabel(of: manifest("linux", nil)))
        var sparse = manifest("linux", nil)
        sparse.files = [.init(path: "a", size: 64 << 30, dataBytes: 5 << 20)]
        XCTAssertEqual(VMImportSession.fullSizeLabel(of: sparse), "64 GB")
        sparse.files.append(.init(path: "b", size: UInt64.max, dataBytes: 0))
        XCTAssertNotNil(VMImportSession.fullSizeLabel(of: sparse))
    }
}
