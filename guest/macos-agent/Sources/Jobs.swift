import Foundation
import Darwin
import VitrineAgentProtocol

/// Commands that outlive the connection to the host and the agent itself. A supervisor process per
/// job (this program, `job-run FOLDER`) runs the command and keeps its output and its end in files;
/// the agent only reads them. Mirrors the Linux agent (guest/linux-agent/jobs), files included.
final class Jobs {
    static let superviseCommand = "job-run"
    /// How much of a job's output is kept.
    static let maxOutput = 64 << 20
    static let maxRead = 256 << 10
    static let maxWaitSeconds = 50
    static let tailBytes = 16 << 10
    static let maxRunning = 16
    static let keepEnded = 50
    static let keepFor: TimeInterval = 7 * 24 * 3600
    /// How long a stopped command has to end by itself.
    static let stopGrace: TimeInterval = 5
    /// How long one that was killed has to be gone.
    static let killGrace: TimeInterval = 2
    /// How long a supervisor may take to come up.
    static let startWait: TimeInterval = 10
    /// How long a job without a supervisor counts as starting (longer than a start takes).
    static let comingUpFor: TimeInterval = 20
    /// How often, a second apart, writing the end down is tried on a full disk.
    static let endTries = 600
    static let poll: useconds_t = 100_000

    static let shared = Jobs(folder: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Vitrine/jobs"))

    let folder: URL
    /// The program that supervises a job.
    let program: String
    /// Two starts at once can't both take the last place.
    private let starting = NSLock()

    init(folder: URL, program: String = Bundle.main.executablePath ?? CommandLine.arguments[0]) {
        self.folder = folder
        self.program = program
    }

    /// Lets the end of a session end a read's wait.
    final class Wait {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.lock(); cancelled = true; lock.unlock() }
        var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    }

    struct Failure: Error { var why: String }

    enum File {
        static let job = "job.json", end = "end.json", output = "output"
        /// Held by the supervisor while it lives.
        static let lock = "lock"
        /// Their presence says: stop the command; output was dropped.
        static let stop = "stop", cut = "cut"
        /// Only takes up space until the end is written.
        static let reserve = "reserve"
        /// A terminal's: what is typed (a pipe), its size, and its output in parts named after their first byte.
        static let input = "input", size = "size", part = "output."
    }

    struct Record: Codable { var command: String; var started: Int64; var terminal: Bool? }
    private struct End: Codable { var ended: Int64; var exitCode: Int?; var reason: String? }

    // MARK: Requests

    /// Answers one request (a blocking call).
    func handle(_ req: JobRequest, wait: Wait = Wait()) -> JobResult {
        do { return try answer(req, wait) } catch {
            return JobResult(id: req.id, error: (error as? Failure)?.why ?? error.localizedDescription)
        }
    }

    private func answer(_ req: JobRequest, _ wait: Wait) throws -> JobResult {
        var result = JobResult(id: req.id)
        if req.action == JobRequest.list {
            result.jobs = list()
            return result
        }
        let id = req.job ?? ""
        guard Self.isID(id) else { throw Failure(why: "\"\(id)\" is not a job ID") }
        let job = folder.appendingPathComponent(id)
        if req.action == JobRequest.start { try start(job, req) }
        guard var info = Self.inspect(job) else { throw Failure(why: "no job \(id)") }
        switch req.action {
        case JobRequest.start: break
        case JobRequest.write: try Self.type(job, info, req, wait)
        case JobRequest.stop:
            if info.state == JobInfo.running {
                try Data().write(to: job.appendingPathComponent(File.stop))
                info = waitForEnd(job, info, seconds: Self.stopGrace + 5, wait)
                if info.state == JobInfo.running { throw Failure(why: "the command is still stopping") }
            }
        case JobRequest.read:
            // The state first: once it says ended, the output is complete.
            let seconds = TimeInterval(min(max(req.waitSeconds, 0), Self.maxWaitSeconds))
            if req.waitForOutput == true, let offset = req.offset {
                info = Self.waitForOutput(job, info, past: offset, seconds: seconds, wait)
            } else {
                info = waitForEnd(job, info, seconds: seconds, wait)
            }
            if info.terminal == true { try Self.readTerminal(job, req, &result) } else { try readOutput(job, req, &result) }
        default: throw Failure(why: "unknown job action \"\(req.action)\"")
        }
        result.jobs = [info]
        return result
    }

    static func isID(_ s: String) -> Bool {
        s.utf8.count == 8 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func waitForEnd(_ job: URL, _ now: JobInfo, seconds: TimeInterval, _ wait: Wait) -> JobInfo {
        var info = now
        let deadline = Date().addingTimeInterval(seconds)
        while info.state == JobInfo.running, Date() < deadline, !wait.isCancelled {
            usleep(Self.poll)
            info = Self.inspect(job) ?? info
        }
        return info
    }

    /// Makes the job's folder and its supervisor, and returns once that runs.
    private func start(_ job: URL, _ req: JobRequest) throws {
        let command = req.command ?? "", terminal = req.terminal == true
        guard !command.isEmpty || terminal else { throw Failure(why: "no command") }
        let size = WindowSize(cols: req.cols ?? 0, rows: req.rows ?? 0, set: 0)
        guard !terminal || size.isValid else { throw Self.badSize }
        starting.lock(); defer { starting.unlock() }
        let fm = FileManager.default, mode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: mode)
        let running = prune(now: Date())
        guard running < Self.maxRunning else { throw Failure(why: "\(running) jobs are running already") }
        guard !fm.fileExists(atPath: job.path) else { throw Failure(why: "job \(job.lastPathComponent) exists already") }
        try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: mode)
        do {
            if terminal { try Self.write(size, job, File.size) }
            try Self.write(Record(command: command, started: Int64(Date().timeIntervalSince1970), terminal: terminal ? true : nil), job, File.job)
            try spawnSupervisor(job)
        } catch {
            try? fm.removeItem(at: job)
            throw Failure(why: "could not start the job: \((error as? Failure)?.why ?? error.localizedDescription)")
        }
        let deadline = Date().addingTimeInterval(Self.startWait)
        while Date() < deadline {
            if Self.isLocked(job) || Self.exists(job, File.end) { return }
            usleep(Self.poll / 5)
        }
        // It could still come up: then it finds this and ends without running the command.
        try? Data().write(to: job.appendingPathComponent(File.stop))
        throw Failure(why: "could not start the job: its supervisor didn't come up")
    }

    /// In a session of its own: launchd ends the agent's process group with the agent.
    private func spawnSupervisor(_ job: URL) throws {
        let null = open("/dev/null", O_RDWR | O_CLOEXEC)
        defer { close(null) }
        var pid: pid_t = 0
        let rc = MacRemoteOps.spawn([program, Self.superviseCommand, job.path], stdout: null, stderr: null,
                                    flags: POSIX_SPAWN_SETSID, pid: &pid)
        guard rc == 0 else { throw Failure(why: String(cString: strerror(rc))) }
        let child = pid
        DispatchQueue.global().async { // no zombie while the agent lives
            var status: Int32 = 0
            while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        }
    }

    // MARK: State

    static func inspect(_ job: URL) -> JobInfo? {
        guard let record: Record = read(job, File.job) else { return nil }
        var info = JobInfo(job: job.lastPathComponent, command: shorten(record.command), state: JobInfo.running, started: record.started,
                           terminal: record.terminal)
        var end: End? = read(job, File.end)
        if end == nil {
            // In this order: the lock can appear between the two.
            if comingUp(job, record) || isLocked(job) { return info }
            // The end is written before the lock goes: looked for again, its absence means the supervisor is gone.
            end = read(job, File.end)
        }
        guard let end else {
            info.state = JobInfo.interrupted
            info.reason = "the guest restarted, or the job's supervisor was killed"
            return info
        }
        info.state = JobInfo.ended
        info.ended = end.ended; info.exitCode = end.exitCode; info.reason = end.reason
        return info
    }

    /// Started a moment ago, and the supervisor has yet to take the lock.
    private static func comingUp(_ job: URL, _ record: Record) -> Bool {
        abs(Date().timeIntervalSince1970 - TimeInterval(record.started)) < comingUpFor && !exists(job, File.lock)
    }

    static func isLocked(_ job: URL) -> Bool {
        let fd = open(job.appendingPathComponent(File.lock).path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    static func exists(_ job: URL, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: job.appendingPathComponent(name).path)
    }

    /// The jobs, newest first.
    func list() -> [JobInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter(Self.isID).sorted().compactMap { Self.inspect(folder.appendingPathComponent($0)) }
            .sorted { $0.started > $1.started }
    }

    /// Removes jobs that ended long ago and returns how many are running.
    @discardableResult
    func prune(now: Date) -> Int {
        let fm = FileManager.default
        func modified(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        var running = 0, ended: [(folder: URL, at: Date)] = []
        for name in ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() where Self.isID(name) {
            let job = folder.appendingPathComponent(name)
            guard let info = Self.inspect(job) else { // its start was cut off
                if let at = modified(job), now.timeIntervalSince(at) > 3600 { try? fm.removeItem(at: job) }
                continue
            }
            if info.state == JobInfo.running { running += 1; continue }
            var at = Date(timeIntervalSince1970: TimeInterval(info.ended ?? info.started))
            // Interrupted: about when it last wrote something.
            if info.ended == nil {
                for file in [job.appendingPathComponent(File.output)] + Self.parts(job).map(\.url) {
                    if let written = modified(file) { at = max(at, written) }
                }
            }
            ended.append((job, at))
        }
        for (i, job) in ended.sorted(by: { $0.at > $1.at }).enumerated()
        where i >= Self.keepEnded || now.timeIntervalSince(job.at) > Self.keepFor {
            try? fm.removeItem(at: job.folder)
        }
        return running
    }

    private func readOutput(_ job: URL, _ req: JobRequest, _ result: inout JobResult) throws {
        guard Self.exists(job, File.output) else { return } // nothing yet, or it never started
        let file = try FileHandle(forReadingFrom: job.appendingPathComponent(File.output))
        defer { try? file.close() }
        let size = Int64(try file.seekToEnd()), limit = Int64(min(max(req.maxBytes, 1), Self.maxRead))
        result.outputSize = size
        result.outputTruncated = Self.exists(job, File.cut)
        result.offset = min(max(req.offset ?? size - min(limit, Int64(Self.tailBytes)), 0), size)
        try file.seek(toOffset: UInt64(result.offset))
        result.output = try file.read(upToCount: Int(min(limit, size - result.offset))) ?? Data()
    }

    static func shorten(_ command: String) -> String {
        var cut = 500 // bytes, not characters: one of those has no limit
        guard command.utf8.count > cut else { return command }
        let bytes = Array(command.utf8)
        while cut > 0, bytes[cut] & 0xC0 == 0x80 { cut -= 1 }
        return String(decoding: bytes[..<cut], as: UTF8.self) + "…"
    }

    static func read<T: Decodable>(_ job: URL, _ name: String) -> T? {
        (try? Data(contentsOf: job.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    static func write<T: Encodable>(_ value: T, _ job: URL, _ name: String) throws {
        try JSONEncoder().encode(value).write(to: job.appendingPathComponent(name), options: .atomic)
    }

    // MARK: Supervisor

    /// Makes the folder's lock file, already locked: a reader that finds it free knows that its
    /// supervisor is gone. Fails (-1) when there was one before.
    private static func takeLock(_ job: URL) -> Int32 {
        let path = job.appendingPathComponent("\(File.lock).\(getpid())").path
        let fd = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return -1 }
        defer { unlink(path) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0, link(path, job.appendingPathComponent(File.lock).path) == 0 else {
            close(fd)
            return -1
        }
        return fd
    }

    /// Runs the job in `job` to its end; returns the supervisor's own exit code.
    static func supervise(_ job: URL) -> Int32 {
        let lock = takeLock(job)
        guard lock >= 0 else { return 1 }
        defer { close(lock) }
        // Room to write the end down when the command fills the disk.
        let reserve = job.appendingPathComponent(File.reserve)
        try? Data(repeating: 0x76, count: 64 << 10).write(to: reserve)
        let told = Told()
        var end = run(job, told)
        end.ended = Int64(Date().timeIntervalSince1970)
        try? FileManager.default.removeItem(at: reserve)
        var left = endTries
        while (try? write(end, job, File.end)) == nil {
            if told.toStop { left = min(left, 3) } // don't hold up a shutdown
            if left == 0 { return 1 }
            left -= 1
            sleep(1)
        }
        return 0
    }

    /// Signals that would end the supervisor and leave its command running, as at a shutdown.
    private final class Told {
        private let lock = NSLock()
        private var received = false
        private var sources: [DispatchSourceSignal] = []
        init() {
            for s in [SIGTERM, SIGINT, SIGHUP] {
                signal(s, SIG_IGN) // the command gets the defaults back
                let source = DispatchSource.makeSignalSource(signal: s, queue: .global())
                source.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.lock.lock(); self.received = true; self.lock.unlock()
                }
                source.resume()
                sources.append(source)
            }
        }
        var toStop: Bool { lock.lock(); defer { lock.unlock() }; return received }
    }

    private static func run(_ job: URL, _ told: Told) -> End {
        func failed(_ why: String) -> End { End(ended: 0, exitCode: nil, reason: why) }
        guard let record: Record = read(job, File.job) else { return failed("could not start the command: \(File.job) is unreadable") }
        guard !exists(job, File.stop) else { return failed("stopped before it started") }
        let command: Running, append: (ArraySlice<UInt8>) -> Void, finish: () -> Void
        do {
            if record.terminal == true {
                let parts = try PartWriter(job)
                command = try startTerminal(record, job)
                (append, finish) = (parts.append, parts.finish)
            } else {
                let output = open(job.appendingPathComponent(File.output).path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
                guard output >= 0 else { throw Failure(why: String(cString: strerror(errno))) }
                let copying = OutputCopy(to: output, limit: maxOutput) { try? Data().write(to: job.appendingPathComponent(File.cut)) }
                command = try startPiped(record)
                (append, finish) = (copying.append, copying.finish)
            }
        } catch { return failed("could not start the command: \((error as? Failure)?.why ?? error.localizedDescription)") }
        let pid = command.pid, more = command.read, read = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            while case let n = more(&buffer), n > 0 { append(buffer[..<n]) }
            read.signal()
        }

        // What the command left in the background may keep the pipe open.
        func drain() {
            _ = read.wait(timeout: .now() + MacRemoteOps.pipeGrace)
            finish()
        }
        var status: Int32 = 0
        while waitpid(pid, &status, WNOHANG) != pid {
            let why = exists(job, File.stop) ? "stopped" : told.toStop ? "stopped with its supervisor, as when the guest shuts down" : nil
            guard let why else { usleep(poll / 2); continue }
            // All that it started has the time to end, not only the shell, which often goes first.
            command.askToEnd()
            let deadline = Date().addingTimeInterval(stopGrace)
            var shellGone = false, clean = false
            while Date() < deadline {
                if !shellGone { shellGone = waitpid(pid, &status, WNOHANG) == pid }
                if shellGone, !command.isAlive() { clean = true; break }
                usleep(poll / 5)
            }
            if !clean { command.kill() } // it would cut off the last of the output
            let killed = Date()
            while !shellGone, Date().timeIntervalSince(killed) < killGrace {
                shellGone = waitpid(pid, &status, WNOHANG) == pid
                if !shellGone { usleep(poll / 5) }
            }
            drain()
            return failed(shellGone ? why : why + "; the command could not be ended, as when it runs as another user")
        }
        drain()
        let signal = status & 0x7f
        return signal == 0 ? End(ended: 0, exitCode: Int((status >> 8) & 0xff), reason: nil) : failed("the command was killed by signal \(signal)")
    }

    /// A job's running command, with all that it started.
    struct Running {
        var pid: pid_t
        /// Reads its output; 0 at the end.
        var read: (inout [UInt8]) -> Int
        var askToEnd: () -> Void
        var kill: () -> Void
        /// Something that it started still runs.
        var isAlive: () -> Bool
    }

    /// A process group whose output is a pipe.
    private static func startPiped(_ record: Record) throws -> Running {
        var pipes: [Int32] = [0, 0] // one for both streams, so the order stays
        guard pipe(&pipes) == 0 else { throw Failure(why: "pipe failed") }
        var pid: pid_t = 0
        let rc = MacRemoteOps.spawn([MacRemoteOps.shell, "-c", record.command], stdout: pipes[1], stderr: pipes[1],
                                    flags: POSIX_SPAWN_SETPGROUP, pid: &pid)
        close(pipes[1])
        guard rc == 0 else { throw Failure(why: String(cString: strerror(rc))) }
        let group = -pid
        let output = pipes[0]
        return Running(pid: pid, read: { buffer in
            while true {
                let n = Darwin.read(output, &buffer, buffer.count)
                if n >= 0 || errno != EINTR { return max(n, 0) }
            }
        }, askToEnd: { Darwin.kill(group, SIGTERM) }, kill: { Darwin.kill(group, SIGKILL) },
                       isAlive: { !(Darwin.kill(group, 0) != 0 && errno == ESRCH) })
    }

    /// Keeps the first `limit` bytes and drops the rest, so the command never blocks on its output.
    final class OutputCopy {
        private let lock = NSLock()
        private let fd: Int32
        private var left: Int
        private var onCut: (() -> Void)?
        private var done = false

        init(to fd: Int32, limit: Int, onCut: @escaping () -> Void) { self.fd = fd; left = limit; self.onCut = onCut }

        func append(_ bytes: ArraySlice<UInt8>) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            var kept = 0
            let room = min(left, bytes.count)
            bytes.withUnsafeBytes { all in
                while kept < room {
                    let n = Darwin.write(fd, all.baseAddress! + kept, room - kept)
                    if n > 0 { kept += n } else if errno != EINTR { break }
                }
            }
            // A full disk ends the output, not the command.
            left = kept < room ? 0 : left - kept
            if kept < bytes.count { onCut?(); onCut = nil }
        }
        /// Nothing is written after this returns.
        func finish() { lock.lock(); done = true; lock.unlock() }
    }
}
