import XCTest
import VitrineCore
import VitrineAgentProtocol
@testable import VitrineVZ

/// Windows 3D guests (viogpu3d) ignore SPICE monitors config: their resizes go to the Vitrine
/// agent as SetDisplayMode, when it offers "displayMode".
final class DisplayModeRoutingTests: XCTestCase {
    func testRoutesOnlyWindows3DWithTheCapability() {
        let caps = ["input", "displayMode"]
        for os in [VMConfig.GuestOS.windows, .linux, .macOS] {
            for threeD in [false, true] {
                for capabilities in [nil, ["input"], caps] as [[String]?] {
                    let routed = VirtualMachineController.routesDisplayResizeToAgent(guestOS: os, acceleration3D: threeD,
                                                                                     capabilities: capabilities)
                    XCTAssertEqual(routed, os == .windows && threeD && capabilities == caps,
                                   "\(os) 3D=\(threeD) \(String(describing: capabilities))")
                }
            }
        }
    }

    /// What goes on the wire is within what the agent accepts (1…8192 each); an out-of-range
    /// message would make the guest drop the connection, and the size is re-sent at every connect.
    func testDisplayModeRequestStaysInBounds() {
        XCTAssertEqual(VirtualMachineController.displayModeRequest(width: 1920, height: 1080),
                       DisplayModeRequest(width: 1920, height: 1080))
        XCTAssertEqual(VirtualMachineController.displayModeRequest(width: 10_000, height: 9000),
                       DisplayModeRequest(width: 8192, height: 8192))
        XCTAssertNil(VirtualMachineController.displayModeRequest(width: 0, height: 1080))
        XCTAssertNil(VirtualMachineController.displayModeRequest(width: 1920, height: -3))
    }

    /// At connect (and after the 3D driver install) the size the view last asked for, else the configured one.
    func testSizeToSendPrefersTheLastRequest() {
        let configured = VMConfig.DisplayConfig(widthPixels: 2560, heightPixels: 1600, pixelsPerInch: 220)
        let a = VirtualMachineController.displayModeSize(lastRequested: (width: 1512, height: 945), configured: configured)
        XCTAssertEqual([a.width, a.height], [1512, 945])
        let b = VirtualMachineController.displayModeSize(lastRequested: nil, configured: configured)
        XCTAssertEqual([b.width, b.height], [2560, 1600])
    }

    /// pnputil's install of viogpu3d through the agent, exit 0 or 259, drops the display to
    /// 1024x768: the owner sends the size again.
    func testRecognisesASuccessfulDriverInstall() {
        let install = VMControl.Request(op: .exec, command: Windows3DDriver.installCommand, timeout: 600)
        func response(_ code: Int?, ok: Bool = true, timedOut: Bool? = nil) -> VMControl.Response {
            var r = VMControl.Response(ok: ok)
            r.exitCode = code; r.timedOut = timedOut; r.via = "agent"
            return r
        }
        XCTAssertTrue(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(0)))
        XCTAssertTrue(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(259)))
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(3010)))
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(1)))
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(nil)))
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(0, ok: false)))
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(install, response(0, timedOut: true)))
        let other = VMControl.Request(op: .exec, command: "pnputil /enum-drivers", timeout: 600)
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(other, response(0)))
        let push = VMControl.Request(op: .pushFile, localPath: "/tmp/x", guestPath: Windows3DDriver.guestFolder)
        XCTAssertFalse(VirtualMachineController.isSuccessfulWindows3DDriverInstall(push, response(0)))
    }

    /// A few seconds after the install the size goes again, for the same session that still offers
    /// "displayMode": now if the VM runs, once it runs again if it doesn't (paused meanwhile).
    func testSettledResendNeedsTheSameSessionWithTheCapability() {
        XCTAssertEqual(VirtualMachineController.settledDisplayModeDelay, 3)
        let caps = ["input", "displayMode"]
        for sameSession in [false, true] {
            for running in [false, true] {
                for capabilities in [nil, ["input"], caps] as [[String]?] {
                    let step = VirtualMachineController.settledDisplayModeStep(sameSession: sameSession, running: running,
                                                                               capabilities: capabilities)
                    let expected: SettledResend.Step = sameSession && capabilities == caps ? (running ? .send : .wait) : .drop
                    XCTAssertEqual(step, expected,
                                   "same=\(sameSession) running=\(running) \(String(describing: capabilities))")
                }
            }
        }
    }

    /// Paused when the delay ends: nothing goes until the VM runs again, then once, a full delay later.
    @MainActor func testSettledResendWaitsForAPausedVM() async throws {
        let resend = SettledResend()
        var step = SettledResend.Step.wait, sends = 0
        let first = resend.schedule(after: 0.01, step: { step }, send: { sends += 1 })
        await first.value
        XCTAssertEqual(sends, 0)
        step = .send
        let second = try XCTUnwrap(resend.vmIsRunning())
        XCTAssertEqual(sends, 0, "the guest's clock stood still: the delay starts over")
        await second.value
        XCTAssertEqual(sends, 1)
        XCTAssertNil(resend.vmIsRunning(), "a later resume sends nothing more")
    }

    /// Sent or dropped: a later resume finds nothing to send.
    @MainActor func testSettledResendIsNotOwedOnceSentOrDropped() async {
        for step in [SettledResend.Step.send, .drop] {
            let resend = SettledResend()
            var sends = 0
            await resend.schedule(after: 0.01, step: { step }, send: { sends += 1 }).value
            XCTAssertEqual(sends, step == .send ? 1 : 0)
            XCTAssertNil(resend.vmIsRunning())
        }
    }

    /// The controller tells it when the VM runs again.
    @MainActor func testControllerRunningAgainStartsAnOwedResend() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).vitrinevm")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let bundle = VMBundle(url: url)
        try bundle.saveConfig(VMConfig(name: "t", guestOS: .windows))
        let c = try VirtualMachineController(bundle: bundle)
        c.state = .paused
        let sent = expectation(description: "sent after the resume")
        await c.settledDisplayMode.schedule(after: 0.01, step: { [weak c] in c?.state == .running ? .send : .wait },
                                            send: { sent.fulfill() }).value
        c.state = .running
        await fulfillment(of: [sent], timeout: 5)
        c.state = .stopped
    }
}
