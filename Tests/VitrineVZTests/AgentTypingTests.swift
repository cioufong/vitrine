import XCTest
import VitrineAgentProtocol
@testable import VitrineVZ

@MainActor
final class AgentTypingTests: XCTestCase {
    private func parts(_ text: String) throws -> (events: [KeyEvent], parts: [Range<Int>]) {
        let events = try XCTUnwrap(KeyEvent.typing(text))
        return (events, AgentTyping.parts(events))
    }

    func testCoversEveryEventOnceAndKeepsPressAndReleaseTogether() throws {
        for text in ["", "a", String(repeating: "字", count: 31), String(repeating: "字", count: 32), String(repeating: "x\n", count: 50)] {
            let (events, parts) = try parts(text)
            XCTAssertEqual(parts.flatMap(Array.init), Array(events.indices), "\(text.count) characters")
            XCTAssertTrue(parts.allSatisfy { $0.count.isMultiple(of: 2) && !$0.isEmpty })
        }
        XCTAssertEqual(try parts(String(repeating: "字", count: 100)).parts.map(\.count), [64, 64, 64, 8])
    }

    /// A family emoji is one character but seven code points, each typed on its own.
    func testEmojiOfManyCodePointsMakeShorterParts() throws {
        XCTAssertEqual(try parts(String(repeating: "👨‍👩‍👧‍👦", count: 10)).parts.map(\.count), [10, 10])
    }
}
