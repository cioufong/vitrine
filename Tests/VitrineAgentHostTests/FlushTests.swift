import XCTest
@testable import VitrineAgentProtocol
@testable import VitrineAgentHost

/// `flush` is what makes typed text finish before the next key: it must return only after the
/// guest handled everything sent before it, and never hang when the guest goes away.
@MainActor
final class FlushTests: XCTestCase {
    /// A guest that handles messages one by one, taking `delay` for each key like the Linux agent.
    private func session(delay: TimeInterval, handled: Handled, closeOnPing: Bool = false, ignorePings: Bool = false) async throws -> AgentSession {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let guest = AgentChannel(fileDescriptor: fds[1])
        guest.start(callbackQueue: DispatchQueue(label: "test.flush.guest"), onMessage: { message in
            switch message {
            case .hello: guest.send(.hello(Hello(role: "guest", os: "test", agentVersion: "t", capabilities: ["input"])))
            case .key:
                Thread.sleep(forTimeInterval: delay)
                handled.add()
            case .ping(let n):
                if closeOnPing { guest.close() } else if !ignorePings { guest.send(.pong(n)) }
            default: break
            }
        }, onClose: { _ in })
        // No keepalive ping comes within the test: only `flush` sends any.
        let session = AgentSession(channel: AgentChannel(fileDescriptor: fds[0]), pongTimeout: 100,
                                   frameQueue: DispatchQueue(label: "test.flush.frames"),
                                   maxPendingFrameBytes: 1 << 20, maxPendingFrameCount: 16, pingInterval: 60)
        session.start()
        let deadline = Date().addingTimeInterval(3)
        while !session.isReady, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(session.isReady)
        return session
    }

    final class Handled: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.lock(); n += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    func testReturnsAfterTheGuestHandledWhatWasSentBefore() async throws {
        let handled = Handled()
        let session = try await session(delay: 0.01, handled: handled)
        defer { session.close() }
        for _ in 0..<20 { session.send(.key(KeyEvent(keyCode: KeyEvent.textOnly, down: true, modifiers: 0, text: "字"))) }
        let done = await session.flush(until: Date().addingTimeInterval(20))
        XCTAssertTrue(done)
        XCTAssertEqual(handled.count, 20)
    }

    func testReturnsFalseWhenTheGuestGoesAway() async throws {
        let session = try await session(delay: 0, handled: Handled(), closeOnPing: true)
        let done = await session.flush(until: Date().addingTimeInterval(20))
        XCTAssertFalse(done)
        let after = await session.flush(until: Date().addingTimeInterval(20))
        XCTAssertFalse(after)
    }

    /// A restarted agent never saw the ping, but keeps the session open.
    func testReturnsFalseAtTheDeadline() async throws {
        let session = try await session(delay: 0, handled: Handled(), ignorePings: true)
        defer { session.close() }
        let start = Date()
        let done = await session.flush(until: start.addingTimeInterval(0.3))
        XCTAssertFalse(done)
        XCTAssertTrue(session.isReady)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}
