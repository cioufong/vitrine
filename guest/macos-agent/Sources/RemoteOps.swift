import Foundation
import Darwin
import VitrineAgentProtocol

/// Runs commands and copies files for the host ("exec", "fileCopy"). Requests arrive and `send`
/// is called on the main thread; the work runs on background queues. Mirrors the Linux and
/// Windows agent (guest/linux-agent/agent/remote.go).
final class MacRemoteOps {
    static let maxExecs = 4
    static let maxTransfers = 2
    /// Chunks a pull sends ahead of the host's acks.
    static let pullWindow: Int64 = 4
    /// Received chunks that may wait to be written; a host that sends more broke flow control.
    static let pushQueue = 8
    static let maxOutputBytes = 256 << 10
    static let maxTimeoutSeconds = 3600
    /// How long output is still read after the shell exits (a background child may keep the pipe open).
    static let pipeGrace: TimeInterval = 1
    static let shell = "/bin/sh"
    /// Open requests about jobs. Every open terminal has a read that waits, and more than one window may show it.
    static let maxJobRequests = 64

    private let send: (AgentMessage) -> Void
    private var execs: [UInt32: ProcessGroup] = [:]
    private var transfers: [UInt32: Transfer] = [:]
    /// Open requests about jobs; ending one ends its wait, never a job.
    private var jobRequests: [UInt32: Jobs.Wait] = [:]
    private var closed = false

    init(send: @escaping (AgentMessage) -> Void) { self.send = send }

    /// "~" and "~/…" are the user's home, other relative paths are relative to it.
    static func resolveGuestPath(_ p: String) throws -> URL {
        guard !p.isEmpty else { throw FileTransferError.badName("empty guest path") }
        let home = NSHomeDirectory()
        var path: String
        if p == "~" { path = home }
        else if p.hasPrefix("~/") { path = home + "/" + p.dropFirst(2) }
        else if p.hasPrefix("/") { path = p }
        else { path = home + "/" + p }
        path = (path as NSString).standardizingPath
        return URL(fileURLWithPath: path)
    }

    private func sendOnMain(_ m: AgentMessage) {
        DispatchQueue.main.async { [weak self] in self?.send(m) }
    }

    // MARK: exec

    func exec(_ req: ExecRequest) {
        let refusal = closed ? "the host disconnected"
            : execs[req.id] != nil ? "a command with this id is already running"
            : execs.count >= Self.maxExecs ? "too many commands at once" : nil
        if let refusal {
            send(.execResult(Self.failed(req.id, refusal)))
            return
        }
        let group = ProcessGroup()
        execs[req.id] = group
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.run(req, group: group)
            DispatchQueue.main.async {
                guard let self else { return }
                if self.execs[req.id] === group { self.execs[req.id] = nil }
                self.send(.execResult(result))
            }
        }
    }

    func job(_ req: JobRequest) {
        let refusal = closed ? "the host disconnected"
            : jobRequests[req.id] != nil ? "a request with this id is already open"
            : jobRequests.count >= Self.maxJobRequests ? "too many job requests at once" : nil
        if let refusal {
            send(.jobResult(JobResult(id: req.id, error: refusal)))
            return
        }
        let wait = Jobs.Wait()
        jobRequests[req.id] = wait
        Thread.detachNewThread { [weak self] in // it may wait; a queue has only so many threads
            let result = Jobs.shared.handle(req, wait: wait)
            DispatchQueue.main.async {
                guard let self else { return }
                self.jobRequests[req.id] = nil
                self.send(.jobResult(result))
            }
        }
    }

    static func failed(_ id: UInt32, _ why: String) -> ExecResult {
        ExecResult(id: id, exitCode: nil, stdout: Data(), stderr: Data(), stdoutTruncated: false,
                   stderrTruncated: false, timedOut: false, error: why)
    }

    func cancel(_ id: UInt32) {
        execs[id]?.cancel()
        jobRequests[id]?.cancel()
        if let t = transfers[id] { stop(id, t) }
    }

    /// Cancels a transfer; a push waiting for data ends now, without its partial file.
    private func stop(_ id: UInt32, _ t: Transfer) {
        t.cancel()
        t.queue.async { [self] in
            guard let receiver = DispatchQueue.main.sync(execute: { receivers.removeValue(forKey: id) }) else { return }
            receiver.abort()
            sendOnMain(.fileResult(FileResult(id: id, ok: false, error: "cancelled")))
            endTransfer(id, t)
        }
    }

    /// The host is gone: stop everything and refuse new requests.
    func closeAll() {
        closed = true
        execs.values.forEach { $0.cancel() }
        jobRequests.values.forEach { $0.cancel() }
        for (id, t) in transfers { stop(id, t) }
    }

    /// The command's process group, so a kill reaches what the shell started too.
    final class ProcessGroup {
        private let lock = NSLock()
        private var pgid: pid_t = 0
        private(set) var cancelled = false

        func started(_ pid: pid_t) -> Bool {
            lock.lock(); defer { lock.unlock() }
            pgid = pid
            if cancelled { Darwin.kill(-pid, SIGKILL) }
            return !cancelled
        }
        func kill() {
            lock.lock(); defer { lock.unlock() }
            if pgid > 0 { Darwin.kill(-pgid, SIGKILL) }
        }
        func cancel() {
            lock.lock(); cancelled = true; lock.unlock()
            kill()
        }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    /// Output kept up to a limit; the rest is read and dropped.
    final class Capture {
        var data = Data()
        var truncated = false
        let limit: Int
        init(limit: Int) { self.limit = limit }
        func append(_ bytes: UnsafeRawBufferPointer) {
            let room = limit - data.count
            if bytes.count > room { truncated = true }
            if room > 0 { data.append(contentsOf: bytes.prefix(room)) }
        }
    }

    /// Starts `argv` in the user's home without input, or on `terminal` (a device; `stdout` and
    /// `stderr` don't matter then). `flags`: POSIX_SPAWN_SETPGROUP or POSIX_SPAWN_SETSID. `path` is the
    /// program, if not `argv[0]`. Returns 0, or why it failed (errno).
    static func spawn(_ argv: [String], path: String? = nil, extraEnvironment: [String] = [], terminal: String? = nil,
                      stdout: Int32 = -1, stderr: Int32 = -1, flags: Int32, pid: inout pid_t) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        if let terminal {
            // The first terminal that a session's leader opens becomes the session's.
            posix_spawn_file_actions_addopen(&actions, 0, terminal, O_RDWR, 0)
            posix_spawn_file_actions_adddup2(&actions, 0, 1)
            posix_spawn_file_actions_adddup2(&actions, 0, 2)
        } else {
            posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_adddup2(&actions, stdout, 1)
            posix_spawn_file_actions_adddup2(&actions, stderr, 2)
        }
        posix_spawn_file_actions_addchdir_np(&actions, NSHomeDirectory())
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Own process group; no other agent descriptors leak in; default signal handling.
        posix_spawnattr_setflags(&attr, Int16(flags | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
        if flags & POSIX_SPAWN_SETPGROUP != 0 { posix_spawnattr_setpgroup(&attr, 0) }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all); sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &none)
        let words: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        defer { words.forEach { free($0) } }
        guard !extraEnvironment.isEmpty else { return posix_spawn(&pid, path ?? argv[0], &actions, &attr, words, environ) }
        var merged = ProcessInfo.processInfo.environment
        for v in extraEnvironment {
            let pair = v.split(separator: "=", maxSplits: 1)
            merged[String(pair[0])] = String(pair[1])
        }
        let variables: [UnsafeMutablePointer<CChar>?] = merged.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { variables.forEach { free($0) } }
        return posix_spawn(&pid, path ?? argv[0], &actions, &attr, words, variables)
    }

    /// Runs `req.command` with sh in the user's home and waits (a blocking call).
    static func run(_ req: ExecRequest, group: ProcessGroup) -> ExecResult {
        let limit = min(max(req.maxOutputBytes, 0), maxOutputBytes)
        let timeout = TimeInterval(min(max(req.timeoutSeconds, 1), maxTimeoutSeconds))
        var outPipe: [Int32] = [0, 0], errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0 else { return failed(req.id, "could not start the command: pipe failed") }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            return failed(req.id, "could not start the command: pipe failed")
        }

        var pid: pid_t = 0
        let rc = spawn([shell, "-c", req.command], stdout: outPipe[1], stderr: errPipe[1], flags: POSIX_SPAWN_SETPGROUP, pid: &pid)
        close(outPipe[1]); close(errPipe[1])
        guard rc == 0 else {
            close(outPipe[0]); close(errPipe[0])
            return failed(req.id, "could not start the command: \(String(cString: strerror(rc)))")
        }
        _ = group.started(pid)

        // Read both pipes until EOF, or until the grace period after the shell exits.
        let readQueue = DispatchQueue(label: "vitrine.exec.read")
        let stdout = Capture(limit: limit), stderr = Capture(limit: limit)
        let reading = DispatchGroup()
        var sources: [DispatchSourceRead] = []
        for (fd, capture) in [(outPipe[0], stdout), (errPipe[0], stderr)] {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: readQueue)
            reading.enter()
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            source.setEventHandler {
                while true {
                    let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if n > 0 { buffer.withUnsafeBytes { capture.append(UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }; continue }
                    if n < 0, errno == EAGAIN || errno == EINTR { return }
                    source.cancel() // EOF or error
                    return
                }
            }
            source.setCancelHandler { close(fd); reading.leave() }
            sources.append(source)
            source.resume()
        }

        let exited = DispatchSemaphore(value: 0)
        var status: Int32 = 0
        DispatchQueue.global().async {
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            exited.signal()
        }
        var timedOut = false
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            group.kill()
            exited.wait()
        }
        if reading.wait(timeout: .now() + pipeGrace) == .timedOut {
            readQueue.sync { sources.forEach { $0.cancel() } }
            reading.wait()
        }

        var result = readQueue.sync {
            ExecResult(id: req.id, exitCode: nil, stdout: stdout.data, stderr: stderr.data,
                       stdoutTruncated: stdout.truncated, stderrTruncated: stderr.truncated, timedOut: false, error: nil)
        }
        if group.isCancelled {
            result.error = "cancelled"
        } else if timedOut {
            result.timedOut = true
        } else if status & 0x7f == 0 {
            result.exitCode = Int((status >> 8) & 0xff)
        } else {
            result.error = "the command was killed by signal \(status & 0x7f)"
        }
        return result
    }

    // MARK: file copy

    /// One running push or pull; its work runs on `queue`.
    final class Transfer {
        let queue = DispatchQueue(label: "vitrine.transfer")
        private let condition = NSCondition()
        private var _cancelled = false
        private var acked: Int64 = -1
        private var queued = 0

        var isCancelled: Bool { condition.lock(); defer { condition.unlock() }; return _cancelled }
        func cancel() { condition.lock(); _cancelled = true; condition.broadcast(); condition.unlock() }
        func ack(_ seq: UInt32) {
            condition.lock(); acked = max(acked, Int64(seq)); condition.broadcast(); condition.unlock()
        }
        /// Waits until chunk `seq` may be sent; false if cancelled.
        func waitWindow(for seq: Int64, window: Int64) -> Bool {
            condition.lock(); defer { condition.unlock() }
            while !_cancelled && seq - acked > window { condition.wait() }
            return !_cancelled
        }
        /// Counts a chunk waiting to be written; false when the host sent too many.
        func enqueue(limit: Int) -> Bool {
            condition.lock(); defer { condition.unlock() }
            guard queued < limit else { return false }
            queued += 1
            return true
        }
        func dequeue() { condition.lock(); queued -= 1; condition.unlock() }
    }

    private func beginTransfer(_ id: UInt32) -> Transfer? {
        let refusal = closed ? "the host disconnected"
            : transfers[id] != nil ? "a transfer with this id is already running"
            : transfers.count >= Self.maxTransfers ? "too many transfers at once" : nil
        if let refusal {
            send(.fileResult(FileResult(id: id, ok: false, error: refusal)))
            return nil
        }
        let t = Transfer()
        transfers[id] = t
        return t
    }

    private func endTransfer(_ id: UInt32, _ t: Transfer) {
        DispatchQueue.main.async { [weak self] in
            if self?.transfers[id] === t { self?.transfers[id] = nil }
        }
    }

    /// Pushes in progress (main thread; transfer queues reach it with `main.sync`).
    private var receivers: [UInt32: FileReceiver] = [:]

    func push(_ p: FilePush) {
        guard let t = beginTransfer(p.id) else { return }
        t.queue.async { [self] in
            do {
                let dest = try FileDestination.resolve(try Self.resolveGuestPath(p.path), name: p.name)
                let receiver = try FileReceiver(id: p.id, kind: p.kind, size: p.size, mode: p.mode, destination: dest)
                DispatchQueue.main.sync { receivers[p.id] = receiver }
            } catch {
                sendOnMain(.fileResult(FileResult(id: p.id, ok: false, error: error.localizedDescription)))
                endTransfer(p.id, t)
            }
        }
    }

    func chunk(_ c: FileChunk) {
        guard let t = transfers[c.id] else { return } // after a failure or cancel, or never accepted
        guard t.enqueue(limit: Self.pushQueue) else { t.cancel(); return }
        t.queue.async { [self] in
            t.dequeue()
            guard let receiver = DispatchQueue.main.sync(execute: { receivers[c.id] }) else { return } // already failed
            func finish(_ result: FileResult) {
                DispatchQueue.main.sync { receivers[c.id] = nil }
                sendOnMain(.fileResult(result))
                endTransfer(c.id, t)
            }
            if t.isCancelled { receiver.abort(); return finish(FileResult(id: c.id, ok: false, error: "cancelled")) }
            do {
                let done = try receiver.write(c)
                sendOnMain(.fileAck(FileAck(id: c.id, seq: c.seq)))
                if done { finish(FileResult(id: c.id, ok: true, error: nil, skipped: receiver.skipped.isEmpty ? nil : receiver.skipped)) }
            } catch {
                receiver.abort()
                finish(FileResult(id: c.id, ok: false, error: error.localizedDescription))
            }
        }
    }

    func ack(_ a: FileAck) { transfers[a.id]?.ack(a.seq) }

    func pull(_ p: FilePull) {
        guard let t = beginTransfer(p.id) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { endTransfer(p.id, t) }
            let sender: FileSender
            do { sender = try FileSender(item: try Self.resolveGuestPath(p.path), id: p.id) } catch {
                return sendOnMain(.fileResult(FileResult(id: p.id, ok: false, error: error.localizedDescription)))
            }
            defer { sender.close() }
            let h = sender.header
            sendOnMain(.fileHeader(FileHeader(id: p.id, name: h.name, kind: h.kind, size: h.size, mode: h.mode)))
            var seq: Int64 = 0
            while t.waitWindow(for: seq, window: Self.pullWindow) {
                do {
                    guard let c = try sender.nextChunk() else { return }
                    sendOnMain(.fileChunk(c))
                    if c.last { return }
                    seq += 1
                } catch {
                    return sendOnMain(.fileResult(FileResult(id: p.id, ok: false, error: error.localizedDescription)))
                }
            }
        }
    }
}
