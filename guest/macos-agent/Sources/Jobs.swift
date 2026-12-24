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
    /// How long a supervisor may take to come up.
    static let startWait: TimeInterval = 15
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

    private enum File {
        static let job = "job.json", end = "end.json", output = "output"
        /// Held by the supervisor while it lives.
        static let lock = "lock"
        /// Their presence says: stop the command; output was dropped.
        static let stop = "stop", cut = "cut"
    }

    private struct Record: Codable { var command: String; var started: Int64 }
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
        if req.action == JobRequest.start { try start(job, req.command ?? "") }
        guard var info = Self.inspect(job) else { throw Failure(why: "no job \(id)") }
        switch req.action {
        case JobRequest.start: break
        case JobRequest.stop:
            if info.state == JobInfo.running {
                try Data().write(to: job.appendingPathComponent(File.stop))
                info = waitForEnd(job, info, seconds: Self.stopGrace + 5, wait)
                if info.state == JobInfo.running { throw Failure(why: "the command is still stopping") }
            }
        case JobRequest.read:
            // The state first: once it says ended, the output is complete.
            info = waitForEnd(job, info, seconds: TimeInterval(min(max(req.waitSeconds, 0), Self.maxWaitSeconds)), wait)
            try readOutput(job, req, &result)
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
    private func start(_ job: URL, _ command: String) throws {
        guard !command.isEmpty else { throw Failure(why: "no command") }
        starting.lock(); defer { starting.unlock() }
        let fm = FileManager.default, mode: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: mode)
        let running = prune(now: Date())
        guard running < Self.maxRunning else { throw Failure(why: "\(running) jobs are running already") }
        guard !fm.fileExists(atPath: job.path) else { throw Failure(why: "job \(job.lastPathComponent) exists already") }
        try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: mode)
        do {
            try Self.write(Record(command: command, started: Int64(Date().timeIntervalSince1970)), job, File.job)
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
        var info = JobInfo(job: job.lastPathComponent, command: shorten(record.command), state: JobInfo.running, started: record.started)
        var end: End? = read(job, File.end)
        if end == nil {
            if isLocked(job) || comingUp(job, record) { return info }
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
        abs(Date().timeIntervalSince1970 - TimeInterval(record.started)) < startWait && !exists(job, File.lock)
    }

    static func isLocked(_ job: URL) -> Bool {
        let fd = open(job.appendingPathComponent(File.lock).path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    private static func exists(_ job: URL, _ name: String) -> Bool {
        FileManager.default.fileExists(atPath: job.appendingPathComponent(name).path)
    }

    /// The jobs, newest first.
    func list() -> [JobInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter(Self.isID).sorted().compactMap { Self.inspect(folder.appendingPathComponent($0)) }
            .sorted { $0.started > $1.started }
    }

    /// Removes old jobs that aren't running and returns how many are.
    @discardableResult
    func prune(now: Date) -> Int {
        var running = 0, others = 0
        for job in list() {
            if job.state == JobInfo.running { running += 1; continue }
            others += 1
            if others > Self.keepEnded || now.timeIntervalSince1970 - TimeInterval(job.started) > Self.keepFor {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(job.job))
            }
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
        command.count > 500 ? command.prefix(500) + "…" : command
    }

    private static func read<T: Decodable>(_ job: URL, _ name: String) -> T? {
        (try? Data(contentsOf: job.appendingPathComponent(name))).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private static func write<T: Encodable>(_ value: T, _ job: URL, _ name: String) throws {
        try JSONEncoder().encode(value).write(to: job.appendingPathComponent(name), options: .atomic)
    }

    // MARK: Supervisor

    /// Runs the job in `job` to its end; returns the supervisor's own exit code.
    static func supervise(_ job: URL) -> Int32 {
        let lock = open(job.appendingPathComponent(File.lock).path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return 1 }
        defer { close(lock) }
        // Somebody who looks whether the lock is taken holds it for a moment.
        var tries = 0
        while flock(lock, LOCK_EX | LOCK_NB) != 0 {
            tries += 1
            if tries > 100 { return 1 } // the job has a supervisor
            usleep(20_000)
        }
        guard !exists(job, File.end) else { return 1 }
        var end = run(job)
        end.ended = Int64(Date().timeIntervalSince1970)
        do { try write(end, job, File.end) } catch { return 1 }
        return 0
    }

    private static func run(_ job: URL) -> End {
        func failed(_ why: String) -> End { End(ended: 0, exitCode: nil, reason: why) }
        guard let record: Record = read(job, File.job) else { return failed("could not start the command: \(File.job) is unreadable") }
        guard !exists(job, File.stop) else { return failed("stopped before it started") }
        let output = open(job.appendingPathComponent(File.output).path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
        guard output >= 0 else { return failed("could not start the command: \(String(cString: strerror(errno)))") }
        var pipes: [Int32] = [0, 0] // one for both streams, so the order stays
        guard pipe(&pipes) == 0 else { return failed("could not start the command: pipe failed") }
        var pid: pid_t = 0
        let rc = MacRemoteOps.spawn([MacRemoteOps.shell, "-c", record.command], stdout: pipes[1], stderr: pipes[1],
                                    flags: POSIX_SPAWN_SETPGROUP, pid: &pid)
        close(pipes[1])
        guard rc == 0 else { return failed("could not start the command: \(String(cString: strerror(rc)))") }

        let input = pipes[0], read = DispatchSemaphore(value: 0)
        let copying = OutputCopy(to: output, limit: maxOutput) { try? Data().write(to: job.appendingPathComponent(File.cut)) }
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            while true {
                let n = Darwin.read(input, &buffer, buffer.count)
                if n > 0 { copying.append(buffer[..<n]) } else if n == 0 || errno != EINTR { break }
            }
            read.signal()
        }

        var status: Int32 = 0, stopped: Date?, killed = false
        while waitpid(pid, &status, WNOHANG) != pid {
            if stopped == nil, exists(job, File.stop) {
                stopped = Date()
                kill(-pid, SIGTERM)
            }
            if let since = stopped, !killed, Date().timeIntervalSince(since) > stopGrace {
                killed = true
                kill(-pid, SIGKILL)
            }
            usleep(poll / 2)
        }
        // What the command left in the background may keep the pipe open.
        _ = read.wait(timeout: .now() + MacRemoteOps.pipeGrace)
        copying.finish()
        if stopped != nil {
            kill(-pid, SIGKILL) // what ignored the first signal and outlived the shell
            return failed("stopped")
        }
        let signal = status & 0x7f
        return signal == 0 ? End(ended: 0, exitCode: Int((status >> 8) & 0xff), reason: nil) : failed("the command was killed by signal \(signal)")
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
