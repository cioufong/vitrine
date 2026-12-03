import Foundation
import Darwin
import IOSurface
import Security
@testable import VitrineQEMU
import VitrineCore

/// In-process SPICE server for SPICEClientTests: accepts links on a unix socket (any channel, any
/// number of times), answers MAIN with INIT, records every message clients send, and lets a test
/// push messages, including GL_SCANOUT_UNIX with a pipe fd passed as SCM_RIGHTS on the `@` byte,
/// the way spice-server does.
final class FakeSPICEServer: @unchecked Sendable {
    struct Message {
        let channel: SPICEChannel
        let type: UInt16
        let payload: Data
    }

    let path: String
    let sessionID: UInt32 = 0x5EC1_0001
    /// INIT fields (set before the client connects).
    var agentConnected = false
    var supportedMouseModes: UInt32 = 3
    var currentMouseMode: UInt32 = 1
    var agentTokens: UInt32 = 10

    private let listener: Int32
    private let cond = NSCondition()
    private var messages: [Message] = []
    private var current: [SPICEChannel: Int32] = [:]
    private var linkCounts: [SPICEChannel: Int] = [:]
    private var open: [Int32] = []
    private var stopped = false

    init() throws {
        path = NSTemporaryDirectory() + "spice-\(UUID().uuidString.prefix(8)).sock"
        listener = try UnixSocket.listen(path: path)
        let t = Thread { [self] in acceptLoop() }
        t.start()
    }

    func stop() {
        cond.lock(); stopped = true; let fds = open; open = []; cond.unlock()
        for fd in fds { shutdown(fd, SHUT_RDWR) }
        shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        unlink(path)
    }

    // MARK: Test API

    func messages(on channel: SPICEChannel) -> [Message] {
        cond.lock(); defer { cond.unlock() }
        return messages.filter { $0.channel == channel }
    }

    /// Waits until `count` messages of `type` arrived on `channel`; returns them (possibly fewer on timeout).
    @discardableResult
    func waitFor(_ channel: SPICEChannel, type: UInt16, count: Int = 1, timeout: TimeInterval = 3) -> [Message] {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        while true {
            let found = messages.filter { $0.channel == channel && $0.type == type }
            if found.count >= count || !cond.wait(until: deadline) { return found }
        }
    }

    /// Waits until `channel` has been linked `count` times.
    func waitForLink(_ channel: SPICEChannel, count: Int = 1, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock(); defer { cond.unlock() }
        while (linkCounts[channel] ?? 0) < count {
            if !cond.wait(until: deadline) { return (linkCounts[channel] ?? 0) >= count }
        }
        return true
    }

    func send(_ channel: SPICEChannel, _ data: Data) {
        cond.lock(); let fd = current[channel]; cond.unlock()
        if let fd { _ = UnixSocket.writeAll(fd, data) }
    }

    func send(_ channel: SPICEChannel, type: UInt16, payload: Data = Data()) {
        send(channel, SPICEProtocol.frame(type: type, payload: payload))
    }

    /// A round trip on `channel`: PING, then wait for the client's PONG. Everything the client
    /// wrote before handling the PING has been recorded once this returns true.
    func sync(_ channel: SPICEChannel) -> Bool {
        cond.lock(); let before = messages.filter { $0.channel == channel && $0.type == SPICEProtocol.pong }.count; cond.unlock()
        var p = Data()
        p.le(UInt32(before + 1)); p.le(UInt64(0))
        send(channel, type: SPICEProtocol.ping, payload: p)
        return waitFor(channel, type: SPICEProtocol.pong, count: before + 1).count > before
    }

    /// GL_SCANOUT_UNIX followed by the `@` byte carrying `pipeFD` (SCM_RIGHTS). `fourcc` is the
    /// IOSurface pixel format, as QEMU sends it ('BGRA', or 'RGBA' on the gl=es path).
    func sendScanout(width: UInt32, height: UInt32, flags: UInt32 = SPICEProtocol.glScanoutFlagY0Top,
                     fourcc: UInt32 = FakeSPICEServer.bgra, pipeFD: Int32) {
        var p = Data()
        p.le(width); p.le(height); p.le(width * 4); p.le(fourcc); p.le(flags)
        cond.lock(); let fd = current[.display]; cond.unlock()
        guard let fd else { return }
        _ = UnixSocket.writeAll(fd, SPICEProtocol.frame(type: SPICEProtocol.displayGLScanoutUnix, payload: p))
        Self.sendByte(UInt8(ascii: "@"), withFD: pipeFD, on: fd)
    }

    /// GL_DRAW (x, y, w, h) for the full surface.
    func sendDraw() {
        var p = Data()
        p.le(UInt32(0)); p.le(UInt32(0)); p.le(UInt32(64)); p.le(UInt32(48))
        send(.display, type: SPICEProtocol.displayGLDraw, payload: p)
    }

    /// Closes every client connection, as QEMU does when spice-server drops a session.
    func dropConnections() {
        cond.lock(); let fds = open; open = []; current = [:]; cond.unlock()
        for fd in fds { shutdown(fd, SHUT_RDWR) }
    }

    // MARK: Server

    private func acceptLoop() {
        while true {
            let fd = accept(listener, nil, nil)
            if fd < 0 {
                cond.lock(); let done = stopped; cond.unlock()
                if done || errno != EINTR { return }
                continue
            }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            let t = Thread { [self] in serve(fd) }
            t.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer { Darwin.close(fd) }
        guard let header = readExact(fd, 16), header.prefix(4) == SPICEProtocol.magic else { return }
        let size = Int(header.u32(12))
        guard let mess = readExact(fd, size), let channel = SPICEChannel(rawValue: mess[mess.startIndex + 4]) else { return }
        var reply = Data()
        reply.le(UInt32(0)); reply.append(Self.publicKey)
        reply.le(UInt32(1)); reply.le(UInt32(0)); reply.le(UInt32(4 + 162 + 12)); reply.le(SPICEProtocol.commonCapMiniHeader)
        var out = SPICEProtocol.magic
        out.le(UInt32(2)); out.le(UInt32(2)); out.le(UInt32(reply.count))
        guard UnixSocket.writeAll(fd, out + reply), readExact(fd, 128) != nil else { return }
        cond.lock()
        if stopped { cond.unlock(); return }
        current[channel] = fd
        open.append(fd)
        linkCounts[channel, default: 0] += 1
        cond.broadcast()
        cond.unlock()
        var result = Data(); result.le(UInt32(0))
        _ = UnixSocket.writeAll(fd, result)
        if channel == .main {
            var i = Data()
            i.le(sessionID); i.le(UInt32(1)); i.le(supportedMouseModes); i.le(currentMouseMode)
            i.le(UInt32(agentConnected ? 1 : 0)); i.le(agentTokens); i.le(UInt32(0)); i.le(UInt32(0))
            _ = UnixSocket.writeAll(fd, SPICEProtocol.frame(type: SPICEProtocol.mainInit, payload: i))
        }
        while let h = readExact(fd, 6) {
            let type = UInt16(h[h.startIndex]) | UInt16(h[h.startIndex + 1]) << 8
            guard let payload = readExact(fd, Int(h.u32(2))) else { break }
            cond.lock(); messages.append(Message(channel: channel, type: type, payload: payload)); cond.broadcast(); cond.unlock()
        }
    }

    private func readExact(_ fd: Int32, _ count: Int) -> Data? {
        var out = Data(capacity: count)
        var buf = [UInt8](repeating: 0, count: max(count, 1))
        while out.count < count {
            let n = read(fd, &buf, count - out.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return nil }
            out.append(contentsOf: buf[0..<n])
        }
        return out
    }

    /// Sends one byte with `fd` attached as SCM_RIGHTS (cmsghdr built by hand: Swift lacks CMSG_*).
    static func sendByte(_ byte: UInt8, withFD passed: Int32, on socket: Int32) {
        var data = byte
        var control = [UInt8](repeating: 0, count: 16)     // CMSG_SPACE(sizeof(int)) on Darwin
        control.withUnsafeMutableBytes { c in
            c.storeBytes(of: UInt32(16), toByteOffset: 0, as: UInt32.self)          // cmsg_len = CMSG_LEN(4)
            c.storeBytes(of: Int32(SOL_SOCKET), toByteOffset: 4, as: Int32.self)
            c.storeBytes(of: Int32(SCM_RIGHTS), toByteOffset: 8, as: Int32.self)
            c.storeBytes(of: passed, toByteOffset: 12, as: Int32.self)
        }
        withUnsafeMutableBytes(of: &data) { d in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: d.baseAddress, iov_len: 1)
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                     msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    _ = sendmsg(socket, &msg, 0)
                }
            }
        }
    }

    /// X.509 SubjectPublicKeyInfo DER of a 1024-bit RSA key (what spice-server sends).
    static let publicKey: Data = {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 1024]
        let priv = SecKeyCreateRandomKey(attrs as CFDictionary, nil)!
        let pkcs1 = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(priv)!, nil)! as Data
        let prefix: [UInt8] = [0x30, 0x81, 0x9f, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01,
                               0x01, 0x01, 0x05, 0x00, 0x03, 0x81, 0x8d, 0x00]
        return Data(prefix) + pkcs1
    }()

    // MARK: Fixtures

    static let bgra: UInt32 = 0x4247_5241, rgba: UInt32 = 0x5247_4241   // 'BGRA', 'RGBA'

    /// A global IOSurface (so IOSurfaceLookup finds it by ID) in `pixelFormat`, each pixel's four
    /// bytes in memory order from `fill`.
    static func makeSurface(width: Int, height: Int, pixelFormat: UInt32 = bgra,
                            fill: (_ row: Int) -> [UInt8] = { _ in [0, 0, 0, 255] }) -> IOSurface {
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width, .height: height, .bytesPerElement: 4, .pixelFormat: pixelFormat,
            IOSurfacePropertyKey(rawValue: "IOSurfaceIsGlobal"): true,
        ]
        let s = IOSurface(properties: props)!
        s.lock(options: [], seed: nil)
        let base = s.baseAddress.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let px = fill(y)
            for x in 0..<width { for c in 0..<4 { base[y * s.bytesPerRow + x * 4 + c] = px[c] } }
        }
        s.unlock(options: [], seed: nil)
        return s
    }

    /// A pipe holding `id` (as QEMU writes it); returns (read end, write end).
    static func makePipe(id: UInt32?) -> (read: Int32, write: Int32) {
        var fds: [Int32] = [0, 0]
        precondition(pipe(&fds) == 0)
        if var v = id?.littleEndian { _ = withUnsafeBytes(of: &v) { write(fds[1], $0.baseAddress, 4) } }
        return (fds[0], fds[1])
    }
}

extension Data {
    mutating func le<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }

    func u32(_ offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
