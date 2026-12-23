import AppKit
import SwiftUI
import XCTest
@testable import VitrineApp
@testable import VitrineCore

/// How tall the sheets get. A sheet is offered the height it had in the step before (seen on an 884 pt window, where the
/// notes after a restore got the height of its progress), and in a low window that window's height, less a little. It gets
/// no more if it can do with that: so none may, but where a list scrolls. Both are a height that is too low, which is
/// what these tests offer. No window is shown.
@MainActor
final class SheetHeightTests: XCTestCase {
    private var root: URL!
    private var savedHome: String?
    /// What the Control Center offers at its smallest; the progress of a restore is lower still.
    private let offered: CGFloat = 260

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-sheet-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("library"), withIntermediateDirectories: true)
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", root.appendingPathComponent("library").path, 1)
    }

    override func tearDown() async throws {
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        try? FileManager.default.removeItem(at: root)
    }

    /// The height the sheet takes in a low window and in a high one.
    private func heights<Sheet: View>(_ host: NSHostingView<Sheet>) async throws -> (low: CGFloat, high: CGFloat) {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let measure = NSHostingController(rootView: host.rootView)
        return (measure.sizeThatFits(in: .init(width: 600, height: offered)).height, measure.sizeThatFits(in: .init(width: 600, height: 1200)).height)
    }

    /// Laid out by a window that isn't on the screen.
    private func hosted<Sheet: View>(_ sheet: Sheet) -> (NSHostingView<Sheet>, NSWindow) {
        let host = NSHostingView(rootView: sheet)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 600, height: offered), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        return (host, window)
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    /// The sheet once a restore ended (`fails`: with an error as long), coming from its progress. `hidden` is how much
    /// of the list can only be seen by scrolling.
    private func sheet(notes: [VMBackup.Note], fails: String? = nil) async throws -> (progress: CGFloat, low: CGFloat, high: CGFloat, hidden: CGFloat) {
        let vm = try makeVM(in: root)
        var config = try vm.loadConfig()
        config.features.clipboard = false // has a note of its own
        try vm.saveConfig(config)
        let url = root.appendingPathComponent("box.vitrinebackup")
        try VMBackup.export(vm, to: url, password: nil, vitrineVersion: "1", cancellation: BackupCancellation()) { _ in }
        defer {
            try? FileManager.default.removeItem(at: vm.url)
            try? FileManager.default.removeItem(at: url)
        }
        let gate = DispatchSemaphore(value: 0)
        let session = VMImportSession(restore: { _, _, _, _, _ in
            gate.wait()
            if let fails { throw VitrineError.io(fails) }
            return .init(bundle: vm, notes: notes)
        })
        var problem: String?
        XCTAssertTrue(session.begin(url, problem: &problem))
        await waitUntil { !session.isBusy }
        session.startImport()
        let (host, window) = hosted(ImportSheet(session: session))
        let progress = try await heights(host).high
        gate.signal()
        await waitUntil { !session.isBusy }
        switch session.step {
        case .finished(_, let texts): XCTAssertEqual(texts.count, notes.count)
        case .failed: XCTAssertNotNil(fails)
        default: XCTFail("\(String(describing: session.step))")
        }
        let (low, high) = try await heights(host)
        window.setContentSize(.init(width: 600, height: low))
        _ = try await heights(host)
        let list = scrollView(in: host)
        return (progress, low, high, (list?.documentView?.frame.height ?? 0) - (list?.contentSize.height ?? 0))
    }

    func testNotesAfterARestoreAreShownWhole() async throws {
        let notes: [VMBackup.Note] = [.newIdentity, .sharesLeftOut(["docs"]), .portForwardsKept([.init(hostPort: 2222, guestPort: 22)])]
        let one = try await sheet(notes: Array(notes.prefix(1)))
        let three = try await sheet(notes: notes)
        XCTAssertEqual(three.low, three.high)
        XCTAssertGreaterThan(three.low, one.low)
        XCTAssertGreaterThan(three.low, three.progress)
        XCTAssertLessThan(three.hidden, 1)
    }

    func testManyNotesScroll() async throws {
        let many = try await sheet(notes: (1...40).map { .sharesLeftOut(["folder\($0)"]) })
        XCTAssertEqual(many.low, many.high)
        XCTAssertGreaterThan(many.low, 420)
        XCTAssertLessThan(many.low, 600)
        XCTAssertGreaterThan(many.hidden, 100)
    }

    func testFailuresAreShownWhole() async throws {
        let short = try await sheet(notes: [], fails: String(repeating: "a reason that takes some lines ", count: 25))
        XCTAssertEqual(short.low, short.high)
        XCTAssertGreaterThan(short.low, offered)
        XCTAssertLessThan(short.hidden, 1)
        let long = try await sheet(notes: [], fails: String(repeating: "a reason that takes many lines ", count: 500))
        XCTAssertEqual(long.low, long.high)
        XCTAssertLessThan(long.low, 700)
    }

    func testStepsOfTheExportKeepTheirHeight() async throws {
        let gate = DispatchSemaphore(value: 0)
        let session = VMExportSession { _, _, _, _, progress in
            progress(.init(stage: .writing, fraction: 0.4))
            gate.wait()
            throw VitrineError.io(String(repeating: "a reason that takes some lines ", count: 25))
        }
        session.begin(try makeVM(in: root))
        session.choose(root.appendingPathComponent("box.vitrinebackup"))
        session.usesPassword = false
        let (host, window) = hosted(ExportSheet(session: session).environmentObject(AppModel(exportSession: session)))
        defer { window.close() }
        func check(_ step: String) async throws {
            let (low, high) = try await heights(host)
            XCTAssertEqual(low, high, step)
        }
        try await check("setup")
        session.start()
        await waitUntil { session.canStartVM }
        try await check("exporting")
        gate.signal()
        await waitUntil { !session.isBusy }
        try await check("failed")
    }
}
