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
        // The new driver starts at 1024x768, and a headless run has no view to ask again. Its mode
        // list can still change after pnputil returns, so the size goes again once it has settled.
        if Self.isSuccessfulWindows3DDriverInstall(request, response) {
            resendDisplayMode(reason: "3D driver installed")
            resendDisplayModeOnceSettled(reason: "3D driver installed, again")
        }
        return Self.addingFullDiskHint(response, op: request.op, lacksFullDisk: agentLacksFullDiskAccess, name: bundle.name)
    }

    /// Once the agent connects after 3D was turned off on Windows (or `removalWithoutAgentDelay`
    /// after a start without one): removes viogpu3d so that Basic display can go off (see
    /// `Windows3DDriver.removeIfPending`). Routed like the install: the agent first, SSH when the
    /// agent can't take it (none, or one that predates `exec`). One attempt at a time; a trigger
    /// that comes meanwhile gets its turn only if that attempt fails.
    func removeWindows3DDriverIfPending() {
        guard config.windows3DDriverRemovalPending == true else { return }
        guard !removingWindows3DDriver else { windows3DDriverRemovalSkipped = true; return }
        removingWindows3DDriver = true
        windows3DDriverRemovalSkipped = false
        let bundle = bundle
        let guest = Windows3DDriver.GuestAccess.routed(bundle: bundle) { [weak self] request, _ in
            guard let self else { throw VMControl.OwnerUnreachable(message: "\(bundle.name) is no longer open") }
            return await self.handleRemote(request)
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            var failed = false
            do {
                let removed = try await Windows3DDriver.removeIfPending(self.config, exec: guest.exec,
                                                                       updateConfig: { change in _ = try self.updateConfig(change) })
                if removed {
                    self.notice("removed the 3D driver; Basic display turns off once the VM is shut down (not suspended)")
                    // The stop that would have turned it off already ran.
                    if Self.finishesWindows3DDriverRemovalNow(state: self.state) { self.finishWindows3DDriverRemovalAtStop() }
                }
            } catch {
                failed = true
                self.notice("could not remove the 3D driver yet (\(error.localizedDescription)); the VM stays on Basic display and Vitrine tries again once the running guest is reachable (through the agent, or over SSH)")
            }
            self.removingWindows3DDriver = false
            if failed, self.windows3DDriverRemovalSkipped, self.state == .running { self.removeWindows3DDriverIfPending() }
        }
    }

    /// Whether a removal that succeeded in `state` finishes at once: the VM stopped (or failed)
    /// before it ended. A VM still live, or suspended, finishes at its own stop.
    nonisolated static func finishesWindows3DDriverRemovalNow(state: RunState) -> Bool {
        state == .stopped || state == .error
    }

    /// For a guest reachable only by SSH: `removalWithoutAgentDelay` after the start, tries the
    /// removal if no agent has reached `.ready` in this run (see `triesRemovalWithoutAgent`).
    func armWindows3DDriverRemovalWithoutAgent() {
        guard config.guestOS == .windows, config.windows3DDriverRemovalPending == true else { return }
        let generation = runGeneration
        let delay = Windows3DDriver.removalWithoutAgentDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self,
                  Windows3DDriver.triesRemovalWithoutAgent(self.config, sameRun: self.runGeneration == generation,
                                                           running: self.state == .running,
                                                           agentReadyThisRun: self.agentReadyGeneration == generation) else { return }
            self.log.write("no guest agent \(Int(delay)) s after the start: trying to remove the 3D driver anyway (over SSH if the agent can't take it)")
            self.removeWindows3DDriverIfPending()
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
