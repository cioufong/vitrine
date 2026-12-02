import XCTest
@testable import vitrinectl
@testable import VitrineVZ
@testable import VitrineCore
@testable import VitrineQEMU

/// `vitrinectl` must not open a display connection to a 3D VM (spice-server keeps one client and
/// evicts the previous one): screenshots and the pointer's display size come from the owner.
/// Same class name as the owner-side tests in VitrineVZTests, so one filter runs both.
@MainActor
final class QEMU3DAutomationTests: XCTestCase {
    private var bundle: VMBundle!
    private var seen: [VMControl.Request] = []
    private var server: VMControlServer?

    override func setUp() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("route-\(UUID().uuidString.prefix(8)).vitrinevm")
        var c = VMConfig(name: "route", guestOS: .linux, cpuCount: 1, memoryMiB: 1024)
        c.display.acceleration3D = true
        bundle = try VMBundle.create(at: dir, config: c)
        try FileManager.default.createDirectory(at: bundle.socketDirectory, withIntermediateDirectories: true)
        try bundle.acquireRunLock()
        let sockets = QEMUSockets(directory: bundle.socketDirectory)
        // A QEMU guest: the tools QMP socket is there (but isn't one, so using it would fail).
        FileManager.default.createFile(atPath: sockets.qmpTools.path, contents: nil)
        seen = []
        server = try VMControlServer(bundle: bundle) { [unowned self] request in
            self.seen.append(request)
            guard request.op == .screenshot, let path = request.paths?.first else {
                return VMControl.Response(ok: false, error: "unexpected \(request.op.rawValue)")
            }
            FileManager.default.createFile(atPath: path, contents: Data("png".utf8))
            return VMControl.Response(ok: true, width: 1024, height: 768)
        }
    }

    override func tearDown() async throws {
        server?.stop()
        bundle.releaseRunLock()
        try? FileManager.default.removeItem(at: bundle.socketDirectory)
        try? FileManager.default.removeItem(at: bundle.url)
    }

    private func markSPICE() {
        FileManager.default.createFile(atPath: QEMUSockets(directory: bundle.socketDirectory).spice.path, contents: nil)
    }

    func testAutomationRoutesThreeDToOwner() async throws {
        markSPICE()
        XCTAssertTrue(VMAutomation.usesOwnerDisplay(bundle))
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("route-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: out) }
        let b = bundle!
        let size = try await Task.detached { try VMAutomation.screenshot(b, to: out) }.value
        XCTAssertEqual(size.width, 1024)
        XCTAssertEqual(size.height, 768)
        XCTAssertEqual(seen.map(\.op), [.screenshot])
        XCTAssertEqual(seen.first?.paths, [out.path])
    }

    func testPointerSizeOfA3DVMComesFromTheOwner() async throws {
        markSPICE()
        let b = bundle!
        let size = try await Task.detached { try VMAutomation.ownerDisplaySize(b) }.value
        XCTAssertEqual(size.width, 1024)
        XCTAssertEqual(size.height, 768)
        XCTAssertEqual(seen.map(\.op), [.screenshot])
        // The probe image is the client's temporary file, removed again.
        let probe = try XCTUnwrap(seen.first?.paths?.first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: probe))
    }

    /// The saved config says 3D, but the running VM was started with VNC (no spice.sock).
    func testRunningVNCVMWithASaved3DToggleStaysOnQMP() async throws {
        XCTAssertTrue(try bundle.loadConfig().display.acceleration3D)
        XCTAssertFalse(VMAutomation.usesOwnerDisplay(bundle))
        let b = bundle!
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("route-\(UUID().uuidString).png")
        do {
            _ = try await Task.detached { try VMAutomation.screenshot(b, to: out) }.value
            XCTFail("the fake QMP socket can't answer")
        } catch {}
        XCTAssertTrue(seen.isEmpty)
    }
}
