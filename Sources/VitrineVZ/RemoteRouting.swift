import Foundation
import VitrineCore

/// How commands and file copies reach a guest (the MCP tools exec, push_file and pull_file, and
/// the Windows 3D driver install): through the VM owner's agent session first, over SSH only when
/// nothing reached the guest (no owner, no agent, or an owner too old to know the request).
public enum RemoteRouting {
    public enum Outcome {
        /// The owner's agent answered (ok); for exec, the command's result.
        case agent(VMControl.Response)
        /// Nothing reached the guest; use SSH. The reason is kept for the error if SSH fails too.
        case ssh(String)
    }

    /// Something reached the guest and failed: reported as is, never retried over SSH.
    public struct Failure: Error, LocalizedError {
        public let message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public static func ask(_ request: VMControl.Request, timeout: TimeInterval,
                           send: (VMControl.Request, TimeInterval) throws -> VMControl.Response) throws -> Outcome {
        let response: VMControl.Response
        do { response = try send(request, timeout) } catch let e as VMControl.OwnerUnreachable {
            return .ssh(e.message)
        }
        return try outcome(of: response)
    }

    /// `ask` for a `send` that is itself asynchronous (the owner answering its own request).
    public static func ask(_ request: VMControl.Request, timeout: TimeInterval,
                           through send: (VMControl.Request, TimeInterval) async throws -> VMControl.Response) async throws -> Outcome {
        let response: VMControl.Response
        do { response = try await send(request, timeout) } catch let e as VMControl.OwnerUnreachable {
            return .ssh(e.message)
        }
        return try outcome(of: response)
    }

    public static func ask(_ request: VMControl.Request, in bundle: VMBundle, timeout: TimeInterval) throws -> Outcome {
        try ask(request, timeout: timeout) { r, t in try VMControl.send(r, to: bundle, timeout: t) }
    }

    private static func outcome(of response: VMControl.Response) throws -> Outcome {
        if response.ok { return .agent(response) }
        let message = response.error ?? "the guest agent failed"
        // `via` is set once the owner handed the request to the agent. Without it the agent was
        // unavailable, or the owner predates these operations and couldn't decode the request.
        if response.via == nil { return .ssh(message) }
        throw Failure(message: message)
    }

    public static func bothFailed(agent: String, ssh: Error) -> Error {
        // The command ran over SSH and exited non-zero (or a copy failed there): that is SSH's answer.
        if case AgentInstaller.SSHError.commandFailed(let m) = ssh { return Failure(message: "via SSH · \(m)") }
        return Failure(message: "The guest agent couldn't be used (\(agent)), and SSH failed too: \(ssh.localizedDescription)")
    }
}
