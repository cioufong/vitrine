import Foundation
import Darwin
@testable import VitrineQEMU
import VitrineCore

/// A stand-in QEMU monitor on a Unix socket: answers every connection's commands from `reply`
/// (the "return" or "error" JSON object for a command name) and records what each session sent.
final class ScriptedQMPServer: @unchecked Sendable {
    private let listener: Int32
    private let path: String
    private let reply: @Sendable (String) -> String
    private let lock = NSLock()
    private var sessions: [[String]] = []
    private var thread: Thread?

    init(path: String, reply: @escaping @Sendable (String) -> String) throws {
        self.path = path
        unlink(path)
        listener = try UnixSocket.listen(path: path)
        self.reply = reply
        let t = Thread { [unowned self] in self.serve() }
        thread = t
        t.start()
    }

    /// Commands each session sent, in order (the handshake's qmp_capabilities included).
    var commands: [[String]] { lock.lock(); defer { lock.unlock() }; return sessions }
    var allCommands: [String] { commands.flatMap { $0 } }

    func stop() {
        Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        unlink(path)
    }

    private func serve() {
        while let fd = accept() {
            lock.lock(); sessions.append([]); let index = sessions.count - 1; lock.unlock()
            Thread { [unowned self] in self.session(fd, index) }.start()
        }
    }

    private func session(_ fd: Int32, _ index: Int) {
        defer { Darwin.close(fd) }
        guard UnixSocket.writeAll(fd, Data(#"{"QMP": {"version": {}, "capabilities": []}}"#.utf8 + [0x0A])) else { return }
        while let line = try? UnixSocket.readLine(fd, limit: 1 << 16),
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let cmd = obj["execute"] as? String {
            lock.lock(); sessions[index].append(cmd); lock.unlock()
            let answer = cmd == "qmp_capabilities" ? #"{"return": {}}"# : reply(cmd)
            guard UnixSocket.writeAll(fd, Data(answer.utf8 + [0x0A])) else { return }
        }
    }

    private func accept() -> Int32? {
        let fd = Darwin.accept(listener, nil, nil)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }
}
