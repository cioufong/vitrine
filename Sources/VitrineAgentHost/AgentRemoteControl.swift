import Foundation
import VitrineCore
import VitrineAgentProtocol

/// Answers the control socket's `exec`, `pushFile` and `pullFile` requests with a VM's
/// `AgentRemoteOps` (nil while no agent session exists).
@MainActor
public enum AgentRemoteControl {
    public static let defaultTimeout = 600
    public static let maxTimeout = 3600

    public static func handle(_ request: VMControl.Request, ops: AgentRemoteOps?) async -> VMControl.Response {
        guard let ops else {
            return VMControl.Response(ok: false, error: "the guest agent isn't connected (it may still be starting, or nobody is logged in)",
                                      agentUnavailable: true)
        }
        do {
            switch request.op {
            case .exec:
                guard let command = request.command, !command.isEmpty else { throw VitrineError.invalidConfig("no command") }
                let timeout = min(max(request.timeout ?? defaultTimeout, 1), maxTimeout)
                let r = try await ops.exec(command, timeout: TimeInterval(timeout))
                if let error = r.error, r.exitCode == nil, !r.timedOut {
                    return VMControl.Response(ok: false, error: error, via: "agent")
                }
                return VMControl.Response(ok: true, via: "agent", exitCode: r.exitCode,
                                          stdout: String(decoding: r.stdout, as: UTF8.self),
                                          stderr: String(decoding: r.stderr, as: UTF8.self),
                                          stdoutTruncated: r.stdoutTruncated, stderrTruncated: r.stderrTruncated,
                                          timedOut: r.timedOut)
            case .pushFile:
                guard let local = request.localPath, let guest = request.guestPath, !guest.isEmpty else {
                    throw VitrineError.invalidConfig("pushFile needs localPath and guestPath")
                }
                let skipped = try await ops.push(URL(fileURLWithPath: local), to: guest)
                return VMControl.Response(ok: true, via: "agent", skipped: skipped.isEmpty ? nil : skipped)
            case .pullFile:
                guard let local = request.localPath, let guest = request.guestPath, !guest.isEmpty else {
                    throw VitrineError.invalidConfig("pullFile needs localPath and guestPath")
                }
                let landed = try await ops.pull(guest, into: URL(fileURLWithPath: local, isDirectory: true))
                return VMControl.Response(ok: true, via: "agent", paths: [landed.url.path],
                                          skipped: landed.skipped.isEmpty ? nil : landed.skipped)
            default:
                throw VitrineError.invalidConfig("not an agent operation: \(request.op.rawValue)")
            }
        } catch RemoteOpsError.unavailable(let why) {
            return VMControl.Response(ok: false, error: why, agentUnavailable: true)
        } catch RemoteOpsError.timedOut {
            return VMControl.Response(ok: false, error: RemoteOpsError.timedOut.localizedDescription, via: "agent", timedOut: true)
        } catch {
            return VMControl.Response(ok: false, error: error.localizedDescription, via: "agent")
        }
    }
}
