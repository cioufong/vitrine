import Foundation
import VitrineCore
import VitrineAgentHost

extension VirtualMachineController {
    /// Control socket `exec`, `pushFile`, `pullFile`: through the guest agent, or `agentUnavailable`
    /// so the client can use SSH instead.
    func handleRemote(_ request: VMControl.Request) async -> VMControl.Response {
        guard state == .running else {
            return VMControl.Response(ok: false, error: "\(bundle.name) isn't running", agentUnavailable: true)
        }
        let response = await AgentRemoteControl.handle(request, ops: remoteOps)
        return Self.addingFullDiskHint(response, op: request.op, lacksFullDisk: agentLacksFullDiskAccess, name: bundle.name)
    }

    /// Once the agent connects after 3D was turned off on Windows: removes viogpu3d so that the next
    /// start can leave Basic display (see `Windows3DDriver.removeIfPending`).
    func removeWindows3DDriverIfPending() {
        guard config.windows3DDriverRemovalPending == true, let ops = remoteOps else { return }
        guard !removingWindows3DDriver else { return }
        removingWindows3DDriver = true
        Task { @MainActor [weak self] in
            defer { self?.removingWindows3DDriver = false }
            guard let self else { return }
            do {
                let removed = try await Windows3DDriver.removeIfPending(self.config, exec: { command, timeout in
                    let r = try await ops.exec(command, timeout: timeout)
                    if r.timedOut { throw VitrineError.backend("removing the 3D driver didn't finish in time") }
                    if r.exitCode == nil, let error = r.error { throw RemoteOpsError.guest(error) }
                    return .init(exitCode: r.exitCode,
                                 output: String(decoding: r.stdout, as: UTF8.self) + String(decoding: r.stderr, as: UTF8.self))
                }, updateConfig: { change in _ = try self.updateConfig(change) })
                if removed { self.notice("removed the 3D driver; Basic display turns off once the VM is shut down (not suspended)") }
            } catch {
                self.notice("could not remove the 3D driver yet (\(error.localizedDescription)); the VM stays on Basic display and it is tried again when the agent next connects")
            }
        }
    }

    /// Logs `line` and passes it to `onNotice` (vitrinectl run prints it).
    private func notice(_ line: String) {
        log.write(line)
        onNotice?(line)
    }

    nonisolated static func fullDiskHint(name: String) -> String {
        "Vitrine Agent doesn't have Full Disk Access in this macOS guest, so protected folders (Desktop, Documents, "
            + "Downloads, external volumes) may wait for a prompt in the guest. Ask the person at the guest to allow it: "
            + "vitrinectl agent permissions \(name) (or Allow Vitrine Agent Control… in Vitrine's VM menu)."
    }

    /// Adds the Full Disk Access hint to results that may have run into a privacy prompt: an exec
    /// that timed out, or a copy the agent failed.
    nonisolated static func addingFullDiskHint(_ response: VMControl.Response, op: VMControl.Request.Op, lacksFullDisk: Bool,
                                               name: String) -> VMControl.Response {
        guard lacksFullDisk, response.via == "agent" else { return response }
        let stalled = response.timedOut == true || (!response.ok && (op == .pushFile || op == .pullFile))
        guard stalled else { return response }
        var r = response
        r.hint = fullDiskHint(name: name)
        return r
    }
}
