import Foundation
import VitrineCore
import VitrineVZ

/// `exec`, `push` and `pull` for a VM behind a gateway, which SSH from this Mac doesn't reach: through its guest agent.
enum AgentRoute {
    static func applies(to b: VMBundle) throws -> Bool { try b.loadConfig().network.mode == .gateway }

    private static func ask(_ request: VMControl.Request, in b: VMBundle, timeout: TimeInterval) throws -> VMControl.Response {
        switch try RemoteRouting.ask(request, in: b, timeout: timeout) {
        case .agent(let response): return response
        case .ssh(let why):
            throw VitrineError.unsupported("\(why). \(b.name) is offline or limited to allowed sites, so this works only through its guest agent")
        }
    }

    /// Returns the command's own exit code, for `vitrinectl` to end with.
    static func exec(_ command: String, in b: VMBundle) throws -> Int32 {
        let r = try ask(.init(op: .exec, command: command, timeout: 600), in: b, timeout: VMControl.remoteTimeout(forExec: 600))
        print(r.stdout ?? "", terminator: "")
        fflush(stdout)
        var notes = r.stderr ?? ""
        if r.stdoutTruncated == true || r.stderrTruncated == true { notes += "\n[output cut at \(AgentOutputLimit.kib) KiB]\n" }
        if r.timedOut == true { notes += "\n[stopped after 10 minutes; `vitrinectl job start` is for longer commands]\n" }
        FileHandle.standardError.write(Data(notes.utf8))
        return r.timedOut == true ? 124 : exitStatus(r.exitCode ?? 1)
    }

    /// A process's status keeps only 8 bits: a Windows code such as 256 must not become success.
    static func exitStatus(_ code: Int) -> Int32 {
        let low = Int32(code & 0xff)
        return low == 0 && code != 0 ? 1 : low
    }

    static func push(_ local: URL, to remote: String, in b: VMBundle) throws -> String {
        let r = try ask(.init(op: .pushFile, localPath: local.path, guestPath: remote), in: b, timeout: MCPServer.transferWait)
        return RemoteRouting.skippedNote(r.skipped)
    }

    /// Like scp: into `local` if that is a folder, else as `local`.
    static func pull(_ remote: String, to local: URL, in b: VMBundle) throws -> String {
        let fm = FileManager.default
        var isFolder: ObjCBool = false
        let exists = fm.fileExists(atPath: local.path, isDirectory: &isFolder)
        if exists, isFolder.boolValue {
            let r = try ask(.init(op: .pullFile, localPath: local.path, guestPath: remote), in: b, timeout: MCPServer.transferWait)
            return RemoteRouting.skippedNote(r.skipped)
        }
        // On the same disk as its destination, so that it arrives there whole or not at all.
        let staging = local.deletingLastPathComponent().appendingPathComponent(".vitrine-pull-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let r = try ask(.init(op: .pullFile, localPath: staging.path, guestPath: remote), in: b, timeout: MCPServer.transferWait)
        guard let item = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).first else {
            throw VitrineError.io("the guest sent no file")
        }
        try place(item, at: local)
        return RemoteRouting.skippedNote(r.skipped)
    }

    static func place(_ item: URL, at local: URL) throws {
        let isFolder = try item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        if isFolder, FileManager.default.fileExists(atPath: local.path) {
            throw VitrineError.io("\(local.path) is a file, and what the guest sent is a folder")
        }
        guard rename(item.path, local.path) == 0 else {
            throw VitrineError.io("can't write \(local.path): \(String(cString: strerror(errno)))")
        }
    }
}
