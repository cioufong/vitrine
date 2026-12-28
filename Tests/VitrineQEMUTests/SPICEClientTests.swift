import XCTest
import Darwin
import IOSurface
import ImageIO
@testable import VitrineQEMU
import VitrineCore

/// SPICEClient against FakeSPICEServer: GL scanout surfaces handed over in pipes, GL_DRAW flow
/// control, reconnecting to a cached (already read) pipe, input and resize.
final class SPICEClientTests: XCTestCase {
    private var server: FakeSPICEServer!
    private var client: SPICEClient?
    private var pipes: [Int32] = []

    override class func setUp() {
        super.setUp()
        signal(SIGPIPE, SIG_IGN)
    }

    override func setUpWithError() throws {
        server = try FakeSPICEServer()
    }

    override func tearDown() {
        client?.close()
        server.stop()
        for fd in pipes { Darwin.close(fd) }
        super.tearDown()
    }

    private func connect(start: Bool = true) throws -> SPICEClient {
        let c = try SPICEClient(socketPath: server.path, timeout: 3)
        client = c
        if start { c.start() }
        return c
    }

    private func pipe(id: UInt32?) -> (read: Int32, write: Int32) {
        let p = FakeSPICEServer.makePipe(id: id)
        pipes += [p.read, p.write]
        return p
    }

    private func closeWriteEnd(_ p: (read: Int32, write: Int32)) {
        Darwin.close(p.write)
        pipes.removeAll { $0 == p.write }
    }

    /// GL_DRAW and wait for its DRAW_DONE: the display reader has handled everything sent before.
    private func drawAndWait(_ expectedDone: Int, timeout: TimeInterval = 3) -> Bool {
        server.sendDraw()
        return server.waitFor(.display, type: SPICEProtocol.displayGLDrawDone, count: expectedDone, timeout: timeout).count >= expectedDone
    }

    private func id(_ s: IOSurface?) -> UInt32? { s.map { IOSurfaceGetID($0) } }

    // MARK: Display

    func testDrawIsAlwaysAnsweredWithDone() throws {
        let c = try connect()
        let frames = expectation(description: "three frames")
        frames.expectedFulfillmentCount = 3
        frames.assertForOverFulfill = false
        c.onFrame = { r in if r.width > 0 { frames.fulfill() } }
        // Ack window 2: the client must ACK every second message it receives.
        var setAck = Data(); setAck.le(UInt32(9)); setAck.le(UInt32(2))
        server.send(.display, type: SPICEProtocol.setAck, payload: setAck)
        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        server.sendScanout(width: 64, height: 48, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        for _ in 0..<3 { server.sendDraw() }
        let done = server.waitFor(.display, type: SPICEProtocol.displayGLDrawDone, count: 3)
        XCTAssertEqual(done.count, 3)
        wait(for: [frames], timeout: 3)
        XCTAssertEqual(server.waitFor(.display, type: SPICEProtocol.ackSync).first?.payload, setAck.prefix(4))
        XCTAssertGreaterThanOrEqual(server.waitFor(.display, type: SPICEProtocol.ack, count: 2).count, 2)
    }

    func testScanoutSurfaceIsLookedUp() throws {
        let c = try connect()
        let resized = expectation(description: "resize")
        c.onResize = { w, h in if (w, h) == (64, 48) { resized.fulfill() } }
        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        server.sendScanout(width: 64, height: 48, flags: SPICEProtocol.glScanoutFlagY0Top, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        wait(for: [resized], timeout: 3)
        XCTAssertEqual(c.width, 64)
        XCTAssertEqual(c.height, 48)
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(surface))
        XCTAssertTrue(c.supportsResize)

        // A scanout without Y0TOP shows the same surface.
        server.sendScanout(width: 64, height: 48, flags: 0, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        XCTAssertTrue(drawAndWait(1))
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(surface))
    }

    func testResolutionChangeSwitchesSurface() throws {
        let c = try connect()
        let first = expectation(description: "first size"), second = expectation(description: "second size")
        c.onResize = { w, h in
            if (w, h) == (64, 48) { first.fulfill() }
            if (w, h) == (128, 96) { second.fulfill() }
        }
        let a = FakeSPICEServer.makeSurface(width: 64, height: 48)
        let pipeA = pipe(id: IOSurfaceGetID(a))
        server.sendScanout(width: 64, height: 48, pipeFD: pipeA.read)
        wait(for: [first], timeout: 3)
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(a))

        // QEMU closes the old pipe's write end and hands over a new pipe for the new surface.
        closeWriteEnd(pipeA)
        let b = FakeSPICEServer.makeSurface(width: 128, height: 96)
        server.sendScanout(width: 128, height: 96, pipeFD: pipe(id: IOSurfaceGetID(b)).read)
        wait(for: [second], timeout: 3)
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(b))
        XCTAssertEqual(c.width, 128)
        XCTAssertEqual(c.height, 96)
    }

    func testReconnectReusesConsumedPipe() throws {
        let c = try connect()
        let sessionError = expectation(description: "session error reported")
        sessionError.assertForOverFulfill = false
        c.onSessionError = { _ in sessionError.fulfill() }
        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        let p = pipe(id: IOSurfaceGetID(surface))
        server.sendScanout(width: 64, height: 48, pipeFD: p.read)
        XCTAssertTrue(drawAndWait(1))
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(surface))

        // spice-server drops the session; on relink it re-sends its cached pipe fd, whose ID the
        // client already read (the write end is still open: no data, no POLLHUP).
        server.dropConnections()
        wait(for: [sessionError], timeout: 3)
        XCTAssertTrue(server.waitForLink(.inputs, count: 2, timeout: 5), "client did not relink")
        let start = Date()
        server.sendScanout(width: 64, height: 48, pipeFD: p.read)
        XCTAssertTrue(drawAndWait(2, timeout: 1), "display reader hung on the consumed pipe")
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(surface))
        XCTAssertEqual(c.width, 64)
    }

    func testStalePipeIsNotUsed() throws {
        let c = try connect()
        // Write end closed without data: POLLHUP, nothing to read.
        let stale = pipe(id: nil)
        closeWriteEnd(stale)
        server.sendScanout(width: 64, height: 48, pipeFD: stale.read)
        XCTAssertTrue(drawAndWait(1, timeout: 1))
        XCTAssertNil(c.currentSurface)

        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        server.sendScanout(width: 64, height: 48, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        XCTAssertTrue(drawAndWait(2))
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(surface))
    }

    /// QEMU fills the IOSurface top row first (its GL blit flips by !y_0_top; Metal-texture scanouts
    /// are top row first already and copied as they are), so the Y0TOP flag, which describes the
    /// guest's source buffer, must not flip the screenshot.
    func testWritePNGIsTopRowFirstWhateverY0TopSays() throws {
        let c = try connect()
        // Memory row 0 red, last row blue (BGRA bytes).
        let surface = FakeSPICEServer.makeSurface(width: 4, height: 4) { $0 == 0 ? [0, 0, 255, 255] : [255, 0, 0, 255] }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spice-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }

        server.sendScanout(width: 4, height: 4, flags: SPICEProtocol.glScanoutFlagY0Top, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        XCTAssertTrue(drawAndWait(1))
        XCTAssertEqual(try c.writePNG(to: url).0, 4)
        XCTAssertEqual(try topLeftRGB(url), [255, 0, 0])

        // No Y0TOP (what Xorg sends): the surface is still top-down.
        server.sendScanout(width: 4, height: 4, flags: 0, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        XCTAssertTrue(drawAndWait(2))
        let size = try c.writePNG(to: url)
        XCTAssertEqual(size.0, 4)
        XCTAssertEqual(size.1, 4)
        XCTAssertEqual(try topLeftRGB(url), [255, 0, 0])
    }

    func testWritePNGReadsRGBASurfaces() throws {
        let c = try connect()
        // RGBA bytes: red top row, blue below (the gl=es path's surface format).
        let surface = FakeSPICEServer.makeSurface(width: 4, height: 4, pixelFormat: FakeSPICEServer.rgba) {
            $0 == 0 ? [255, 0, 0, 255] : [0, 0, 255, 255]
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spice-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        server.sendScanout(width: 4, height: 4, fourcc: FakeSPICEServer.rgba, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        XCTAssertTrue(drawAndWait(1))
        XCTAssertEqual(try c.writePNG(to: url).0, 4)
        XCTAssertEqual(try topLeftRGB(url), [255, 0, 0])
    }

    func testWritePNGRefusesUnknownPixelFormat() throws {
        let surface = FakeSPICEServer.makeSurface(width: 2, height: 2, pixelFormat: 0x7975_7673)   // 'yuvs'
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("spice-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try writeSurfacePNG(surface, to: url))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        // The surface was unlocked on the error path: it can be locked for writing again.
        XCTAssertEqual(surface.lock(options: [], seed: nil), kIOReturnSuccess)
        surface.unlock(options: [], seed: nil)
    }

    // MARK: Surface ID across clients

    /// A client attaching to a running VM gets spice-server's cached pipe, already read by an
    /// earlier client: seeded with the ID that client saw, it shows the surface at once.
    func testSeededClientUsesSurfaceOnResentPipe() throws {
        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        let c = try SPICEClient(socketPath: server.path, timeout: 3, initialSurfaceID: IOSurfaceGetID(surface))
        client = c
        var reported: [UInt32] = []
        c.onSurfaceID = { reported.append($0) }
        c.start()
        let p = pipe(id: nil)               // open and empty: the ID was consumed by the previous client
        let start = Date()
        server.sendScanout(width: 64, height: 48, pipeFD: p.read)
        XCTAssertTrue(drawAndWait(1, timeout: 1))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1, "waited for data on a consumed pipe")
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(surface))
        // The seed is not a newly read ID.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(reported, [])
    }

    func testSeededClientPrefersIDInPipe() throws {
        let old = FakeSPICEServer.makeSurface(width: 64, height: 48)
        let new = FakeSPICEServer.makeSurface(width: 64, height: 48)
        let c = try SPICEClient(socketPath: server.path, timeout: 3, initialSurfaceID: IOSurfaceGetID(old))
        client = c
        let got = expectation(description: "surface ID reported")
        var reported: [UInt32] = []
        c.onSurfaceID = { reported.append($0); got.fulfill() }
        c.start()
        server.sendScanout(width: 64, height: 48, pipeFD: pipe(id: IOSurfaceGetID(new)).read)
        XCTAssertTrue(drawAndWait(1))
        wait(for: [got], timeout: 3)
        XCTAssertEqual(id(c.currentSurface), IOSurfaceGetID(new))
        XCTAssertEqual(reported, [IOSurfaceGetID(new)])
    }

    func testUnseededClientReportsSurfaceID() throws {
        let c = try connect(start: false)
        let got = expectation(description: "surface ID reported")
        c.onSurfaceID = { if $0 != 0 { got.fulfill() } }
        c.start()
        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        server.sendScanout(width: 64, height: 48, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        wait(for: [got], timeout: 3)
    }

    private func topLeftRGB(_ url: URL) throws -> [UInt8] {
        let src = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // Draw so that the image's top-left pixel lands on the 1x1 context.
        ctx.draw(image, in: CGRect(x: 0, y: -CGFloat(image.height - 1), width: CGFloat(image.width), height: CGFloat(image.height)))
        return Array(px.prefix(3))
    }

    func testCloseStopsReconnecting() throws {
        let c = try connect()
        XCTAssertTrue(server.waitForLink(.inputs))
        c.close()
        server.dropConnections()
        Thread.sleep(forTimeInterval: 1.2)
        XCTAssertFalse(server.waitForLink(.main, count: 2, timeout: 0.1), "relinked after close()")
    }

    // MARK: Main channel: mouse mode, agent, resize

    func testClientMouseModeRequested() throws {
        _ = try connect()
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(server.messages(on: .main).filter { $0.type == SPICEProtocol.mainMouseModeRequest }.map(\.payload),
                       [Data([2, 0])])
    }

    func testNoClientMouseModeWhenUnsupported() throws {
        server.supportedMouseModes = 1
        _ = try connect()
        XCTAssertTrue(server.sync(.main))
        XCTAssertTrue(server.messages(on: .main).filter { $0.type == SPICEProtocol.mainMouseModeRequest }.isEmpty)
    }

    /// Client mouse becomes allowed later (spice-server needs a tablet and a scanout): the server
    /// announces it with MAIN_MOUSE_MODE and the client asks for it then, once.
    func testClientMouseModeRequestedWhenItBecomesAvailable() throws {
        server.supportedMouseModes = 1
        _ = try connect()
        XCTAssertTrue(server.sync(.main))
        let requests = { self.server.messages(on: .main).filter { $0.type == SPICEProtocol.mainMouseModeRequest } }
        XCTAssertTrue(requests().isEmpty)

        server.send(.main, type: SPICEProtocol.mainMouseMode, payload: Data([3, 0, 1, 0]))   // supported 3, current server
        XCTAssertEqual(server.waitFor(.main, type: SPICEProtocol.mainMouseModeRequest).map(\.payload), [Data([2, 0])])
        server.send(.main, type: SPICEProtocol.mainMouseMode, payload: Data([3, 0, 2, 0]))   // now client: nothing to ask
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(requests().count, 1)
    }

    /// A guest reboot: the agent goes away (the server drops agent data until a new AGENT_START)
    /// and comes back.
    func testAgentReconnectRestartsAgent() throws {
        server.agentConnected = true
        let c = try connect()
        XCTAssertNotNil(server.waitFor(.main, type: SPICEProtocol.mainAgentStart).first)
        var err = Data(); err.le(UInt32(0))
        server.send(.main, type: SPICEProtocol.mainAgentDisconnected, payload: err)
        XCTAssertTrue(server.sync(.main))
        c.requestDesktopSize(width: 1280, height: 800)
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(mainTypes(), [SPICEProtocol.mainAgentStart], "agent data sent while the agent was gone")

        var tokens = Data(); tokens.le(UInt32(10))
        server.send(.main, type: SPICEProtocol.mainAgentConnectedTokens, payload: tokens)
        XCTAssertEqual(server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 2).map(\.payload), resizePayloads(1280, 800))
        XCTAssertEqual(mainTypes(), [SPICEProtocol.mainAgentStart, SPICEProtocol.mainAgentStart, SPICEProtocol.mainAgentData, SPICEProtocol.mainAgentData])
    }

    private func mainTypes() -> [UInt16] {
        server.messages(on: .main).map(\.type).filter { [SPICEProtocol.mainAgentStart, SPICEProtocol.mainAgentData].contains($0) }
    }

    private func monitorsPayload(_ w: UInt32, _ h: UInt32) -> Data {
        SPICEProtocol.monitorsConfig(width: w, height: h).dropFirst(6)
    }

    /// What one resize sends: the size for QEMU, then for the guest's spice-vdagent.
    private func resizePayloads(_ w: UInt32, _ h: UInt32) -> [Data] {
        [SPICEProtocol.monitorsConfig(width: w, height: h, forQEMUOnly: true).dropFirst(6), monitorsPayload(w, h)]
    }

    func testResizeSendsMonitorsConfig() throws {
        // Agent attached at INIT: AGENT_START right away, then each request goes out as agent data.
        server.agentConnected = true
        let c = try connect()
        XCTAssertNotNil(server.waitFor(.main, type: SPICEProtocol.mainAgentStart).first)
        c.requestDesktopSize(width: 1024, height: 768)
        let asked = Date()
        let data = server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 2)
        XCTAssertGreaterThan(Date().timeIntervalSince(asked), SPICEClient.modeLeadTime * 0.8, "spice-vdagent was told before the mode is there")
        XCTAssertEqual(data.map(\.payload), resizePayloads(1024, 768))
        XCTAssertEqual(mainTypes(), [SPICEProtocol.mainAgentStart, SPICEProtocol.mainAgentData, SPICEProtocol.mainAgentData])
    }

    /// Sizes that follow each other quickly all go to QEMU; spice-vdagent only gets the last one.
    func testOnlyTheLastOfQuickResizesReachesVDAgent() throws {
        server.agentConnected = true
        let c = try connect()
        c.requestDesktopSize(width: 800, height: 600)
        c.requestDesktopSize(width: 1024, height: 768)
        let data = server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 3)
        XCTAssertEqual(data.map(\.payload), [resizePayloads(800, 600)[0]] + resizePayloads(1024, 768))
        Thread.sleep(forTimeInterval: SPICEClient.modeLeadTime + 0.2)
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(server.messages(on: .main).filter { $0.type == SPICEProtocol.mainAgentData }.count, 3)
    }

    func testResizeWaitsForAgent() throws {
        let c = try connect()
        c.requestDesktopSize(width: 800, height: 600)
        c.requestDesktopSize(width: 1280, height: 800)
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(mainTypes(), [], "agent data sent before the agent started")

        // The guest agent connects later: AGENT_START, then the latest requested size.
        var tokens = Data(); tokens.le(UInt32(10))
        server.send(.main, type: SPICEProtocol.mainAgentConnectedTokens, payload: tokens)
        let data = server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 2)
        XCTAssertEqual(data.map(\.payload), resizePayloads(1280, 800))
        XCTAssertEqual(mainTypes(), [SPICEProtocol.mainAgentStart, SPICEProtocol.mainAgentData, SPICEProtocol.mainAgentData])
    }

    /// Every valid request reaches `onDesktopSizeRequest` (a Windows guest's agent takes it there)
    /// and is kept in `lastRequestedSize`, after the monitors config logic, agent or not.
    func testDesktopSizeRequestHookAndLastRequestedSize() throws {
        let c = try connect()
        XCTAssertNil(c.lastRequestedSize)
        let lock = NSLock()
        var seen: [[Int]] = []
        c.onDesktopSizeRequest = { w, h in lock.lock(); seen.append([w, h]); lock.unlock() }
        c.requestDesktopSize(width: 800, height: 600)
        c.requestDesktopSize(width: 0, height: 600)     // not a size: ignored everywhere
        c.requestDesktopSize(width: 1280, height: -1)
        c.requestDesktopSize(width: 1920, height: 1080)
        lock.lock(); XCTAssertEqual(seen, [[800, 600], [1920, 1080]]); lock.unlock()
        XCTAssertEqual(c.lastRequestedSize.map { [$0.width, $0.height] }, [1920, 1080])

        // Kept once the monitors config went out (unlike the pending size), and without a hook.
        var tokens = Data(); tokens.le(UInt32(10))
        server.send(.main, type: SPICEProtocol.mainAgentConnectedTokens, payload: tokens)
        XCTAssertEqual(server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 2).map(\.payload), resizePayloads(1920, 1080))
        c.onDesktopSizeRequest = nil
        c.requestDesktopSize(width: 1024, height: 768)
        XCTAssertEqual(c.lastRequestedSize.map { [$0.width, $0.height] }, [1024, 768])
        lock.lock(); XCTAssertEqual(seen.count, 2); lock.unlock()
    }

    func testAgentTokensAreRespected() throws {
        server.agentConnected = true
        server.agentTokens = 1
        let c = try connect()
        c.requestDesktopSize(width: 800, height: 600)
        XCTAssertEqual(server.waitFor(.main, type: SPICEProtocol.mainAgentData).count, 1)
        c.requestDesktopSize(width: 1024, height: 768)
        c.requestDesktopSize(width: 1280, height: 800)
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(server.messages(on: .main).filter { $0.type == SPICEProtocol.mainAgentData }.count, 1, "exceeded the agent tokens")

        var one = Data(); one.le(UInt32(1))
        server.send(.main, type: SPICEProtocol.mainServerAgentToken, payload: one)
        XCTAssertEqual(server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 2).count, 2)
        Thread.sleep(forTimeInterval: SPICEClient.modeLeadTime + 0.2)
        XCTAssertTrue(server.sync(.main))
        XCTAssertEqual(server.messages(on: .main).filter { $0.type == SPICEProtocol.mainAgentData }.count, 2, "exceeded the agent tokens")
        server.send(.main, type: SPICEProtocol.mainServerAgentToken, payload: one)
        let data = server.waitFor(.main, type: SPICEProtocol.mainAgentData, count: 3)
        XCTAssertEqual(data.map(\.payload), [resizePayloads(800, 600)[0]] + resizePayloads(1280, 800))
    }

    func testAgentDataFromServerIsReturnedAsTokens() throws {
        server.agentConnected = true
        _ = try connect()
        server.send(.main, type: SPICEProtocol.mainServerAgentData, payload: Data(count: 20))
        XCTAssertEqual(server.waitFor(.main, type: SPICEProtocol.mainAgentToken).first?.payload, Data([1, 0, 0, 0]))
    }

    // MARK: Inputs

    func testKeyAndPointerReachInputsChannel() throws {
        let c = try connect()
        let surface = FakeSPICEServer.makeSurface(width: 64, height: 48)
        server.sendScanout(width: 64, height: 48, pipeFD: pipe(id: IOSurfaceGetID(surface)).read)
        XCTAssertTrue(drawAndWait(1))

        c.key(macKeyCode: 0x00, down: true, keysym: 0x61)    // A: XT 0x1E
        c.key(macKeyCode: 0x3E, down: false, keysym: 0)      // right Control: E0 1D, released
        XCTAssertEqual(server.waitFor(.inputs, type: SPICEProtocol.inputsKeyDown).first?.payload, Data([0x1E, 0, 0, 0]))
        XCTAssertEqual(server.waitFor(.inputs, type: SPICEProtocol.inputsKeyUp).first?.payload, Data([0xE0, 0x9D, 0, 0]))

        c.pointer(x: 10, y: 20, buttons: 1)                  // left held
        c.pointer(x: 500, y: -3, buttons: 4)                 // right held; clamped to 63, 0
        c.pointer(x: 1, y: 2, buttons: 1 | 8)                // wheel up while left held
        c.pointer(x: 1, y: 2, buttons: 16 | 32)              // wheel down; bit 5 (wheel left) dropped
        let positions = server.waitFor(.inputs, type: SPICEProtocol.inputsMousePosition, count: 4)
        XCTAssertEqual(positions.map(\.payload), [
            pos(10, 20, 1), pos(63, 0, 4), pos(1, 2, 1), pos(1, 2, 0),
        ])
        let presses = server.waitFor(.inputs, type: SPICEProtocol.inputsMousePress, count: 2)
        let releases = server.waitFor(.inputs, type: SPICEProtocol.inputsMouseRelease, count: 2)
        XCTAssertEqual(presses.map(\.payload), [Data([4, 1, 0]), Data([5, 0, 0])])
        XCTAssertEqual(releases.map(\.payload), [Data([4, 1, 0]), Data([5, 0, 0])])
        // Order on the wire: position, then press and release of the wheel button.
        let order = server.messages(on: .inputs).map(\.type).filter { (112...114).contains($0) }
        XCTAssertEqual(order, [112, 112, 112, 113, 114, 112, 113, 114])
    }

    private func pos(_ x: UInt32, _ y: UInt32, _ b: UInt16) -> Data {
        SPICEProtocol.mousePosition(x: x, y: y, buttons: b).dropFirst(6)
    }
}
