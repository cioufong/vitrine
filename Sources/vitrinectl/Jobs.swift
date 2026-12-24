import Foundation
import VitrineCore
import VitrineVZ

/// Commands that go on in the guest by themselves (`vitrinectl job`, the MCP tools *_job), through
/// the VM's owner and the guest agent; there is no way over SSH.
enum Jobs {
    /// `vitrinectl job …`. The command of `start` is everything after the VM's name, as with `exec`.
    static func parse(_ words: ArraySlice<String>) throws -> (vm: String, call: VMControl.JobCall) {
        let usage = VitrineError.invalidConfig("""
            usage: vitrinectl job start <name> [--] <command…>
                   vitrinectl job read <name> <id> [--from BYTE] [--wait SECONDS]
                   vitrinectl job stop <name> <id>
                   vitrinectl job list <name>
            """)
        var words = Array(words)
        guard words.count >= 2, let action = VMControl.JobCall.Action(rawValue: words.removeFirst()) else { throw usage }
        let vm = words.removeFirst()
        guard !vm.hasPrefix("-") else { throw usage }
        var call = VMControl.JobCall(action: action)
        if action == .start {
            if words.first == "--" { words.removeFirst() }
            call.command = words.joined(separator: " ")
            guard call.command?.isEmpty == false else { throw usage }
            call.id = VMControl.JobCall.newID()
            return (vm, call)
        }
        if action != .list {
            guard !words.isEmpty else { throw usage }
            call.id = try checkedID(words.removeFirst())
        }
        while !words.isEmpty {
            let option = words.removeFirst()
            guard action == .read, let value = words.first.flatMap({ Int64($0) }), value >= 0 else { throw usage }
            words.removeFirst()
            switch option {
            case "--from": call.offset = value
            case "--wait": call.wait = try checkedWait(Int(value))
            default: throw usage
            }
        }
        return (vm, call)
    }

    static func checkedID(_ id: String) throws -> String {
        let id = id.lowercased()
        guard id.count == 8, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw VitrineError.invalidConfig("\(id) is not a job ID (eight digits or letters a–f, as shown when it was started)")
        }
        return id
    }

    static func checkedWait(_ seconds: Int) throws -> Int {
        guard (0...VMControl.JobCall.maxWait).contains(seconds) else {
            throw VitrineError.invalidConfig("a read waits at most \(VMControl.JobCall.maxWait) seconds; read again to wait longer")
        }
        return seconds
    }

    static func ask(_ call: VMControl.JobCall, in bundle: VMBundle) throws -> VMControl.JobAnswer {
        let r: VMControl.Response
        do { r = try VMControl.send(VMControl.Request(op: .job, job: call), to: bundle, timeout: call.timeout) } catch let e as VMControl.OwnerUnreachable {
            throw e
        } catch where call.action == .start {
            // Not started again: list the jobs to see.
            throw VitrineError.backend("\(error.localizedDescription); job \(call.id ?? "") may have started all the same: list the jobs before you start it again")
        }
        if let answer = r.job, r.ok { return answer }
        // An owner that predates jobs can't decode the request; it says neither `via` nor `agentUnavailable`.
        guard r.via != nil || r.agentUnavailable != nil else {
            throw VitrineError.backend("\(bundle.name) runs in an older Vitrine, which has no jobs: shut the VM down and start it again with this one (\(r.error ?? "no answer"))")
        }
        throw VitrineError.backend(r.error ?? "the guest agent failed")
    }

    /// One line about a job, without its command.
    static func state(_ job: VMControl.Job, now: Date = Date()) -> String {
        let seconds = max(0, Int((job.ended ?? now).timeIntervalSince(job.started)))
        let time = seconds < 60 ? "\(seconds) s" : seconds < 3600 ? "\(seconds / 60) min \(seconds % 60) s" : "\(seconds / 3600) h \(seconds % 3600 / 60) min"
        switch job.state {
        case "running": return "running for \(time)"
        case "ended":
            if let code = job.exitCode { return "ended after \(time), exit code \(code)" }
            return "ended after \(time): \(job.reason ?? "no exit code")"
        default: return "\(job.state): \(job.reason ?? "unknown")"
        }
    }

    static func formatList(_ jobs: [VMControl.Job], now: Date = Date()) -> String {
        guard !jobs.isEmpty else { return "no jobs" }
        return jobs.map { job in
            let line = job.command.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let command = line.count > 100 ? line.prefix(100) + "…" : line == job.command ? line : line + " …"
            return "\(job.id)  \(state(job, now: now))  \(command)"
        }.joined(separator: "\n")
    }

    /// What was read: where it is in the output, and where the next read goes on.
    static func position(_ a: VMControl.JobAnswer) -> String {
        guard a.size > 0 else { return "no output" + (a.jobs.first?.state == "running" ? " yet" : "") }
        var s = "output bytes \(a.offset)–\(a.nextOffset) of \(a.size)"
        if a.nextOffset < a.size || a.jobs.first?.state == "running" { s += "; next offset \(a.nextOffset)" }
        if a.truncated { s += "; the job wrote more than the guest keeps, the rest was dropped" }
        return s
    }

    static func formatRead(_ a: VMControl.JobAnswer, now: Date = Date()) -> String {
        let head = "job \(a.jobs.first?.id ?? "?") \(a.jobs.first.map { state($0, now: now) } ?? "unknown")\n\(position(a))"
        return a.output.isEmpty ? head : head + "\n" + a.output
    }
}
