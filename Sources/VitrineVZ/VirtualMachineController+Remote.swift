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
