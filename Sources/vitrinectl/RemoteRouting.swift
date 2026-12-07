import Foundation
import VitrineCore
import VitrineVZ

/// MCP formatting of RemoteRouting's answers (the routing itself is in VitrineVZ).
extension RemoteRouting {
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
