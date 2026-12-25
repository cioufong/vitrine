import Foundation
import VitrineCore
import VitrineAgentProtocol

/// Answers the control socket's `exec`, `pushFile`, `pullFile` and `job` requests with a VM's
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
            case .job:
                guard let call = request.job else { throw VitrineError.invalidConfig("no job request") }
                return VMControl.Response(ok: true, via: "agent", job: try await job(call, ops: ops))
            default:
                throw VitrineError.invalidConfig("not an agent operation: \(request.op.rawValue)")
            }
        } catch RemoteOpsError.unavailable(let why) where request.op == .job {
            return VMControl.Response(ok: false, error: why + " (jobs need a current Vitrine agent in the guest)",
                                      agentUnavailable: true)
        } catch let error as RemoteOpsError where request.job?.action == .start && (error == .timedOut || error == .disconnected) {
            // Not started again: list the jobs to see.
            return VMControl.Response(ok: false, error: "\(error.localizedDescription); job \(request.job?.id ?? "") may have started all the same: list the jobs before you start it again",
                                      via: "agent")
        } catch RemoteOpsError.unavailable(let why) {
            return VMControl.Response(ok: false, error: why, agentUnavailable: true)
        } catch RemoteOpsError.timedOut {
            return VMControl.Response(ok: false, error: RemoteOpsError.timedOut.localizedDescription, via: "agent", timedOut: true)
        } catch {
            return VMControl.Response(ok: false, error: error.localizedDescription, via: "agent")
        }
    }

    private static func job(_ call: VMControl.JobCall, ops: AgentRemoteOps) async throws -> VMControl.JobAnswer {
        let r = try await ops.job(JobRequest(id: 0, action: call.action.rawValue, job: call.id, command: call.command,
                                             offset: call.offset, maxBytes: AgentRemoteOps.maxJobRead,
                                             waitSeconds: min(max(call.wait ?? 0, 0), VMControl.JobCall.maxWait),
                                             terminal: call.terminal, cols: call.cols, rows: call.rows, input: call.input,
                                             waitForOutput: call.waitForOutput))
        // The guest's numbers are only trusted in a range where arithmetic with them can't overflow.
        guard r.output.count <= AgentRemoteOps.maxJobRead, (0...(1 << 50)).contains(r.outputSize),
              (0...r.outputSize).contains(r.offset), Int64(r.output.count) <= r.outputSize - r.offset else {
            throw RemoteOpsError.guest("the guest agent sent an impossible answer")
        }
        func date(_ seconds: Int64) -> Date { Date(timeIntervalSince1970: TimeInterval(min(max(seconds, 0), 1 << 40))) }
        let jobs = r.jobs.map { j in
            VMControl.Job(id: j.job, command: j.command, state: j.state, started: date(j.started), ended: j.ended.map(date),
                          exitCode: j.exitCode, reason: j.reason, terminal: j.terminal)
        }
        guard call.action == .read else { return VMControl.JobAnswer(jobs: jobs) }
        let more = r.offset + Int64(r.output.count) < r.outputSize || jobs.first?.state == JobInfo.running
        let (start, end) = wholeCharacters(r.output, fromMiddle: call.offset == nil && r.offset > 0, more: more)
        let bytes = [UInt8](r.output)[start..<end]
        return VMControl.JobAnswer(jobs: jobs, output: String(decoding: bytes, as: UTF8.self), offset: r.offset + Int64(start),
                                   nextOffset: r.offset + Int64(end), size: r.outputSize, truncated: r.outputTruncated,
                                   terminalState: r.terminalState.map { String(decoding: $0.prefix(1024), as: UTF8.self) })
    }

    /// The part of `data` that doesn't cut a UTF-8 character in two: without the rest of one at the
    /// start (`fromMiddle`: it begins anywhere), and without the beginning of one at the end when
    /// `more` output follows, which the next read then returns whole.
    nonisolated static func wholeCharacters(_ data: Data, fromMiddle: Bool, more: Bool) -> (start: Int, end: Int) {
        let bytes = [UInt8](data)
        func continues(_ i: Int) -> Bool { bytes[i] & 0xC0 == 0x80 }
        var start = 0
        if fromMiddle { while start < min(3, bytes.count), continues(start) { start += 1 } }
        guard more else { return (start, bytes.count) }
        var lead = bytes.count - 1
        while lead > start, bytes.count - lead < 4, continues(lead) { lead -= 1 }
        guard lead >= start else { return (start, bytes.count) }
        let length = bytes[lead] >= 0xF0 ? 4 : bytes[lead] >= 0xE0 ? 3 : bytes[lead] >= 0xC0 ? 2 : 1
        return (start, lead + length > bytes.count ? lead : bytes.count)
    }
}
