import Foundation
import Darwin
import VitrineAgentProtocol

/// A terminal is a job whose command has a pseudo-terminal: it can be typed into, and come back to.
/// Its output has no end to keep the start of, so it is written in parts and the newest two are kept.
/// Mirrors guest/linux-agent/jobs/terminal.go.
extension Jobs {
    static let terminalCommand = "terminal-run"
    /// The most one request types.
    static let maxInput = 64 << 10
    /// How long the program has to read what is typed.
    static let inputWait: TimeInterval = 5
    static let maxSize = 1000
    /// When a new part begins.
    static let partBytes = 8 << 20

    static let badSize = Failure(why: "a terminal needs a size, 2 to \(maxSize) columns and rows")
    static let hasEnded = Failure(why: "the terminal has ended")

    /// `set` is different every time, so that the same size again counts as new: full-screen programs
    /// then draw themselves.
    struct WindowSize: Codable, Equatable {
        var cols: Int, rows: Int, set: Int64
        var isValid: Bool { (2...Jobs.maxSize).contains(cols) && (2...Jobs.maxSize).contains(rows) }
    }

    // MARK: Typing

    /// Types into a terminal and sets its size.
    static func type(_ job: URL, _ info: JobInfo, _ req: JobRequest, _ wait: Wait) throws {
        let input = req.input ?? Data()
        guard info.terminal == true else { throw Failure(why: "this job has no terminal to type into") }
        guard info.state == JobInfo.running else { throw hasEnded }
        guard input.count <= maxInput else { throw Failure(why: "at most \(maxInput) bytes at once") }
        if req.cols != nil || req.rows != nil {
            let size = WindowSize(cols: req.cols ?? 0, rows: req.rows ?? 0, set: Int64(Date().timeIntervalSince1970 * 1e6))
            guard size.isValid else { throw badSize }
            try write(size, job, File.size)
        }
        guard !input.isEmpty else { return }

        let deadline = Date().addingTimeInterval(inputWait), path = job.appendingPathComponent(File.input).path
        func late() -> Bool { wait.isCancelled || Date() > deadline }
        var fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        while fd < 0, isLocked(job), !late() { // it is still coming up
            usleep(poll / 10)
            fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { throw hasEnded }
        defer { close(fd) }
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        var left = input[...]
        while !left.isEmpty {
            let n = left.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 { left = left.dropFirst(n); continue }
            switch errno {
            case EINTR: continue
            case EAGAIN where !late(): usleep(poll / 10)
            case EAGAIN: throw Failure(why: "the program doesn't read what is typed (\(left.count) bytes left)")
            default: throw hasEnded
            }
        }
    }

    // MARK: Output

    struct Part { var start: Int64, size: Int64, url: URL; var end: Int64 { start + size } }

    /// The parts of a terminal's output that are kept, oldest first.
    static func parts(_ job: URL) -> [Part] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: job.path)) ?? []
        let all = names.compactMap { name -> Part? in
            guard name.hasPrefix(File.part), let start = Int64(name.dropFirst(File.part.count)) else { return nil }
            let url = job.appendingPathComponent(name)
            var st = stat()
            return stat(url.path, &st) == 0 ? Part(start: start, size: Int64(st.st_size), url: url) : nil
        }.sorted { $0.start < $1.start }
        // One that could not be removed is of no use without what came after it.
        let gap = all.indices.dropFirst().last { all[$0 - 1].end != all[$0].start }
        return Array(all[(gap ?? 0)...])
    }

    /// Writes a terminal's output. Like `OutputCopy` it never fails: a full disk must not end the program.
    final class PartWriter {
        private let lock = NSLock()
        private let job: URL
        private let limit: Int64
        private var fd: Int32 = -1
        private var part: Part
        private var done = false

        init(_ job: URL, limit: Int = Jobs.partBytes) throws {
            self.job = job; self.limit = Int64(limit)
            part = Part(start: 0, size: 0, url: job)
            guard next(at: 0) else { throw Failure(why: String(cString: strerror(errno))) }
        }

        private func next(at start: Int64) -> Bool {
            let url = job.appendingPathComponent(File.part + String(format: "%016lld", start))
            let new = open(url.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
            guard new >= 0 else { return false }
            if fd >= 0 {
                close(fd)
                for old in Jobs.parts(job) where old.start < part.start { unlink(old.url.path) }
            }
            fd = new
            part = Part(start: start, size: 0, url: url)
            return true
        }

        func append(_ bytes: ArraySlice<UInt8>) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            if part.size >= limit { _ = next(at: part.end) } // if it can't, this one goes on
            bytes.withUnsafeBytes { all in
                var kept = 0
                while kept < all.count {
                    let n = Darwin.write(fd, all.baseAddress! + kept, all.count - kept)
                    if n > 0 { kept += n } else if errno != EINTR { break }
                }
                part.size += Int64(kept)
            }
        }
        /// Nothing is written after this returns.
        func finish() { lock.lock(); done = true; lock.unlock() }
    }

    static func readTerminal(_ job: URL, _ req: JobRequest, _ result: inout JobResult) throws {
        do { try readParts(job, req, &result) } catch { try readParts(job, req, &result) } // the oldest part went just then
    }

    private static func readParts(_ job: URL, _ req: JobRequest, _ result: inout JobResult) throws {
        let kept = parts(job)
        guard let oldest = kept.first?.start, let size = kept.last?.end else { return }
        let limit = Int64(min(max(req.maxBytes, 1), maxRead))
        result.outputSize = size
        result.outputTruncated = oldest > 0
        func read(_ from: Int64, _ count: Int64) throws -> Data {
            var out = Data()
            for p in kept where from + count > p.start && from < p.end {
                let file = try FileHandle(forReadingFrom: p.url)
                defer { try? file.close() }
                let at = max(from, p.start)
                try file.seek(toOffset: UInt64(at - p.start))
                out.append(try file.read(upToCount: Int(min(from + count, p.end) - at)) ?? Data())
            }
            return out
        }
        if let offset = req.offset {
            result.offset = max(oldest, min(offset, size))
            result.output = try read(result.offset, min(limit, size - result.offset))
            return
        }
        // The end, not from the middle of a line or an escape sequence, with the modes that hold there.
        let all = [UInt8](try read(oldest, size - oldest))
        var cut = max(0, all.count - Int(min(limit, Int64(tailBytes))))
        if cut > 0, let i = all[cut...].firstIndex(where: { $0 == 0x0A || $0 == 0x1B }) { cut = all[i] == 0x0A ? i + 1 : i }
        result.offset = oldest + Int64(cut)
        result.output = Data(all[cut...])
        let state = modes(all[..<cut])
        result.terminalState = state.isEmpty ? nil : state
    }

    /// Returns once there is output past `offset`, or the job ended.
    static func waitForOutput(_ job: URL, _ now: JobInfo, past offset: Int64, seconds: TimeInterval, _ wait: Wait) -> JobInfo {
        var info = now
        let began = Date()
        func size() -> Int64 {
            if let end = parts(job).last?.end { return end }
            var st = stat()
            return stat(job.appendingPathComponent(File.output).path, &st) == 0 ? Int64(st.st_size) : 0
        }
        while info.state == JobInfo.running, !wait.isCancelled, size() <= offset {
            let waited = Date().timeIntervalSince(began)
            guard waited < seconds else { break }
            usleep(waited < 1 ? poll / 20 : poll / 4) // soon after something was typed its echo is due
            info = inspect(job) ?? info
        }
        return info
    }

    /// The private modes (CSI ? n h) that matter to whoever comes back: cursor keys, wrapping, the
    /// cursor, the other screen, the mouse, pasting.
    private static let keptModes = ["1049", "1047", "47", "1", "7", "25", "1000", "1002", "1003", "1004", "1005", "1006", "1015", "2004"]

    /// The sequences that bring a fresh terminal into the modes that hold after `data`.
    static func modes(_ data: ArraySlice<UInt8>) -> Data {
        let on = UInt8(ascii: "h"), off = UInt8(ascii: "l")
        var set: [String: UInt8] = [:], keypad = false
        var rest = data
        while let i = rest.firstIndex(of: 0x1B), i + 1 < rest.endIndex {
            let kind = rest[i + 1]
            rest = rest[(i + 2)...]
            switch kind {
            case UInt8(ascii: "="): keypad = true
            case UInt8(ascii: ">"): keypad = false
            case UInt8(ascii: "c"): set = [:]; keypad = false // a full reset
            case UInt8(ascii: "["):
                guard rest.first == UInt8(ascii: "?"), let end = rest.firstIndex(where: { !(0x30...0x3F).contains($0) }),
                      rest[end] == on || rest[end] == off else { continue }
                for n in String(decoding: rest[(rest.startIndex + 1)..<end], as: UTF8.self).split(separator: ";") where keptModes.contains(String(n)) {
                    set[String(n)] = rest[end]
                }
                rest = rest[(end + 1)...]
            default: break
            }
        }
        var out = ""
        for n in keptModes {
            // Wrapping and the cursor are on to begin with.
            guard let v = set[n], v != (n == "7" || n == "25" ? on : off) else { continue }
            out += "\u{1B}[?\(n)\(v == on ? "h" : "l")"
        }
        return Data((out + (keypad ? "\u{1B}=" : "")).utf8)
    }

    // MARK: Supervisor

    /// The supervisor's end of a terminal. It can be hung up while others read and write it, which is
    /// all that ends a program of another user (sudo): no signal of ours reaches that.
    final class Master: @unchecked Sendable {
        private let lock = NSLock() // the descriptor, against its end
        private let fd: Int32
        private var closed = false

        init(_ fd: Int32) {
            self.fd = fd
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }

        /// Calls `f` with the descriptor, unless it is closed.
        func with(_ f: (Int32) -> Int32) -> Int32 { Int32(locked { Int(f($0)) }) }

        private func locked(_ f: (Int32) -> Int) -> Int {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { errno = EBADF; return -1 }
            return f(fd)
        }
        /// Calls `f` until it doesn't have to wait. The wait is short, to see a hangup.
        private func retry(_ events: Int32, _ f: (Int32) -> Int) -> Int {
            while true {
                var why: Int32 = 0
                let n = locked { let n = f($0); why = errno; return n }
                if n >= 0 { return n }
                guard why == EAGAIN || why == EINTR else { return -1 }
                lock.lock(); let gone = closed; lock.unlock()
                if gone { return -1 }
                var p = pollfd(fd: fd, events: Int16(events), revents: 0)
                _ = Darwin.poll(&p, 1, 100)
            }
        }
        func read(_ buffer: inout [UInt8]) -> Int { max(0, retry(POLLIN) { Darwin.read($0, &buffer, buffer.count) }) }

        func write(_ bytes: ArraySlice<UInt8>) -> Bool {
            var left = bytes
            while !left.isEmpty {
                let n = retry(POLLOUT) { fd in left.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) } }
                guard n >= 0 else { return false }
                left = left.dropFirst(n)
            }
            return true
        }
        func hangUp() {
            lock.lock(); defer { lock.unlock() }
            if !closed { closed = true; close(fd) }
        }
    }

    /// The command with a pseudo-terminal, in a session of its own.
    static func startTerminal(_ record: Record, _ job: URL) throws -> Running {
        func failed(_ what: String) -> Failure { Failure(why: "\(what): \(String(cString: strerror(errno)))") }
        let input = job.appendingPathComponent(File.input).path
        guard mkfifo(input, 0o600) == 0 else { throw failed("no pipe for input") }
        // For writing too, so that it doesn't end when whoever types goes away.
        let keys = open(input, O_RDWR | O_CLOEXEC)
        guard keys >= 0 else { throw failed("no pipe for input") }
        let fd = posix_openpt(O_RDWR | O_NOCTTY)
        guard fd >= 0, grantpt(fd) == 0, unlockpt(fd) == 0, let name = ptsname(fd) else { throw failed("no terminal") }
        let master = Master(fd)
        let device = String(cString: name)
        // Held until the command has it: a size needs an open terminal.
        let slave = open(device, O_RDWR | O_NOCTTY | O_CLOEXEC)
        guard slave >= 0 else { throw failed("no terminal") }
        defer { close(slave) }
        func resize(_ cols: Int, _ rows: Int) {
            var size = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
            _ = master.with { ioctl($0, TIOCSWINSZ, &size) }
        }
        let first: WindowSize? = read(job, File.size)
        if let first, first.isValid { resize(first.cols, first.rows) }

        var environment = ["TERM=xterm-256color"]
        let has = ProcessInfo.processInfo.environment
        if ["LC_ALL", "LC_CTYPE", "LANG"].allSatisfy({ (has[$0] ?? "").isEmpty }) { environment.append("LC_CTYPE=UTF-8") }
        var pid: pid_t = 0
        let shell = userShell()
        let command = record.command.isEmpty
            ? [shell, "-" + (shell as NSString).lastPathComponent] // a login shell, as over SSH
            : [MacRemoteOps.shell, MacRemoteOps.shell, "-c", record.command]
        let rc = MacRemoteOps.spawn([CommandLine.arguments[0], terminalCommand] + command, extraEnvironment: environment, terminal: device,
                                    flags: POSIX_SPAWN_SETSID, pid: &pid)
        guard rc == 0 else { throw Failure(why: String(cString: strerror(rc))) }

        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(keys, &buffer, buffer.count)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return }
                guard master.write(buffer[..<n]) else { return }
            }
        }
        Thread.detachNewThread { // the size, whenever it is set
            var last = first
            while true {
                usleep(poll)
                guard let now: WindowSize = read(job, File.size), now.isValid, now != last else { continue }
                if now.cols == last?.cols, now.rows == last?.rows {
                    // The program only hears of a size that is another one.
                    resize(now.cols, now.rows - 1)
                    usleep(poll / 2)
                }
                resize(now.cols, now.rows)
                last = now
            }
        }
        let leader = pid
        func signal(_ s: Int32) { for p in session(leader) { Darwin.kill(p, s) } }
        return Running(pid: pid, read: { master.read(&$0) }, askToEnd: {
            // What closing a terminal's window does. A shell has a process group for each of its jobs.
            signal(SIGHUP)
            signal(SIGCONT) // one that is stopped (Ctrl-Z) hears nothing
        }, kill: { signal(SIGKILL); master.hangUp() }, isAlive: { !session(leader).isEmpty })
    }

    /// Makes standard input the terminal of this session and becomes `program`. A terminal that
    /// posix_spawn opens isn't the session's yet: sh takes it itself, zsh doesn't, and then Ctrl-C,
    /// Ctrl-Z and /dev/tty don't work.
    static func takeTerminal(_ program: String, _ arguments: [String]) -> Never {
        _ = ioctl(0, UInt(TIOCSCTTY), 0)
        let words: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        execv(program, words)
        print("\(program): \(String(cString: strerror(errno)))")
        exit(127)
    }

    /// The processes of the session that `leader` began.
    static func session(_ leader: pid_t) -> [pid_t] {
        var all = [pid_t](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64)
        let n = proc_listallpids(&all, Int32(all.count * MemoryLayout<pid_t>.stride))
        return all.prefix(Int(max(0, n))).filter { $0 > 0 && getsid($0) == leader }
    }

    /// $SHELL, or what the user's account has.
    private static func userShell() -> String {
        if let s = ProcessInfo.processInfo.environment["SHELL"], s.hasPrefix("/") { return s }
        if let shell = getpwuid(getuid())?.pointee.pw_shell { return String(cString: shell) }
        return "/bin/zsh"
    }
}
