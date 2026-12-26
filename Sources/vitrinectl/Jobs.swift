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
                   vitrinectl job start <name> --terminal [[--] <command…>]
                   vitrinectl job write <name> <id> [TEXT | --key NAME]… [-- TEXT]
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
            if words.first == "--terminal" {
                words.removeFirst()
                (call.terminal, call.cols, call.rows) = (true, TerminalKeys.cols, TerminalKeys.rows)
            }
            if words.first == "--" { words.removeFirst() }
            call.command = words.isEmpty ? nil : words.joined(separator: " ")
            guard call.command?.isEmpty == false || call.terminal == true else { throw usage }
            call.id = VMControl.JobCall.newID()
            return (vm, call)
        }
        if action != .list {
            guard !words.isEmpty else { throw usage }
            call.id = try checkedID(words.removeFirst())
        }
        if action == .write {
            guard !words.isEmpty else { throw usage }
            var input = Data(), afterText = false
            func text(_ s: String) { // words next to each other as they were typed
                input += Data(((afterText ? " " : "") + s).utf8)
                afterText = true
            }
            while !words.isEmpty {
                let word = words.removeFirst()
                if word == "--" { words.forEach(text); break }
                guard word.hasPrefix("--") else { text(word); continue }
                guard word == "--key", !words.isEmpty else { throw usage }
                input += try TerminalKeys.bytes(words.removeFirst())
                afterText = false
            }
            guard !input.isEmpty else { throw usage }
            call.input = input
            return (vm, call)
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

    /// The guest wasn't asked: its agent isn't connected, or too old.
    struct Unavailable: LocalizedError {
        var errorDescription: String?
    }

    static func ask(_ call: VMControl.JobCall, in bundle: VMBundle) throws -> VMControl.JobAnswer {
        let r: VMControl.Response
        do { r = try VMControl.send(VMControl.Request(op: .job, job: call), to: bundle, timeout: call.timeout) } catch let e as VMControl.OwnerUnreachable {
            throw e
        } catch where call.action == .start {
            // Not started again: list the jobs to see.
            throw VitrineError.backend("\(error.localizedDescription); job \(call.id ?? "") may have started all the same: list the jobs before you start it again")
        }
        if let answer = r.job, r.ok {
            // An owner that predates terminals starts a job without one.
            guard call.action == .start, call.terminal == true, answer.jobs.first?.terminal != true else { return answer }
            _ = try? VMControl.send(VMControl.Request(op: .job, job: .init(action: .stop, id: call.id)), to: bundle, timeout: call.timeout)
            throw VitrineError.backend("\(bundle.name) runs in an older Vitrine, which has no terminals: shut the VM down and start it again with this one")
        }
        // An owner that predates jobs can't decode the request; it says neither `via` nor `agentUnavailable`.
        guard r.via != nil || r.agentUnavailable != nil else {
            throw VitrineError.backend("\(bundle.name) runs in an older Vitrine, which has no jobs: shut the VM down and start it again with this one (\(r.error ?? "no answer"))")
        }
        if r.agentUnavailable == true { throw Unavailable(errorDescription: r.error) }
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
            let line = job.command.split(whereSeparator: \.isNewline).first.map(String.init) ?? (job.terminal == true ? "(shell)" : "")
            let command = line.count > 100 ? line.prefix(100) + "…" : line == job.command || job.command.isEmpty ? line : line + " …"
            return "\(job.id)  \(job.terminal == true ? "terminal, " : "")\(state(job, now: now))  \(command)"
        }.joined(separator: "\n")
    }

    /// What was read: where it is in the output, and where the next read goes on.
    static func position(_ a: VMControl.JobAnswer) -> String {
        guard a.size > 0 else { return "no output" + (a.jobs.first?.state == "running" ? " yet" : "") }
        var s = "output bytes \(a.offset)–\(a.nextOffset) of \(a.size)"
        if a.nextOffset < a.size || a.jobs.first?.state == "running" { s += "; next offset \(a.nextOffset)" }
        if a.truncated {
            s += a.jobs.first?.terminal == true ? "; the oldest is no longer kept" : "; the job wrote more than the guest keeps, the rest was dropped"
        }
        return s
    }

    static func formatRead(_ a: VMControl.JobAnswer, after before: String = "", now: Date = Date()) -> String {
        var a = a
        if a.jobs.first?.terminal == true {
            let (text, left) = TerminalText.plain(a.output, after: before)
            a.output = text
            if a.nextOffset < a.size || a.jobs.first?.state == "running" { a.nextOffset = max(a.offset, a.nextOffset - Int64(left)) }
        }
        let head = "job \(a.jobs.first?.id ?? "?") \(a.jobs.first.map { state($0, now: now) } ?? "unknown")\n\(position(a))"
        return a.output.isEmpty ? head : head + "\n" + a.output
    }

    /// What a job wrote. With an offset a terminal is waited for until it writes, another job until it ends.
    static func read(_ call: VMControl.JobCall, in bundle: VMBundle) throws -> VMControl.JobAnswer {
        guard call.offset != nil, (call.wait ?? 0) > 0 else { return try ask(call, in: bundle) }
        var now = call
        now.wait = 0
        let answer = try ask(now, in: bundle)
        guard let job = answer.jobs.first, job.state == "running" else { return answer }
        var call = call
        guard job.terminal == true else { return try ask(call, in: bundle) }
        // Nothing but the beginning of an escape sequence is nothing yet.
        guard answer.nextOffset >= answer.size, TerminalText.plain(answer.output).text.isEmpty else { return answer }
        call.waitForOutput = true
        call.offset = answer.nextOffset
        var more = try ask(call, in: bundle)
        if more.offset == answer.nextOffset { (more.output, more.offset) = (answer.output + more.output, answer.offset) }
        return more
    }

    /// Types into a terminal and returns what it wrote from then on, once it has been quiet for a
    /// moment or `wait` seconds have passed; and what it wrote before.
    static func type(_ id: String, _ input: (_ applicationKeys: Bool) throws -> Data, wait: Int, in bundle: VMBundle) throws -> (VMControl.JobAnswer, before: String) {
        let before = try ask(.init(action: .read, id: id), in: bundle)
        var modes = TerminalModes()
        modes.feed((before.terminalState ?? "") + before.output)
        _ = try ask(.init(action: .write, id: id, input: input(modes.isSet("1"))), in: bundle)
        let deadline = Date().addingTimeInterval(TimeInterval(wait))
        var all = try ask(.init(action: .read, id: id, offset: before.nextOffset, wait: min(wait, 1), waitForOutput: true), in: bundle)
        while Date() < deadline, all.jobs.first?.state == "running", all.output.utf8.count < 48 << 10 {
            Thread.sleep(forTimeInterval: 0.3)
            let more = try ask(.init(action: .read, id: id, offset: all.nextOffset), in: bundle)
            let quiet = more.output.isEmpty && !all.output.isEmpty
            (all.jobs, all.size, all.nextOffset, all.truncated) = (more.jobs, more.size, more.nextOffset, more.truncated)
            all.output += more.output
            if quiet { break }
        }
        return (all, before.output)
    }
}
