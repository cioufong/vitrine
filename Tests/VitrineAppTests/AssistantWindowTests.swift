import AppKit
import XCTest
@testable import VitrineApp

final class AssistantWindowTests: XCTestCase {
    private let titleBar: CGFloat = 32
    private var full: CGFloat { AssistantWindow.height + titleBar }

    private func fitted(_ frame: NSRect, _ visible: NSRect) -> NSRect {
        AssistantWindow.fitted(frame, titleBar: titleBar, visible: visible)
    }

    /// 13-inch Air at "Larger Text", 1024 × 640, with the menu bar and a Dock.
    func testIsLoweredAndMovedAboveTheDock() {
        let visible = NSRect(x: 0, y: 70, width: 1024, height: 545)
        for y in [-60, 0, 30, 300] as [CGFloat] {
            let new = fitted(NSRect(x: 52, y: y, width: 920, height: full), visible)
            XCTAssertEqual(new, NSRect(x: 52, y: 70, width: 920, height: 545))
        }
    }

    func testStaysAsItIsWhereThereIsRoom() {
        let visible = NSRect(x: 0, y: 80, width: 1512, height: 870)
        let frame = NSRect(x: 296, y: 200, width: 920, height: full)
        XCTAssertEqual(fitted(frame, visible), frame)
        // Partly under the Dock: only moved.
        let low = NSRect(x: 296, y: 20, width: 920, height: full)
        XCTAssertEqual(fitted(low, visible), NSRect(x: 296, y: 80, width: 920, height: full))
        let right = NSRect(x: 1000, y: 200, width: 920, height: full)
        XCTAssertEqual(fitted(right, visible).maxX, 1512)
    }

    func testKeepsItsLeastHeightAndTheTitleBarInView() {
        let visible = NSRect(x: 0, y: 70, width: 900, height: 400)
        let new = fitted(NSRect(x: 40, y: 0, width: 920, height: full), visible)
        XCTAssertEqual(new.height, AssistantWindow.minHeight + titleBar)
        XCTAssertEqual(new.maxY, visible.maxY)
        XCTAssertEqual(new.minX, 0)
    }
}
