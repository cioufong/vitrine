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
        return await AgentRemoteControl.handle(request, ops: remoteOps)
    }
}
