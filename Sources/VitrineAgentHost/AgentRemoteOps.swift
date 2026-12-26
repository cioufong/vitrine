import Foundation
import VitrineAgentProtocol

public enum RemoteOpsError: Error, LocalizedError, Equatable {
    /// Nothing was sent to the guest (agent not connected, or too old): the caller may use SSH.
    case unavailable(String)
    /// The guest agent tried and failed; the message is its own.
    case guest(String)
    /// No answer before the deadline; the guest was told to stop.
    case timedOut
    /// The agent's connection closed while waiting.
    case disconnected

    public var errorDescription: String? {
        switch self {
        case .unavailable(let m): return m
        case .guest(let m): return m
        case .timedOut: return "the guest agent didn't finish in time"
        case .disconnected: return "the guest agent disconnected"
        }
    }
}

/// Runs commands and copies files through a guest agent that offers "exec" and "fileCopy".
/// Main-thread only, like `AgentSession`.
@MainActor
public final class AgentRemoteOps {
    public static let maxOutputBytes = 256 << 10
    /// Chunks sent ahead of the guest's acks (matches the agents' pull window).
    public static let window: Int64 = 4

    /// How long past a command's own timeout to wait for its result before giving up.
    var execSlack: TimeInterval = 15
    /// How long a job request may take besides what it waits for (stopping one takes up to 10 s,
    /// starting one up to 15 s).
    var jobSlack: TimeInterval = 25
    /// The longest a file copy may take.
    public var transferTimeout: TimeInterval = 3600

    private let session: AgentSession
    private var nextID: UInt32 = 1
    private var ops: [UInt32: Op] = [:]

    /// One request waiting for the guest.
    private final class Op {
        var events: [AgentMessage] = []
        var failure: RemoteOpsError?
        var waiter: CheckedContinuation<Void, Never>?
        func wake() { waiter?.resume(); waiter = nil }
    }

    public init(session: AgentSession) {
        self.session = session
        session.onRemoteOp = { [weak self] m in self?.deliver(m) }
        session.onRemoteClose = { [weak self] in self?.failAll(.disconnected) }
    }

    /// Fails everything still waiting (the session closed).
    public func failAll(_ error: RemoteOpsError) {
        for op in ops.values { op.failure = error; op.wake() }
        ops = [:]
    }

    // MARK: Requests

    public func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult {
        let (id, op) = try begin("exec")
        defer { ops[id] = nil }
        try send(.execRequest(ExecRequest(id: id, command: command, timeoutSeconds: max(1, Int(timeout.rounded(.up))),
                                          maxOutputBytes: Self.maxOutputBytes)))
        let deadline = watchdog(id, op, after: timeout + execSlack)
        defer { deadline.cancel() }
        while true {
            switch try await nextEvent(op) {
            case .execResult(let r): return r
            default: continue
            }
        }
    }

    /// The most job output one request asks for.
    public static let maxJobRead = 64 << 10

    /// Starts, reads, stops or lists jobs: commands the guest keeps running by itself. `request.id`
    /// is set here.
    public func job(_ request: JobRequest) async throws -> JobResult {
        let forTerminal = request.terminal == true || request.waitForOutput == true || request.action == JobRequest.write
        let (id, op) = try begin(forTerminal ? "terminals" : "jobs")
        defer { ops[id] = nil }
        var request = request
        request.id = id
        try send(.jobRequest(request))
        let deadline = watchdog(id, op, after: TimeInterval(request.waitSeconds) + jobSlack)
        defer { deadline.cancel() }
        while true {
            if case .jobResult(let r) = try await nextEvent(op) {
                if let error = r.error { throw RemoteOpsError.guest(error) }
                return r
            }
        }
    }

    /// Copies the file or folder at `local` to `guestPath` (inside it when it is a folder) and
    /// returns the links the guest left out because they pointed outside the folder.
    @discardableResult
    public func push(_ local: URL, to guestPath: String) async throws -> [String] {
        let (id, op) = try begin("fileCopy")
        defer { ops[id] = nil }
        let sender = try FileSender(item: local, id: id)
        defer { sender.close() }
        let h = sender.header
        try send(.filePush(FilePush(id: id, path: guestPath, name: h.name, kind: h.kind, size: h.size, mode: h.mode)))
        let deadline = watchdog(id, op, after: transferTimeout)
        defer { deadline.cancel() }
        do { return try await pushChunks(id, op, sender) } catch {
            // Failed on this side (unreadable source, tar error): the guest drops its partial copy.
            if !(error is RemoteOpsError) { _ = session.send(.remoteCancel(RemoteCancel(id: id))) }
            throw error
        }
    }

    private func pushChunks(_ id: UInt32, _ op: Op, _ sender: FileSender) async throws -> [String] {
        var acked: Int64 = -1, sent: Int64 = 0, lastSent = false, skipped: [String] = []
        func absorb(_ m: AgentMessage) throws -> Bool {
            switch m {
            case .fileAck(let a): acked = max(acked, Int64(a.seq)); return false
            case .fileResult(let r):
                guard r.ok else { throw RemoteOpsError.guest(r.error ?? "the guest couldn't write the file") }
                guard lastSent else { throw RemoteOpsError.guest("the guest ended the copy early") }
                skipped = r.skipped ?? []
                return true
            default: return false
            }
        }
        while true {
            // Take whatever arrived without waiting, then wait only when the window is full.
            while let m = op.events.first { op.events.removeFirst(); if try absorb(m) { return skipped } }
            if let failure = op.failure { throw failure }
            if lastSent || sent - acked > Self.window {
                if try absorb(try await nextEvent(op)) { return skipped }
                continue
            }
            guard let chunk = try await Task.detached(operation: { try sender.nextChunk() }).value else { continue }
            try send(.fileChunk(chunk))
            sent += 1
            lastSent = chunk.last
        }
    }

    /// Where a pull landed (named as in the guest), and the links left out because they
    /// pointed outside the folder.
    public struct Pulled: Equatable, Sendable {
        public var url: URL
        public var skipped: [String]
    }

    /// Copies the guest's file or folder at `guestPath` into the existing folder `folder`.
    public func pull(_ guestPath: String, into folder: URL) async throws -> Pulled {
        let (id, op) = try begin("fileCopy")
        defer { ops[id] = nil }
        try send(.filePull(FilePull(id: id, path: guestPath)))
        let deadline = watchdog(id, op, after: transferTimeout)
        defer { deadline.cancel() }
        var receiver: FileReceiver?, destination: URL?
        do {
            while true {
                switch try await nextEvent(op) {
                case .fileResult(let r) where !r.ok:
                    throw RemoteOpsError.guest(r.error ?? "the guest couldn't read the file")
                case .fileHeader(let h) where receiver == nil:
                    let dest = try FileDestination.resolve(folder, name: h.name)
                    receiver = try FileReceiver(id: id, kind: h.kind, size: h.size, mode: h.mode, destination: dest)
                    destination = dest
                case .fileChunk(let c):
                    guard let r = receiver, let dest = destination else { throw RemoteOpsError.guest("file data before its header") }
                    let done = try await Task.detached(operation: { try r.write(c) }).value
                    _ = session.send(.fileAck(FileAck(id: id, seq: c.seq)))
                    if done { return Pulled(url: dest, skipped: r.skipped) }
                default: continue
                }
            }
        } catch {
            receiver?.abort()
            if !(error is RemoteOpsError) { _ = session.send(.remoteCancel(RemoteCancel(id: id))) }
            throw error
        }
    }

    // MARK: Plumbing

    private func begin(_ capability: String) throws -> (UInt32, Op) {
        guard let hello = session.guestHello else {
            throw RemoteOpsError.unavailable("the guest agent isn't connected (it may still be starting, or nobody is logged in)")
        }
        guard hello.capabilities.contains(capability) else {
            throw RemoteOpsError.unavailable("the guest agent is too old for this (no \"\(capability)\"); update it with `vitrinectl agent install`")
        }
        let id = nextID
        nextID &+= 1
        let op = Op()
        ops[id] = op
        return (id, op)
    }

    private func send(_ m: AgentMessage) throws {
        guard session.send(m) else { throw RemoteOpsError.disconnected }
    }

    /// Fails `op` with `.timedOut` (and tells the guest to stop) unless cancelled first.
    private func watchdog(_ id: UInt32, _ op: Op, after seconds: TimeInterval) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
            guard !Task.isCancelled, let self, self.ops[id] === op else { return }
            _ = self.session.send(.remoteCancel(RemoteCancel(id: id)))
            op.failure = .timedOut
            op.wake()
        }
    }

    private func nextEvent(_ op: Op) async throws -> AgentMessage {
        while true {
            if !op.events.isEmpty { return op.events.removeFirst() }
            if let failure = op.failure { throw failure }
            await withCheckedContinuation { op.waiter = $0 }
        }
    }

    private func deliver(_ m: AgentMessage) {
        let id: UInt32
        switch m {
        case .execResult(let r): id = r.id
        case .fileHeader(let h): id = h.id
        case .fileChunk(let c): id = c.id
        case .fileAck(let a): id = a.id
        case .fileResult(let r): id = r.id
        case .jobResult(let r): id = r.id
        default: return
        }
        guard let op = ops[id] else { return } // late answer to a finished or abandoned request
        op.events.append(m)
        op.wake()
    }
}
