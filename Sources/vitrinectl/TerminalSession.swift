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

    private static func show(_ s: String) {
        var left = Array(s.utf8)[...]
        while !left.isEmpty {
            let n = left.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) }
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
        let first = try Jobs.ask(.init(action: .read, id: id), in: bundle)
        guard let job = first.jobs.first, job.terminal == true else {
            throw VitrineError.invalidConfig("job \(id) has no terminal; read it with `vitrinectl job read`")
        }
        FileHandle.standardError.write(Data("Terminal \(id) in \(bundle.name). Press Ctrl-] to leave it running.\n".utf8))

        var saved = termios()
        tcgetattr(STDIN_FILENO, &saved)
        var raw = saved
        cfmakeraw(&raw)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)

        let screen = Screen(saved: saved)
        screen.show((first.terminalState ?? "") + TerminalText.withoutQueries(first.output))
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
        let told = [SIGTERM, SIGHUP].map { s -> DispatchSourceSignal in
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
                        screen.leave("lost \(bundle.name): \(error.localizedDescription)\n\(left(id, bundle))", code: 1)
                    }
                    usleep(500_000)
                }
            }
        }

        var buf = [UInt8](repeating: 0, count: 16 << 10)
        while true {
            let n = read(STDIN_FILENO, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            let typed = buf[0..<max(0, n)], end = typed.firstIndex(of: 0x1D) // Ctrl-]
            let input = Data(typed[..<(end ?? typed.endIndex)])
            if !input.isEmpty {
                writer.async {
                    // Not sent again: it may have arrived.
                    do { _ = try Jobs.ask(.init(action: .write, id: id, input: input), in: bundle) } catch { screen.show("\u{7}") }
                }
            }
            if n <= 0 || end != nil {
                writer.sync {}
                _ = (resized, told)
                screen.leave(left(id, bundle), code: 0)
            }
        }
    }

    static func left(_ id: String, _ bundle: VMBundle) -> String {
        let name = bundle.name.allSatisfy { $0.isLetter || $0.isNumber || "-_.".contains($0) } ? bundle.name : "\"\(bundle.name)\""
        return "Left terminal \(id) running. To come back: vitrinectl terminal \(name) \(id)"
    }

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
            FileHandle.standardError.write(Data("\n\(message)\n".utf8))
            exit(code)
        }
    }
}
