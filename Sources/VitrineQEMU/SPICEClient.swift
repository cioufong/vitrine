import Foundation
import IOSurface
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import VitrineCore
import VitrineAgentProtocol

/// SPICE client for 3D VMs (QEMU `-spice unix=on,...,gl=core|es`): the guest renders into an
/// IOSurface that QEMU shares by ID (GL_SCANOUT_UNIX: the ID is written into a pipe whose read end
/// arrives as SCM_RIGHTS), and every GL_DRAW is acknowledged so QEMU renders the next frame.
///
/// Threads: one reader per channel (main, display, inputs) and a supervisor that links the
/// channels, waits for the readers, and relinks when a session fails (every 0.5 s for up to 10 s),
/// keeping the surface and `lastSurfaceID`. Callbacks are delivered on the main queue. Input and
/// resize calls write from the caller's thread, serialised per channel.
public final class SPICEClient: @unchecked Sendable {
    public var onFrame: ((Rect) -> Void)?
    public var onResize: ((Int, Int) -> Void)?
    /// A session failed and the client is relinking, or gave up (main queue), for the VM's log.
    public var onSessionError: ((Error) -> Void)?
    /// A surface ID was read from a scanout pipe (main queue), for the owner to keep for clients
    /// that attach later (see `init(socketPath:timeout:initialSurfaceID:)`).
    public var onSurfaceID: ((UInt32) -> Void)?
    /// Every valid `requestDesktopSize`, on the caller's thread, after the monitors config is
    /// queued: for a guest whose display ignores monitors config (Windows with viogpu3d), the
    /// owner passes the size on through its own agent.
    public var onDesktopSizeRequest: (@Sendable (Int, Int) -> Void)? {
        get { state.lock(); defer { state.unlock() }; return _onDesktopSizeRequest }
        set { state.lock(); _onDesktopSizeRequest = newValue; state.unlock() }
    }
    /// The latest valid `requestDesktopSize`, kept (unlike the pending monitors config, which is
    /// cleared once spice-vdagent has it).
    public var lastRequestedSize: (width: Int, height: Int)? {
        state.lock(); defer { state.unlock() }; return _lastRequestedSize
    }

    static let relinkInterval: TimeInterval = 0.5, relinkWindow: TimeInterval = 10
    /// How long a scanout's pipe may take to deliver the surface ID.
    static let pipeTimeoutMs: Int32 = 2000
    /// The same for a seeded client's first pipe, most likely spice-server's cached, already-read one.
    static let seededPipeTimeoutMs: Int32 = 100
    /// Tokens granted to the server for agent data it sends us; one is returned per message.
    static let agentWindow: UInt32 = 10

    /// Guards geometry, the surface, the current session and the open/closed flags.
    private let state = NSLock()
    private var _width = 0, _height = 0
    private var _surface: IOSurface?
    private var _closed = false, running = false
    private var session: Session?
    private var _onDesktopSizeRequest: (@Sendable (Int, Int) -> Void)?
    private var _lastRequestedSize: (width: Int, height: Int)?

    // Display reader only (sessions run one at a time), then the supervisor's final cleanup.
    private var lastSurfaceID: UInt32?
    private var pipeFD: Int32 = -1

    /// Serialises agent decisions with their writes, so AGENT_START precedes any AGENT_DATA.
    private let agentLock = NSLock()
    private var agent = AgentState()

    private let socketPath: String

    public var width: Int { state.lock(); defer { state.unlock() }; return _width }
    public var height: Int { state.lock(); defer { state.unlock() }; return _height }
    public var currentSurface: IOSurface? { state.lock(); defer { state.unlock() }; return _surface }
    /// Monitors config goes to the guest's spice-vdagent once one is attached; until then the
    /// latest request waits.
    public var supportsResize: Bool { true }
    private var closed: Bool { state.lock(); defer { state.unlock() }; return _closed }
    private var currentSession: Session? { state.lock(); defer { state.unlock() }; return session }

    /// Links main, then display (GL_SCANOUT cap, then display INIT), then inputs.
    /// - Parameter initialSurfaceID: the ID an earlier client read from QEMU's current scanout
    ///   pipe. spice-server hands a new client its cached pipe, already read, so without it the
    ///   screen stays blank until the guest changes resolution.
    public init(socketPath: String, timeout: TimeInterval = 20, initialSurfaceID: UInt32? = nil, giveUp: (() -> Bool)? = nil) throws {
        self.socketPath = socketPath
        lastSurfaceID = initialSurfaceID
        session = try establishSession(connectTimeout: timeout, giveUp: giveUp)
    }

    deinit { close() }

    public func start() {
        state.lock()
        let run = !_closed && !running
        if run { running = true }
        state.unlock()
        guard run else { return }
        let t = Thread { [self] in supervise() }
        t.name = "vitrine.spice"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Stops the client. Sockets are shut down here and closed once their readers have exited.
    public func close() {
        state.lock()
        let was = _closed
        _closed = true
        let s = session, r = running
        state.unlock()
        guard !was else { return }
        s?.shutdownAll()
        if !r { s?.closeAll() }
    }

    // MARK: Sessions

    private func supervise() {
        var current = currentSession
        while let s = current {
            let error = run(s)
            s.closeAll()
            guard !closed else { break }
            DispatchQueue.main.async { self.onSessionError?(error) }
            current = relink()
            if current == nil, !closed {
                let e = VitrineError.io("SPICE display: could not reconnect within \(Int(Self.relinkWindow)) s")
                DispatchQueue.main.async { self.onSessionError?(e) }
            }
        }
        if pipeFD >= 0 { Darwin.close(pipeFD); pipeFD = -1 }
        // The last session's sockets are closed: never hand them to another start().
        state.lock(); running = false; session = nil; state.unlock()
    }

    /// Runs the three readers until one fails; returns that failure.
    private func run(_ s: Session) -> Error {
        let group = DispatchGroup()
        let lock = NSLock()
        var first: Error?
        let readers: [(String, () throws -> Void)] = [
            ("main", { try self.readMain(s.main) }),
            ("display", { try self.readDisplay(s.display) }),
            ("inputs", { while true { _ = try s.inputs.nextMessage() } }),
        ]
        for (name, body) in readers {
            group.enter()
            let t = Thread {
                do { try body() } catch {
                    lock.lock(); if first == nil { first = error }; lock.unlock()
                }
                s.shutdownAll()
                group.leave()
            }
            t.name = "vitrine.spice.\(name)"
            t.qualityOfService = .userInteractive
            t.start()
        }
        group.wait()
        return first ?? VitrineError.io("SPICE connection closed")
    }

    private func relink() -> Session? {
        let deadline = Date().addingTimeInterval(Self.relinkWindow)
        while !closed && Date() < deadline {
            Thread.sleep(forTimeInterval: Self.relinkInterval)
            guard !closed, let s = try? establishSession(connectTimeout: nil) else { continue }
            state.lock()
            let wasClosed = _closed
            if !wasClosed { session = s }
            state.unlock()
            if wasClosed { s.shutdownAll(); s.closeAll(); return nil }
            // A request made while relinking went to the old socket and is still pending.
            agentLock.lock(); flushResizeLocked(on: s.main); agentLock.unlock()
            return s
        }
        return nil
    }

    private func establishSession(connectTimeout: TimeInterval?, giveUp: (() -> Bool)? = nil) throws -> Session {
        var opened: [SPICESocket] = []
        do {
            let main = try SPICESocket.link(path: socketPath, channel: .main, connectionID: 0,
                                            caps: SPICEProtocol.mainCapAgentConnectedTokens, connectTimeout: connectTimeout, giveUp: giveUp)
            opened.append(main)
            var initMessage: SPICEProtocol.MainInit?
            while initMessage == nil {
                let m = try main.nextMessage()
                if m.type == SPICEProtocol.mainInit { initMessage = try SPICEProtocol.MainInit(m.payload) }
            }
            let info = initMessage!
            try main.send(SPICEProtocol.attachChannelsMessage())
            try requestClientMouse(supported: info.supportedMouseModes, current: info.currentMouseMode, on: main)
            agentLock.lock()
            agent.reset(connected: info.agentConnected, tokens: info.agentTokens)
            if info.agentConnected { startAgentLocked(on: main) }
            agentLock.unlock()

            let display = try SPICESocket.link(path: socketPath, channel: .display, connectionID: info.sessionID,
                                               caps: SPICEProtocol.displayCapGLScanout, connectTimeout: 3)
            opened.append(display)
            try display.send(SPICEProtocol.displayInitMessage())
            let inputs = try SPICESocket.link(path: socketPath, channel: .inputs, connectionID: info.sessionID,
                                              caps: 0, connectTimeout: 3)
            opened.append(inputs)
            for s in opened { s.setReadTimeout(nil) }
            return Session(main: main, display: display, inputs: inputs)
        } catch {
            for s in opened { s.shutdown(); s.close() }
            throw error
        }
    }

    // MARK: Main channel

    private func readMain(_ main: SPICESocket) throws {
        while true {
            let (type, payload) = try main.nextMessage()
            switch type {
            case SPICEProtocol.mainMouseMode:
                let m = try SPICEProtocol.MouseMode(payload)
                try requestClientMouse(supported: UInt32(m.supported), current: UInt32(m.current), on: main)
            case SPICEProtocol.mainAgentConnected:
                agentLock.lock(); agent.connected = true; agent.tokens = agent.initialTokens
                startAgentLocked(on: main); agentLock.unlock()
            case SPICEProtocol.mainAgentConnectedTokens:
                guard payload.count >= 4 else { throw SPICEProtocolError.truncated("agent connected tokens") }
                agentLock.lock(); agent.connected = true; agent.tokens = payload.le32(0)
                startAgentLocked(on: main); agentLock.unlock()
            case SPICEProtocol.mainAgentDisconnected:
                agentLock.lock(); agent.connected = false; agent.started = false; agent.tokens = 0; agentLock.unlock()
            case SPICEProtocol.mainServerAgentToken:
                guard payload.count >= 4 else { throw SPICEProtocolError.truncated("agent token") }
                agentLock.lock(); agent.tokens &+= payload.le32(0); flushResizeLocked(on: main); agentLock.unlock()
            case SPICEProtocol.mainServerAgentData:
                // Not used, but the server stops reading the guest agent unless tokens come back.
                try main.send(SPICEProtocol.agentToken(count: 1))
            default:
                break
            }
        }
    }

    /// Client mouse mode makes spice-server honour MOUSE_POSITION (absolute coordinates).
    private func requestClientMouse(supported: UInt32, current: UInt32, on main: SPICESocket) throws {
        let client = UInt32(SPICEProtocol.mouseModeClient)
        guard supported & client != 0, current & client == 0 else { return }
        try main.send(SPICEProtocol.mouseModeRequest(mode: SPICEProtocol.mouseModeClient))
    }

    private struct AgentState {
        var connected = false, started = false
        var tokens: UInt32 = 0, initialTokens: UInt32 = 0
        /// The latest requested size not yet sent.
        var pendingSize: (width: UInt32, height: UInt32)?
        /// The latest size QEMU was told; spice-vdagent gets it once `modeLeadTime` has passed.
        var announcedSize: (width: UInt32, height: UInt32)?
        var announcedAt = DispatchTime(uptimeNanoseconds: 0)

        mutating func reset(connected: Bool, tokens: UInt32) {
            self.connected = connected; started = false; self.tokens = tokens; initialTokens = tokens
        }
    }

    /// AGENT_START once per agent connection (spice-server drops agent data before it), then any
    /// pending resize. Caller holds `agentLock`.
    private func startAgentLocked(on main: SPICESocket) {
        if !agent.started {
            guard (try? main.send(SPICEProtocol.agentStart(tokens: Self.agentWindow))) != nil else { return }
            agent.started = true
        }
        flushResizeLocked(on: main)
    }

    /// How long QEMU's new mode gets to reach the guest's X server (it took under 0.1 s).
    static let modeLeadTime: TimeInterval = 0.5

    /// Sends a size to QEMU first and `modeLeadTime` later to spice-vdagent. Told at the same time,
    /// spice-vdagent finds no mode of that size yet and makes its own, whose clock is 1000 times too
    /// slow (0.23): with Linux 6.19 or later the guest's display then freezes. Caller holds `agentLock`.
    private func flushResizeLocked(on main: SPICESocket) {
        guard agent.started, agent.tokens > 0 else { return }
        if let size = agent.pendingSize {
            guard (try? main.send(SPICEProtocol.monitorsConfig(width: size.width, height: size.height, forQEMUOnly: true))) != nil else { return }
            agent.tokens -= 1
            agent.pendingSize = nil
            agent.announcedSize = size
            agent.announcedAt = .now()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: agent.announcedAt + Self.modeLeadTime) { [weak self] in
                guard let self, let main = self.currentSession?.main else { return }
                self.agentLock.lock(); self.flushResizeLocked(on: main); self.agentLock.unlock()
            }
        } else if let size = agent.announcedSize, .now() >= agent.announcedAt + Self.modeLeadTime {
            guard (try? main.send(SPICEProtocol.monitorsConfig(width: size.width, height: size.height))) != nil else { return }
            agent.tokens -= 1
            agent.announcedSize = nil
        }
    }

    /// Sends client monitors configs through the guest agent (see `flushResizeLocked`); waits for the agent (and for agent
    /// tokens) if needed, keeping only the latest size. Then tells `onDesktopSizeRequest`.
    public func requestDesktopSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        let main = currentSession?.main
        agentLock.lock()
        agent.pendingSize = (UInt32(clamping: width), UInt32(clamping: height))
        if let main { flushResizeLocked(on: main) }
        agentLock.unlock()
        state.lock()
        _lastRequestedSize = (width, height)
        let hook = _onDesktopSizeRequest
        state.unlock()
        hook?(width, height)
    }

    // MARK: Display channel

    private func readDisplay(_ display: SPICESocket) throws {
        while true {
            let (type, payload) = try display.nextMessage()
            switch type {
            case SPICEProtocol.displayGLScanoutUnix:
                try handleScanout(payload, on: display)
            case SPICEProtocol.displayGLDraw:
                // Always answered, surface or not: QEMU waits for it before rendering again.
                try display.send(SPICEProtocol.glDrawDoneMessage())
                let r = fullRect
                DispatchQueue.main.async { self.onFrame?(r) }
            default:
                break
            }
        }
    }

    private var fullRect: Rect { Rect(x: 0, y: 0, width: Double(width), height: Double(height)) }

    private func handleScanout(_ payload: Data, on display: SPICESocket) throws {
        let scanout = try SPICEProtocol.GLScanout(payload)
        guard try display.readRaw(1).first == UInt8(ascii: "@") else {
            throw VitrineError.protocolError("SPICE GL scanout without its fd marker")
        }
        var id: UInt32?
        if let fd = display.takeFD() {
            // spice-server re-sends its cached pipe to a relinking client; the ID in it was read
            // already. The same pipe, empty and open, means "the surface you have".
            let samePipe = pipeFD >= 0 && Self.samePipe(fd, pipeFD)
            // Seeded and no pipe yet: the first one is probably the cached pipe read by an earlier
            // client; a short wait still catches an ID QEMU writes just after sending the fd.
            let seeded = pipeFD < 0 && lastSurfaceID != nil
            if pipeFD >= 0 { Darwin.close(pipeFD) }
            pipeFD = fd
            let timeout = samePipe ? 0 : seeded ? Self.seededPipeTimeoutMs : Self.pipeTimeoutMs
            switch Self.readSurfaceID(fd, timeoutMs: timeout) {
            case .id(let v):
                id = v
                DispatchQueue.main.async { self.onSurfaceID?(v) }
            case .stale: id = nil                // superseded scanout: wait for the next one
            case .empty: id = lastSurfaceID
            }
        }
        lastSurfaceID = id
        let surface = id.flatMap { IOSurfaceLookup($0) }
        let w = Int(scanout.width), h = Int(scanout.height)
        state.lock()
        let resized = w != _width || h != _height
        _width = w; _height = h; _surface = surface
        state.unlock()
        if resized { DispatchQueue.main.async { self.onResize?(w, h) } }
        let r = fullRect
        DispatchQueue.main.async { self.onFrame?(r) }
    }

    enum PipeRead: Equatable { case id(UInt32), stale, empty }

    /// Never blocks: polls up to `timeoutMs`, then a non-blocking read decides. 4 bytes → the ID;
    /// end of file (write end closed, no data) → stale; nothing yet → empty.
    static func readSurfaceID(_ fd: Int32, timeoutMs: Int32) -> PipeRead {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while poll(&p, 1, timeoutMs) < 0 && errno == EINTR {}
        var value: UInt32 = 0
        let n = withUnsafeMutableBytes(of: &value) { read(fd, $0.baseAddress, 4) }
        if n == 4 { return .id(UInt32(littleEndian: value)) }
        return n == 0 ? .stale : .empty
    }

    static func samePipe(_ a: Int32, _ b: Int32) -> Bool {
        var sa = stat(), sb = stat()
        guard fstat(a, &sa) == 0, fstat(b, &sb) == 0 else { return false }
        return sa.st_ino != 0 && sa.st_ino == sb.st_ino && sa.st_dev == sb.st_dev
    }

    /// Writes the current surface as PNG. The surface is always top row first, whatever the
    /// scanout's Y0TOP flag says: that flag describes the guest's source buffer, and QEMU's
    /// spice_iosurface_blit already flips it into the IOSurface when needed.
    public func writePNG(to url: URL) throws -> (Int, Int) {
        state.lock(); let surface = _surface; state.unlock()
        guard let surface else { throw VitrineError.backend("the display has no surface yet") }
        return try writeSurfacePNG(surface, to: url)
    }

    // MARK: Inputs channel

    /// Pointer in surface pixels with an RFB-style mask: bits 0–2 left/middle/right (the same bits
    /// as SPICE's button mask), 3/4 wheel up/down (sent as a press and release of that button),
    /// 5/6 horizontal wheel (SPICE has none; dropped).
    public func pointer(x: Int, y: Int, buttons: UInt8) {
        guard let inputs = currentSession?.inputs else { return }
        let (w, h) = (width, height)
        let held = UInt16(buttons & 0x07)
        var m = SPICEProtocol.mousePosition(x: UInt32(max(0, min(x, w - 1))), y: UInt32(max(0, min(y, h - 1))), buttons: held)
        for (bit, button) in [(UInt8(8), SPICEProtocol.mouseButtonIDUp), (16, SPICEProtocol.mouseButtonIDDown)] where buttons & bit != 0 {
            m += SPICEProtocol.mousePress(button: button, buttons: held) + SPICEProtocol.mouseRelease(button: button, buttons: held)
        }
        try? inputs.send(m)
    }

    /// Key by macOS virtual key code, sent as its XT scancode (the keysym is unused: SPICE is scancode-only).
    public func key(macKeyCode: UInt16, down: Bool, keysym: UInt32) {
        guard let scancode = XTScancodes.fromMac[macKeyCode], let inputs = currentSession?.inputs else { return }
        try? inputs.send(down ? SPICEProtocol.keyDown(scancode: scancode) : SPICEProtocol.keyUp(scancode: scancode))
    }
}

private final class Session {
    let main, display, inputs: SPICESocket
    init(main: SPICESocket, display: SPICESocket, inputs: SPICESocket) {
        self.main = main; self.display = display; self.inputs = inputs
    }
    func shutdownAll() { for s in [main, display, inputs] { s.shutdown() } }
    func closeAll() { for s in [main, display, inputs] { s.close() } }
}

/// One SPICE channel connection: link handshake, mini-header messages with SET_ACK/PING handled,
/// and fds received as SCM_RIGHTS queued in order. Reads happen on one thread; writes from any.
final class SPICESocket {
    private let fd: Int32
    private let writeLock = NSLock()
    private var fdClosed = false
    private var reader = SPICEProtocol.MessageReader()
    private var fds: [Int32] = []
    private var buffer = [UInt8](repeating: 0, count: 1 << 16)
    private var ackWindow: UInt32 = 0, ackCount: UInt32 = 0

    private init(fd: Int32) { self.fd = fd }

    static func link(path: String, channel: SPICEChannel, connectionID: UInt32, caps: UInt32,
                     connectTimeout: TimeInterval?, giveUp: (() -> Bool)? = nil) throws -> SPICESocket {
        let s = SPICESocket(fd: try UnixSocket.connect(path: path, timeout: connectTimeout, giveUp: giveUp))
        do {
            s.setReadTimeout(5)
            try s.send(SPICEProtocol.linkMessage(channel: channel, connectionID: connectionID, channelCaps: caps))
            let header = try SPICEProtocol.parseLinkHeader(s.readRaw(16))
            let reply = try SPICEProtocol.parseLinkReply(s.readRaw(Int(header.size)))
            guard reply.error == 0 else { throw VitrineError.protocolError("SPICE link refused (\(reply.error))") }
            try s.send(SPICEProtocol.encryptedPassword(publicKeyDER: reply.publicKeyDER))
            let result = try SPICEProtocol.linkResult(s.readRaw(4))
            guard result == 0 else { throw VitrineError.protocolError("SPICE link failed (\(result))") }
            return s
        } catch {
            s.close()
            throw error
        }
    }

    func setReadTimeout(_ seconds: Int?) {
        var tv = timeval(tv_sec: seconds ?? 0, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    func send(_ data: Data) throws {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !fdClosed, UnixSocket.writeAll(fd, data) else { throw VitrineError.io("SPICE write failed") }
    }

    /// The next message, after answering SET_ACK (ACK_SYNC) and PING (PONG) and acknowledging
    /// every `window` messages, as spice-server counts every message it sends.
    func nextMessage() throws -> (type: UInt16, payload: Data) {
        while true {
            guard let m = try reader.next() else { try fill(); continue }
            if m.type == SPICEProtocol.setAck {
                ackWindow = try SPICEProtocol.setAckWindow(m.payload)
                ackCount = 0
                try send(SPICEProtocol.ackSync(setAck: m.payload))
            }
            ackCount += 1
            if ackWindow > 0 && ackCount >= ackWindow {
                ackCount = 0
                try send(SPICEProtocol.ackMessage())
            }
            switch m.type {
            case SPICEProtocol.setAck: continue
            case SPICEProtocol.ping: try send(SPICEProtocol.pong(ping: m.payload))
            default: return m
            }
        }
    }

    func readRaw(_ count: Int) throws -> Data {
        while true {
            if let d = reader.take(count) { return d }
            try fill()
        }
    }

    /// The oldest fd received and not yet taken.
    func takeFD() -> Int32? { fds.isEmpty ? nil : fds.removeFirst() }

    /// One recvmsg: bytes to the reader, SCM_RIGHTS fds to the queue (cmsghdr parsed by hand,
    /// Darwin aligns to 4 bytes).
    private func fill() throws {
        var control = [UInt8](repeating: 0, count: 512)
        var received: [Int32] = []
        let n: Int = buffer.withUnsafeMutableBytes { b in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: b.baseAddress, iov_len: b.count)
                return withUnsafeMutablePointer(to: &iov) { iovp -> Int in
                    var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                     msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    var r: Int
                    repeat { r = recvmsg(fd, &msg, 0) } while r < 0 && errno == EINTR
                    var off = 0
                    let total = Int(msg.msg_controllen)
                    while r >= 0 && off + 12 <= total {
                        let len = Int(c.load(fromByteOffset: off, as: UInt32.self))
                        let level = c.load(fromByteOffset: off + 4, as: Int32.self)
                        let type = c.load(fromByteOffset: off + 8, as: Int32.self)
                        guard len >= 12, off + len <= total else { break }
                        if level == SOL_SOCKET && type == SCM_RIGHTS {
                            for i in 0..<(len - 12) / 4 { received.append(c.load(fromByteOffset: off + 12 + i * 4, as: Int32.self)) }
                        }
                        off += (len + 3) & ~3
                    }
                    return r
                }
            }
        }
        for f in received { _ = fcntl(f, F_SETFD, FD_CLOEXEC) }
        fds += received
        if n > 0 { reader.append(Data(buffer[0..<n])); return }
        throw VitrineError.io(n == 0 ? "SPICE connection closed" : "SPICE read failed: \(String(cString: strerror(errno)))")
    }

    func shutdown() {
        writeLock.lock(); defer { writeLock.unlock() }
        if !fdClosed { Darwin.shutdown(fd, SHUT_RDWR) }
    }

    /// Closes the socket and any fds never taken. Only once its reader has stopped.
    func close() {
        writeLock.lock(); defer { writeLock.unlock() }
        guard !fdClosed else { return }
        fdClosed = true
        Darwin.close(fd)
        for f in fds { Darwin.close(f) }
        fds = []
    }
}

private extension Data {
    func le32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
