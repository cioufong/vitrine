import XCTest
import IOSurface
import VitrineAgentProtocol
@testable import VitrineVZ
@testable import VitrineCore
@testable import VitrineQEMU

/// A display connection whose size changes only when the test says so.
private final class StubDisplay: GuestDisplayConnection, @unchecked Sendable {
    var surface: IOSurface?
    var size = (0, 0)
    /// Fails `writePNG` this many times first (a display that has no frame yet).
    var framesMissing = 0
    /// What `requestDesktopSize` does; nil = nothing (a guest without spice-vdagent).
    var applyResize: ((StubDisplay, Int, Int) -> Void)?
    var requested: [(Int, Int)] = []
    var pngWrites = 0
    var currentSurface: IOSurface? { surface }
    var width: Int { size.0 }
    var height: Int { size.1 }
    var supportsResize: Bool { true }
    var onFrame: ((Rect) -> Void)?
    var onResize: ((Int, Int) -> Void)?
    var onSessionError: ((Error) -> Void)?
    func requestDesktopSize(width: Int, height: Int) {
        requested.append((width, height))
        applyResize?(self, width, height)
    }
    func pointer(x: Int, y: Int, buttons: UInt8) {}
    func key(macKeyCode: UInt16, down: Bool, keysym: UInt32) {}
    func writePNG(to url: URL) throws -> (Int, Int) {
        if framesMissing > 0 { framesMissing -= 1; throw VitrineError.backend("the display has no surface yet") }
        guard let surface else { throw VitrineError.backend("the display has no surface yet") }
        pngWrites += 1
        return try writeSurfacePNG(surface, to: url)
    }
    func close() {}
}

@MainActor
final class QEMU3DAutomationTests: XCTestCase {
    private func surface(_ w: Int, _ h: Int) -> IOSurface {
        IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: UInt32(0x42475241)])!
    }

    private func tempURL(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
    }

    func testOwnerScreenshotUsesSurface() async throws {
        let d = StubDisplay()
        d.surface = surface(64, 48)
        d.size = (64, 48)
        d.framesMissing = 2 // the first frame arrives a moment later
        let out = tempURL("shot").appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: out) }
        let size = try await QEMUOwnerDisplay.screenshot(d, to: out, retryInterval: 1_000_000)
        XCTAssertEqual(size.0, 64)
        XCTAssertEqual(size.1, 48)
        XCTAssertEqual(d.pngWrites, 1)
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(out as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        XCTAssertEqual(image.width, 64)
        XCTAssertEqual(image.height, 48)
    }

    func testOwnerScreenshotGivesUpWithoutAFrame() async throws {
        let d = StubDisplay() // never gets a surface
        do {
            _ = try await QEMUOwnerDisplay.screenshot(d, to: tempURL("none"), attempts: 3, retryInterval: 1_000_000)
            XCTFail("expected an error")
        } catch {
            // The last attempt's own reason.
            XCTAssertTrue(error.localizedDescription.contains("no surface yet"), error.localizedDescription)
        }
    }

    func testOwnerResizeWaitsForTheGuest() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        var viewSaw: [(Int, Int)] = []
        d.onResize = { viewSaw.append(($0, $1)) } // the window's handler must keep working
        d.applyResize = { d, w, h in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                d.size = (w, h)
                d.onResize?(w, h)
            }
        }
        let size = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 5)
        XCTAssertEqual(size.0, 1920)
        XCTAssertEqual(size.1, 1080)
        XCTAssertEqual(d.requested.count, 1)
        XCTAssertEqual(viewSaw.count, 1)
    }

    /// spice-vdagent rounds widths down to a multiple of 8, and freezes the display if QEMU offered another.
    func testOwnerResizeAsksForAWidthTheGuestTakes() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        d.applyResize = { d, w, h in d.size = (w, h) }
        let size = try await QEMUOwnerDisplay.resize(d, width: 1500, height: 901, timeout: 5)
        XCTAssertEqual([size.0, size.1], [1496, 901])
        XCTAssertEqual(d.requested.count, 1)
    }

    func testWithdrawnRequestAlsoAsksForAWidthTheGuestTakes() async throws {
        let d = StubDisplay()
        d.size = (1366, 768)
        _ = try? await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.2)
        XCTAssertEqual(d.requested.last.map { [$0.0, $0.1] }, [1360, 768])
    }

    func testOwnerResizeAtTheSizeAlreadyReturnsAtOnce() async throws {
        let d = StubDisplay()
        d.size = (1920, 1080)
        let size = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.1)
        XCTAssertEqual(size.0, 1920)
        XCTAssertEqual(size.1, 1080)
    }

    func testOwnerResizeWithoutGuestAgentTimesOut() async throws {
        let d = StubDisplay() // never resizes, never calls onResize
        d.size = (1280, 800)
        let start = Date()
        do {
            _ = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.3)
            XCTFail("expected an error")
        } catch {
            let m = error.localizedDescription
            XCTAssertTrue(m.contains("1280x800"), m)
            XCTAssertTrue(m.contains("needs spice-vdagent running in the guest"), m)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(QEMUOwnerDisplay.resizeTimeout, 10)
    }

    /// A Windows 3D display that isn't routed (agent missing or too old): the error names the agent
    /// update, with the VM's name when known.
    func testOwnerResizeOfAWindowsGuestNamesTheAgentUpdate() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        for (name, shown) in [("Win 11", "Win 11"), (nil, "<vm>")] as [(String?, String)] {
            do {
                _ = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.2,
                                                      guestOS: .windows, vmName: name)
                XCTFail("expected an error")
            } catch {
                let m = error.localizedDescription
                XCTAssertTrue(m.contains("needs the Vitrine agent 0.5 or later in Windows (update it with `vitrinectl agent install \(shown)`)"), m)
                XCTAssertFalse(m.contains("spice-vdagent"), m)
            }
        }
    }

    /// Routed, the agent is there (the route needs its capability): a display that kept its size
    /// kept its closest mode, which is the answer, not an error.
    func testOwnerResizeThroughTheAgentThatKeepsItsSizeReturnsIt() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        let size = try await QEMUOwnerDisplay.resize(d, width: 1290, height: 805, timeout: 0.3,
                                                     guestOS: .windows, routedThroughAgent: true, vmName: "Win 11")
        XCTAssertEqual([size.0, size.1], [1280, 800])
    }

    /// Through the agent the guest takes its closest mode, rarely the size asked for: a size that
    /// changed from the start and then held for 0.5 s is the answer.
    func testOwnerResizeThroughTheAgentReturnsTheSettledClosestMode() async throws {
        let d = StubDisplay()
        d.size = (1024, 768)
        d.applyResize = { d, _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { d.size = (1280, 720) }   // passing through
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { d.size = (1920, 1200) }  // the closest mode
        }
        let start = Date()
        let size = try await QEMUOwnerDisplay.resize(d, width: 1910, height: 1190, timeout: 5,
                                                     guestOS: .windows, routedThroughAgent: true)
        let took = Date().timeIntervalSince(start)
        XCTAssertEqual([size.0, size.1], [1920, 1200])
        XCTAssertGreaterThanOrEqual(took, 0.75)  // 0.3 s to get there, then held 0.5 s
        XCTAssertLessThan(took, 3)
        XCTAssertEqual(d.requested.map { [$0.0, $0.1] }, [[1910, 1190]])  // nothing withdrawn
    }

    /// Not routed (spice-vdagent): an intermediate size that holds is still not the answer before
    /// the deadline, as before.
    func testOwnerResizeNotThroughTheAgentDoesNotSettleEarly() async throws {
        let d = StubDisplay()
        d.size = (1024, 768)
        d.applyResize = { d, _, _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { d.size = (1920, 1200) } }
        let start = Date()
        let size = try await QEMUOwnerDisplay.resize(d, width: 1910, height: 1190, timeout: 1.2, guestOS: .linux)
        XCTAssertEqual([size.0, size.1], [1920, 1200])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 1.1)
    }

    /// A timed-out request must not stay pending in the client, to be applied whenever an agent
    /// turns up: the last request is the size the display kept.
    func testOwnerResizeTimeoutWithdrawsTheRequest() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        _ = try? await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.2)
        XCTAssertEqual(d.requested.map { [$0.0, $0.1] }, [[1920, 1080], [1280, 800]])
    }

    /// Asking for the size the display has replaces a request still pending from earlier (enter
    /// Coherence on an agent-less guest, then leave it).
    func testOwnerResizeAtTheSizeAlreadyReplacesAPendingRequest() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        _ = try await QEMUOwnerDisplay.resize(d, width: 1280, height: 800, timeout: 0.1)
        XCTAssertEqual(d.requested.map { [$0.0, $0.1] }, [[1280, 800]])
    }

    /// An intermediate size is not the answer: the requested one is.
    func testOwnerResizeWaitsForTheRequestedSize() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        d.applyResize = { d, w, h in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { d.size = (1024, 768) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { d.size = (w, h) }
        }
        let size = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 5)
        XCTAssertEqual([size.0, size.1], [1920, 1080])
    }

    /// A guest that picks another size than asked: at the deadline that size is the answer.
    func testOwnerResizeAcceptsAnotherSizeAtTheDeadline() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        d.applyResize = { d, _, _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { d.size = (1920, 1072) } }
        let size = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.3)
        XCTAssertEqual([size.0, size.1], [1920, 1072])
    }

    /// A display that lost its scanout (0x0) is never a successful resize.
    func testOwnerResizeNeverReportsZeroSize() async throws {
        let d = StubDisplay()
        d.size = (1280, 800)
        d.applyResize = { d, _, _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { d.size = (0, 0) } }
        do {
            let size = try await QEMUOwnerDisplay.resize(d, width: 1920, height: 1080, timeout: 0.3)
            XCTFail("reported \(size) as success")
        } catch {}
    }

    // MARK: setDisplaySize routing

    private func makeBundle(threeD: Bool) throws -> VMBundle {
        let dir = tempURL("d3").appendingPathExtension("vitrinevm")
        var c = VMConfig(name: "d3", guestOS: .linux, cpuCount: 1, memoryMiB: 1024)
        c.display.acceleration3D = threeD
        let b = try VMBundle.create(at: dir, config: c)
        try FileManager.default.createDirectory(at: b.socketDirectory, withIntermediateDirectories: true)
        return b
    }

    private func cleanUp(_ b: VMBundle) {
        try? FileManager.default.removeItem(at: b.socketDirectory)
        try? FileManager.default.removeItem(at: b.url)
    }

    func testSetDisplaySizeOfARunning3DVMAsksTheOwner() async throws {
        let b = try makeBundle(threeD: true)
        defer { cleanUp(b) }
        FileManager.default.createFile(atPath: QEMUSockets(directory: b.socketDirectory).spice.path, contents: nil)
        var seen: [VMControl.Request] = []
        let server = try VMControlServer(bundle: b) { request in
            seen.append(request)
            return VMControl.Response(ok: true, width: request.width, height: request.height)
        }
        defer { server.stop() }
        let size = try await QEMUMachine.setDisplaySize(bundle: b, width: 1920, height: 1080)
        XCTAssertEqual(size.0, 1920)
        XCTAssertEqual(size.1, 1080)
        XCTAssertEqual(seen.map(\.op), [.displaySize])
        XCTAssertEqual(seen.first?.width, 1920)
        XCTAssertEqual(seen.first?.height, 1080)
    }

    func testSetDisplaySizeReportsTheOwnersError() async throws {
        let b = try makeBundle(threeD: true)
        defer { cleanUp(b) }
        FileManager.default.createFile(atPath: QEMUSockets(directory: b.socketDirectory).spice.path, contents: nil)
        let server = try VMControlServer(bundle: b) { _ in
            .failure(VitrineError.unsupported("needs spice-vdagent"))
        }
        defer { server.stop() }
        do {
            _ = try await QEMUMachine.setDisplaySize(bundle: b, width: 1920, height: 1080)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? VitrineError, .unsupported("needs spice-vdagent"))
        }
    }

    /// A 3D toggle saved while a VNC VM runs: the running VM still resizes over VNC.
    func testSetDisplaySizeOfARunningVNCVMIgnoresASaved3DToggle() async throws {
        let b = try makeBundle(threeD: true) // config says 3D, but no spice.sock: this run is VNC
        defer { cleanUp(b) }
        var asked = false
        let server = try VMControlServer(bundle: b) { _ in asked = true; return VMControl.Response(ok: true) }
        defer { server.stop() }
        do {
            _ = try await QEMUMachine.setDisplaySize(bundle: b, width: 1920, height: 1080)
            XCTFail("no VNC socket in this test: expected a connection error")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("3D"), error.localizedDescription)
            if case .unsupported = error as? VitrineError { XCTFail("refused as 3D: \(error)") }
        }
        XCTAssertFalse(asked)
    }

    // MARK: exit cleanup

    func testExitRemovesTheSurfaceID() throws {
        let dir = tempURL("sock")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sockets = QEMUSockets(directory: dir)
        QEMUMachine.writeSurfaceID(42, sockets)
        XCTAssertEqual(QEMUMachine.readSurfaceID(sockets), 42)
        QEMUMachine.removeExitLeftovers(sockets)
        XCTAssertNil(QEMUMachine.readSurfaceID(sockets))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockets.spiceSurfaceIDFile.path))
    }
}
