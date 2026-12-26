import Foundation
import VitrineCore

/// `vitrinectl terminal`: a guest's terminal in this one. It is a job of the guest's (see `Jobs`), so
/// it goes on when this ends, and can be come back to.
enum TerminalSession {
    enum Open: Equatable { case new(command: String?), existing(String) }

    static func parse(_ words: ArraySlice<String>) throws -> (vm: String, open: Open) {
        let usage = VitrineError.invalidConfig("""
            usage: vitrinectl terminal <name>                  the user's shell
                   vitrinectl terminal <name> -- <command…>    a command
                   vitrinectl terminal <name> <id>             one that is there already (`vitrinectl job list`)
            """)
        guard let vm = words.first, !vm.hasPrefix("-") else { throw usage }
        let rest = Array(words.dropFirst())
        if rest.isEmpty { return (vm, .new(command: nil)) }
        if rest[0] == "--" {
            guard rest.count > 1 else { throw usage }
            return (vm, .new(command: rest.dropFirst().joined(separator: " ")))
        }
        guard rest.count == 1 else { throw usage }
        return (vm, .existing(try Jobs.checkedID(rest[0])))
    }

    /// How long the guest may be out of reach, as while its agent is updated.
    private static let patience: TimeInterval = 60
    /// Seconds one read waits: a read goes on in the guest for that long after this has ended.
    private static let readWait = 10

    private static func size() -> (cols: Int, rows: Int) {
        var w = winsize()
        guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &w) == 0, w.ws_col >= 2, w.ws_row >= 2 else { return (80, 24) }
        return (min(Int(w.ws_col), 1000), min(Int(w.ws_row), 1000))
    }

    /// Whatever becomes of the terminal: `FileHandle` would raise an exception once its window is closed.
    private static func show(_ s: String, on fd: Int32 = STDOUT_FILENO) {
        var left = Array(s.utf8)[...]
        while !left.isEmpty {
            let n = left.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n > 0 { left = left.dropFirst(n) } else if errno != EINTR { return }
        }
    }

    static func run(_ open: Open, in bundle: VMBundle) throws -> Never {
        guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
            throw VitrineError.unsupported("this needs a terminal; in a script use `vitrinectl job start <name> --terminal`, `job write` and `job read`")
        }
        let id: String, now = size()
        switch open {
        case .new(let command):
            id = VMControl.JobCall.newID()
            _ = try Jobs.ask(.init(action: .start, id: id, command: command, terminal: true, cols: now.cols, rows: now.rows), in: bundle)
        case .existing(let existing):
            id = existing
        }
        let hello = "Terminal \(id) in \(bundle.name). Press Ctrl-] to leave it running.\n"
        if case .new = open { show(hello, on: STDERR_FILENO) } // whatever happens from here on, it is there
        let first = try Jobs.ask(.init(action: .read, id: id), in: bundle)
        guard let job = first.jobs.first, job.terminal == true else {
            throw VitrineError.invalidConfig("job \(id) has no terminal; read it with `vitrinectl job read` (or \(bundle.name) runs in an older Vitrine)")
        }
        if case .existing = open { show(hello, on: STDERR_FILENO) }

        var saved = termios()
        tcgetattr(STDIN_FILENO, &saved)
        var raw = saved
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)

        let screen = Screen(saved: saved)
        if case .new = open { screen.show(first.output) } else {
            screen.show((first.terminalState ?? "") + TerminalText.withoutQueries(first.output))
        }
        guard job.state == "running" else { screen.leave(ended(job, id), code: code(job)) }

        // Coming back: the size is set, new or not, and full-screen programs draw themselves again.
        let writer = DispatchQueue(label: "vitrine.terminal.write")
        func resize() {
            let s = size()
            writer.async { _ = try? Jobs.ask(.init(action: .write, id: id, cols: s.cols, rows: s.rows), in: bundle) }
        }
        if case .existing = open { resize() }
        signal(SIGWINCH, SIG_IGN)
        let resized = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: writer)
        resized.setEventHandler { resize() }
        resized.resume()
        // Told to end: the terminal here is put in order first.
        let told = [SIGTERM, SIGHUP, SIGINT, SIGQUIT].map { s -> DispatchSourceSignal in
            signal(s, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: s, queue: .global())
            source.setEventHandler { screen.leave(left(id, bundle), code: 0) }
            source.resume()
            return source
        }

        Thread.detachNewThread {
            var next = first.nextOffset, reached = Date()
            while true {
                do {
                    let a = try Jobs.ask(.init(action: .read, id: id, offset: next, wait: readWait, waitForOutput: true), in: bundle)
                    reached = Date()
                    screen.show(a.output)
                    next = a.nextOffset
                    if let job = a.jobs.first, job.state != "running", a.nextOffset >= a.size { screen.leave(ended(job, id), code: code(job)) }
                    // Only the beginning of a character is there.
                    if a.output.isEmpty, a.size > next { usleep(20_000) }
                } catch {
                    if Date().timeIntervalSince(reached) > patience {
                        screen.leave("lost \(bundle.name): \(error.localizedDescription)\nIf the guest still runs, so does the terminal. \(comeBack(id, bundle))", code: 1)
                    }
                    usleep(500_000)
                }
            }
        }

        let keys = Keys(id: id, bundle: bundle, queue: writer) { screen.show("\u{7}") }
        var buf = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            var n = read(STDIN_FILENO, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            var typed = Array(buf[0..<max(0, n)]), found = TerminalLeave.find(in: typed)
            while found == .maybe { // the rest is there at once, unless it was the Escape key
                var p = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 30) > 0 else { break }
                n = read(STDIN_FILENO, &buf, buf.count)
                guard n > 0 else { break }
                typed += buf[0..<n]
                found = TerminalLeave.find(in: typed)
            }
            var end = n <= 0
            if case .at(let i) = found { (typed, end) = (Array(typed[..<i]), true) }
            if !typed.isEmpty { keys.type(Data(typed)) }
            if end {
                let all = keys.wait(seconds: 2)
                _ = (resized, told)
                screen.leave(left(id, bundle) + (all ? "" : "\nThe last keys may not have arrived."), code: 0)
            }
        }
    }

    /// What is typed, sent in order; what comes while a request is under way goes with the next.
    private final class Keys: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting = Data()
        private let id: String, bundle: VMBundle, queue: DispatchQueue, failed: () -> Void
        private static let most = 32 << 10

        init(id: String, bundle: VMBundle, queue: DispatchQueue, failed: @escaping () -> Void) {
            self.id = id; self.bundle = bundle; self.queue = queue; self.failed = failed
        }
        func type(_ d: Data) {
            lock.lock(); waiting += d; lock.unlock()
            queue.async { self.send() }
        }
        private func send() {
            lock.lock()
            let next = Data(waiting.prefix(Self.most))
            waiting = Data(waiting.dropFirst(next.count))
            lock.unlock()
            guard !next.isEmpty else { return }
            let began = Date()
            while true {
                do { _ = try Jobs.ask(.init(action: .write, id: id, input: next), in: bundle); return } catch {
                    // Not sent again if it may have arrived.
                    guard error is VMControl.OwnerUnreachable || error is Jobs.Unavailable, Date().timeIntervalSince(began) < patience else { return failed() }
                    usleep(500_000)
                }
            }
        }
        /// False if not everything was sent by then.
        func wait(seconds: TimeInterval) -> Bool {
            let sent = DispatchSemaphore(value: 0)
            queue.async { sent.signal() }
            return sent.wait(timeout: .now() + seconds) == .success
        }
    }

    private static func comeBack(_ id: String, _ bundle: VMBundle) -> String {
        let name = bundle.name.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } ? bundle.name : "\"\(bundle.name)\""
        return "To come back: vitrinectl terminal \(name) \(id)"
    }
    static func left(_ id: String, _ bundle: VMBundle) -> String { "Left terminal \(id) running. \(comeBack(id, bundle))" }

    static func ended(_ job: VMControl.Job, _ id: String) -> String { "Terminal \(id) \(Jobs.state(job))" }

    static func code(_ job: VMControl.Job) -> Int32 { job.exitCode.map { Int32(truncatingIfNeeded: $0) & 0xFF } ?? 1 }

    /// This terminal, which is put back in order at the end, once.
    private final class Screen: @unchecked Sendable {
        private let lock = NSLock()
        private var saved: termios
        private var modes = TerminalModes()
        init(saved: termios) { self.saved = saved }

        func show(_ s: String) {
            guard !s.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            modes.feed(s)
            TerminalSession.show(s)
        }
        func leave(_ message: String, code: Int32) -> Never {
            lock.lock() // for good
            TerminalSession.show(modes.undo)
            tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
            TerminalSession.show("\n\(message)\n", on: STDERR_FILENO)
            exit(code)
        }
    }
}
