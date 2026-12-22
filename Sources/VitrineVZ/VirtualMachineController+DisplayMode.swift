import Foundation
import VitrineCore
import VitrineAgentProtocol
import VitrineAgentHost
import VitrineQEMU

/// Window-follow resizing of a Windows 3D guest. Its display driver (viogpu3d) ignores SPICE
/// monitors config, which only spice-vdagent applies and Windows doesn't run, so each size the
/// view asks the SPICE client for is passed on to the Vitrine agent as SetDisplayMode, when the
/// agent offers "displayMode" (older agents drop the connection on an unknown message type).
///
/// The hook lives on the run's `SPICEClient`: `QEMUMachine` makes it once, before `start` returns
/// (so before the agent connector runs), and it relinks inside the same object.
extension VirtualMachineController {
    nonisolated static let displayModeCapability = "displayMode"

    /// Whether this run's display resizes go to the agent: a Windows guest with 3D on (the display
    /// is SPICE) whose agent offers "displayMode".
    nonisolated static func routesDisplayResizeToAgent(guestOS: VMConfig.GuestOS, acceleration3D: Bool,
                                                       capabilities: [String]?) -> Bool {
        guestOS == .windows && acceleration3D && capabilities?.contains(displayModeCapability) == true
    }

    /// The message for a requested size, each edge clamped to what the agent accepts; nil when the
    /// size is no size (the agent would refuse it and drop the connection).
    nonisolated static func displayModeRequest(width: Int, height: Int) -> DisplayModeRequest? {
        guard width > 0, height > 0 else { return nil }
        let limit = AgentProtocol.maxSurfaceDimension
        return DisplayModeRequest(width: UInt32(min(width, limit)), height: UInt32(min(height, limit)))
    }

    /// The size to send when nothing new was asked: what the view asked for last, else the configured size.
    nonisolated static func displayModeSize(lastRequested: (width: Int, height: Int)?,
                                            configured: VMConfig.DisplayConfig) -> (width: Int, height: Int) {
        lastRequested ?? (configured.widthPixels, configured.heightPixels)
    }

    /// An `exec` of viogpu3d's install that pnputil finished with 0 or 259: the display has dropped to
    /// 1024x768 (or may have), and nothing else asks for the window's size again.
    nonisolated static func isSuccessfulWindows3DDriverInstall(_ request: VMControl.Request,
                                                               _ response: VMControl.Response) -> Bool {
        guard request.op == .exec, request.command == Windows3DDriver.installCommand,
              response.ok, response.timedOut != true, let code = response.exitCode else { return false }
        return code == 0 || code == 259
    }

    /// How long after a 3D driver install the size goes a second time: the display has settled on
    /// the new driver's mode list by then (the first send can meet a list that isn't final yet).
    nonisolated static let settledDisplayModeDelay: TimeInterval = 3

    /// What the delayed send does: it needs the same agent session, still offering "displayMode".
    /// With the VM not running (paused, a suspend that may yet fail) it waits until it runs again.
    /// A send the guest already has costs nothing (the agent skips it).
    nonisolated static func settledDisplayModeStep(sameSession: Bool, running: Bool,
                                                   capabilities: [String]?) -> SettledResend.Step {
        guard sameSession, capabilities?.contains(displayModeCapability) == true else { return .drop }
        return running ? .send : .wait
    }

    /// This run's SPICE client, when its resizes go to the connected agent.
    var agentRoutedDisplay: SPICEClient? {
        guard let qemu, let spice = qemu.display as? SPICEClient,
              Self.routesDisplayResizeToAgent(guestOS: qemu.config.guestOS,
                                              acceleration3D: qemu.config.display.acceleration3D,
                                              capabilities: agent?.guestHello?.capabilities) else { return nil }
        return spice
    }

    /// At `.ready`: routes the display's resize requests to `session`, then sends the size the view
    /// last asked for (or the configured one), which went nowhere before.
    func routeDisplayResizes(to session: AgentSession) {
        guard agent === session, let spice = agentRoutedDisplay else { return }
        spice.onDesktopSizeRequest = { [weak self, weak session] width, height in
            // FIFO onto the main queue, where the session lives: the agent keeps the newest request.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let session, self.agent === session else { return }
                    self.sendDisplayMode(width: width, height: height, to: session)
                }
            }
        }
        resendDisplayMode(reason: "agent connected")
    }

    /// At `.closed`: requests stay with the SPICE client (monitors config) until an agent is back.
    func stopRoutingDisplayResizes() {
        (qemu?.display as? SPICEClient)?.onDesktopSizeRequest = nil
    }

    /// Sends the last requested (or configured) size through the agent, if this run routes resizes there.
    func resendDisplayMode(reason: String) {
        guard let spice = agentRoutedDisplay, let session = agent else { return }
        let size = Self.displayModeSize(lastRequested: spice.lastRequestedSize, configured: config.display)
        log.write("display: asking Windows for \(size.width)x\(size.height) (\(reason))")
        sendDisplayMode(width: size.width, height: size.height, to: session)
    }

    /// `resendDisplayMode` once more after `delay`, as `settledDisplayModeStep` says then.
    func resendDisplayModeOnceSettled(reason: String, after delay: TimeInterval = settledDisplayModeDelay) {
        guard let session = agent else { return }
        settledDisplayMode.schedule(after: delay, step: { [weak self, weak session] in
            guard let self, let session else { return .drop }
            return Self.settledDisplayModeStep(sameSession: self.agent === session, running: self.state == .running,
                                               capabilities: session.guestHello?.capabilities)
        }, send: { [weak self] in self?.resendDisplayMode(reason: reason) })
    }

    private func sendDisplayMode(width: Int, height: Int, to session: AgentSession) {
        guard let request = Self.displayModeRequest(width: width, height: height) else { return }
        session.send(.setDisplayMode(request))
    }
}
