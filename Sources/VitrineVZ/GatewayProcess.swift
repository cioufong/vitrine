import Foundation
import VitrineCore

/// One running `vitrine-gateway` (gateway/): the only thing the other end of a VM's network adapter is
/// connected to. It gets its settings over a socket, never as arguments, and ends when that socket closes, so it
/// can't outlive this process.
final class GatewayProcess: @unchecked Sendable {
    private let pid: pid_t
    private var control: Int32
    private let lock = NSLock()
    private var ended = false
    private var stopped = false
    private let asking = NSLock()
    private var silent = false
    private var onEnd: (@Sendable () -> Void)?

    struct Settings: Encodable {
        let mac: String
        let route: VMConfig.NetworkConfig.Gateway.Route
        let allow: [String]?
        /// What `granted()` of the gateway before a suspend returned.
        var granted: [String: Int]?
        var wireguard: WireGuard?
        var socks5: SOCKS5?

        struct WireGuard: Encodable {
            let privateKey: String
            let presharedKey: String?
            let address: String
            let dns: [String]
            let publicKey, endpoint: String
            let keepalive, mtu: Int?
        }

        struct SOCKS5: Encodable {
            let server: String
            let username, password: String?
            let dns: String
        }

        init(mac: String, route: VMConfig.NetworkConfig.Gateway.Route, allow: [String]?) {
            self.mac = mac
            self.route = route
            self.allow = allow
        }

        init(_ gateway: VMConfig.NetworkConfig.Gateway, mac: String, secret: GatewaySecret?) throws {
            self.init(mac: mac, route: gateway.route, allow: gateway.allow)
            if let w = gateway.wireguard {
                guard let key = secret?.privateKey else { throw VitrineError.invalidConfig("the VPN's key is missing; choose its WireGuard file again") }
                wireguard = .init(privateKey: key, presharedKey: secret?.presharedKey, address: w.address, dns: w.dns,
                                  publicKey: w.publicKey, endpoint: w.endpoint, keepalive: w.keepalive, mtu: w.mtu)
            }
            if let p = gateway.socks5 {
                guard p.username == nil || secret?.password != nil else { throw VitrineError.invalidConfig("the proxy's password is missing; enter it again") }
                socks5 = .init(server: p.server, username: p.username, password: p.username == nil ? nil : secret?.password, dns: p.dns)
            }
        }
    }

    /// Tests set this; else the program next to this one, or in a checkout's dist folder.
    nonisolated(unsafe) static var program: URL? = nil

    static func locate() -> URL? {
        program ?? BuildLayout.executable(named: "vitrine-gateway")
            ?? BuildLayout.distItem("vitrine-gateway") { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Starts the gateway, and returns it with the VM's end of the wire: a datagram socket, one Ethernet frame each.
    static func start(_ settings: Settings, log: URL) throws -> (GatewayProcess, vmEnd: Int32) {
        guard let exe = locate() else {
            throw VitrineError.backend("vitrine-gateway is missing, and without it this VM has no network; install Vitrine again (in a checkout: scripts/build-gateway.sh)")
        }
        let (ours, theirs) = try UnixSocket.streamPair()
        let vmEnd: Int32, wire: Int32
        do { (vmEnd, wire) = try UnixSocket.datagramPair() } catch {
            close(ours); close(theirs)
            throw error
        }
        for fd in [vmEnd, wire] { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        let started = Result { try spawn(exe, control: theirs, wire: wire, log: log) }
        close(theirs)
        close(wire)
        do {
            let gateway = GatewayProcess(pid: try started.get(), control: ours)
            do {
                try gateway.configure(settings)
            } catch {
                gateway.stop()
                throw error
            }
            return (gateway, vmEnd)
        } catch {
            if case .failure = started { close(ours) }
            close(vmEnd)
            throw error
        }
    }

    private init(pid: pid_t, control: Int32) {
        self.pid = pid
        self.control = control
        Thread.detachNewThread { [self] in
            // Reaped only under the lock: until then the process ID can't be another program's, which `stop` relies on.
            var info = siginfo_t()
            var status: Int32 = 0
            while true {
                while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) < 0 && errno == EINTR {}
                lock.lock()
                // macOS also returns above for a process that is only suspended. It must not be waited for with the lock.
                let r = waitpid(pid, &status, WNOHANG)
                if r == pid || (r < 0 && errno != EINTR) { break }
                lock.unlock()
                usleep(200_000)
            }
            ended = true
            let tell = stopped ? nil : onEnd
            onEnd = nil
            lock.unlock()
            tell?()
        }
    }

    /// Descriptors 0 (settings), 1 (frames) and 2 (messages), and no others.
    private static func spawn(_ exe: URL, control: Int32, wire: Int32, log: URL) throws -> pid_t {
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, control, 0)
        posix_spawn_file_actions_adddup2(&actions, wire, 1)
        posix_spawn_file_actions_addopen(&actions, 2, log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        var argv = [strdup(exe.path), nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let r = posix_spawn(&pid, exe.path, &actions, &attr, &argv, environ)
        guard r == 0 else { throw VitrineError.backend("could not start the VM's network gateway: \(String(cString: strerror(r)))") }
        return pid
    }

    private func configure(_ settings: Settings) throws {
        var line = try JSONEncoder().encode(settings)
        line.append(UInt8(ascii: "\n"))
        var limit = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(control, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(control, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var rest = line[...]
        while !rest.isEmpty {
            let n = rest.withUnsafeBytes { write(control, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw VitrineError.backend("the VM's network gateway ended while starting") }
            rest = rest.dropFirst(n)
        }
        var answer = Data()
        while answer.last != UInt8(ascii: "\n"), answer.count < 4096 {
            var byte: UInt8 = 0
            let n = read(control, &byte, 1)
            if n < 0 && errno == EINTR { continue }
            guard n == 1 else { throw VitrineError.backend("the VM's network gateway didn't start") }
            answer.append(byte)
        }
        let text = String(decoding: answer.dropLast(), as: UTF8.self)
        guard text == "ready" else { throw VitrineError.backend("the VM's network gateway: \(text)") }
    }

    /// The addresses the guest was told for allowed sites, and the seconds each still counts; nil if the gateway doesn't
    /// answer within 2 seconds. It isn't asked again then: a late answer would be taken for the next one.
    func granted() -> [String: Int]? {
        asking.lock()
        defer { asking.unlock() }
        // `stop` must not wait for the answer, nor close the descriptor under it.
        lock.lock()
        let fd = ended || stopped || silent ? -1 : fcntl(control, F_DUPFD_CLOEXEC, 0)
        lock.unlock()
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        silent = true
        let ask = Array("granted\n".utf8), deadline = Date().addingTimeInterval(2)
        guard send(fd, ask, ask.count, 0) == ask.count else { return nil }
        var answer = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        while answer.last != UInt8(ascii: "\n"), answer.count < 1 << 20 {
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let left = deadline.timeIntervalSinceNow
            guard left > 0 else { return nil }
            let polled = poll(&ready, 1, Int32((left * 1000).rounded(.up)))
            if polled < 0 && errno == EINTR { continue }
            guard polled > 0 else { return nil }
            let n = read(fd, &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return nil }
            answer.append(contentsOf: chunk[..<n])
        }
        guard let granted = try? JSONDecoder().decode([String: Int].self, from: answer) else { return nil }
        silent = false
        return granted
    }

    /// Calls `body` once if the gateway ends by itself, also if it already has.
    func whenItEnds(_ body: @escaping @Sendable () -> Void) {
        lock.lock()
        let now = ended && !stopped
        if !ended { onEnd = body }
        lock.unlock()
        if now { body() }
    }

    func killForTest() { kill(pid, SIGKILL) }
    func signalForTest(_ signal: Int32) { kill(pid, signal) }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        stopped = true
        shutdown(control, SHUT_RDWR) // `granted` may be waiting on a copy of it
        close(control)
        // Closing is enough for a healthy one.
        if !ended { kill(pid, SIGTERM) }
    }
}
