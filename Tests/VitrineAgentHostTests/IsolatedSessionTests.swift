import XCTest
@testable import VitrineAgentProtocol
@testable import VitrineAgentHost

/// Whatever an isolated guest's agent sends, or a part of Vitrine asks of it, nothing is shared.
final class IsolatedSessionTests: XCTestCase {
    private func exchange(isolated: Bool) throws -> (toGuest: [MessageType], clipboards: Int, icons: Int) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let guest = AgentChannel(fileDescriptor: fds[1])
        let session = AgentSession(channel: AgentChannel(fileDescriptor: fds[0]))
        session.isolated = isolated
        var got: [MessageType] = [], clipboards = 0, icons = 0
        let ready = expectation(description: "handshake"), sent = expectation(description: "to the guest"), received = expectation(description: "from the guest")
        guest.start(callbackQueue: .main, onMessage: { message in
            switch message {
            case .hello: guest.send(.hello(Hello(role: "guest", os: "test", agentVersion: "t", capabilities: ["coherence"])))
            case .ping(let n): guest.send(.pong(n))
            case .remoteCancel: sent.fulfill() // after everything else
            default: got.append(message.type)
            }
        }, onClose: { _ in })
        session.onStateChange = { if case .ready = $0 { ready.fulfill() } }
        session.onClipboard = { _ in clipboards += 1 }
        session.onAppIcon = { _ in icons += 1 }
        session.onLog = { if $0.contains("last") { received.fulfill() } }
        session.start()
        wait(for: [ready], timeout: 3)
        session.send(.fileDrop(FileDrop(files: ["a"])))
        session.send(.launchApp(LaunchApp(id: "a")))
        session.send(.appCatalogRequest(AppCatalogRequest(iconSize: 128)))
        session.send(.bluetoothStart)
        session.send(.cameraStart(CameraStart(width: 640, height: 480, fps: 30)))
        session.setCoherence(true, maxFPS: 30)
        session.send(.remoteCancel(RemoteCancel(id: 1)))
        guest.send(.clipboard(ClipboardContent(items: [.init(type: "public.utf8-plain-text", data: Data("x".utf8))])))
        guest.send(.appIcon(AppIcon(key: "a", png: Data())))
        guest.send(.log("last"))
        wait(for: [sent, received], timeout: 3)
        session.close()
        guest.close()
        return (got, clipboards, icons)
    }

    func testNothingPassesEitherWay() throws {
        let isolated = try exchange(isolated: true)
        XCTAssertEqual(isolated.toGuest, [])
        XCTAssertEqual(isolated.clipboards, 0)
        XCTAssertEqual(isolated.icons, 0)
        // The same without isolation, or the test would prove nothing.
        let open = try exchange(isolated: false)
        XCTAssertEqual(open.toGuest, [.fileDrop, .launchApp, .appCatalogRequest, .bluetoothStart, .cameraStart, .setCoherence])
        XCTAssertEqual(open.clipboards, 1)
        XCTAssertEqual(open.icons, 1)
    }
}
