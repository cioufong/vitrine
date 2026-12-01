import Foundation
import VitrineCore
import VitrineVZ

/// How the MCP tools exec, push_file and pull_file reach the guest: through the VM owner's
/// agent session first, over SSH only when nothing reached the guest (no owner, no agent, or an
/// owner too old to know the request).
enum RemoteRouting {
    enum Outcome {
        /// The owner's agent answered (ok); for exec, the command's result.
        case agent(VMControl.Response)
        /// Nothing reached the guest; use SSH. The reason is kept for the error if SSH fails too.
        case ssh(String)
    }

    /// Something reached the guest and failed: reported as is, never retried over SSH.
    struct Failure: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func ask(_ request: VMControl.Request, timeout: TimeInterval,
                    send: (VMControl.Request, TimeInterval) throws -> VMControl.Response) throws -> Outcome {
        let response: VMControl.Response
        do { response = try send(request, timeout) } catch let e as VMControl.OwnerUnreachable {
            return .ssh(e.message)
        }
        if response.ok { return .agent(response) }
        let message = response.error ?? "the guest agent failed"
        // `via` is set once the owner handed the request to the agent. Without it the agent was
        // unavailable, or the owner predates these operations and couldn't decode the request.
        if response.via == nil { return .ssh(message) }
        throw Failure(message: message)
    }

    static func ask(_ request: VMControl.Request, in bundle: VMBundle, timeout: TimeInterval) throws -> Outcome {
        try ask(request, timeout: timeout) { r, t in try VMControl.send(r, to: bundle, timeout: t) }
    }

    static func bothFailed(agent: String, ssh: Error) -> Error {
        // The command ran over SSH and exited non-zero (or a copy failed there): that is SSH's answer.
        if case AgentInstaller.SSHError.commandFailed(let m) = ssh { return Failure(message: "via SSH · \(m)") }
        return Failure(message: "The guest agent couldn't be used (\(agent)), and SSH failed too: \(ssh.localizedDescription)")
    }

    /// The line naming links a folder copy left out (empty when none).
    static func skippedNote(_ skipped: [String]?) -> String {
        guard let skipped, !skipped.isEmpty else { return "" }
        let n = skipped.count
        let list = skipped.prefix(10).joined(separator: ", ") + (n > 10 ? ", …" : "")
        return "\nLeft out \(n) link\(n == 1 ? " that points" : "s that point") outside the folder: \(list)"
    }

    static func formatExec(_ r: VMControl.Response) -> String {
        var lines: [String] = []
        if r.timedOut == true {
            lines.append("via agent · timed out (the command was stopped)")
        } else {
            lines.append("via agent · exit code \(r.exitCode.map(String.init) ?? "unknown")")
        }
        let limit = "\(AgentOutputLimit.kib) KiB"
        var any = false
        for (name, text, cut) in [("stdout", r.stdout ?? "", r.stdoutTruncated == true), ("stderr", r.stderr ?? "", r.stderrTruncated == true)]
        where !text.isEmpty || cut {
            lines.append("\(name)\(cut ? " (truncated to \(limit))" : ""):\n\(text)")
            any = true
        }
        if !any { lines.append("(no output)") }
        if let hint = r.hint, !hint.isEmpty { lines.append(hint) }
        return lines.joined(separator: "\n")
    }
}

/// The per-stream output cap the owner asks the agent for (AgentRemoteOps.maxOutputBytes).
enum AgentOutputLimit { static let kib = 256 }
