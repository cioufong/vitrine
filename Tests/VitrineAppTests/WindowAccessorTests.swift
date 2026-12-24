import AppKit
import SwiftUI
import XCTest
@testable import VitrineApp

@MainActor
final class WindowAccessorTests: XCTestCase {
    private func waitForMainQueue() {
        let done = expectation(description: "main queue")
        DispatchQueue.main.async { DispatchQueue.main.async { done.fulfill() } }
        wait(for: [done], timeout: 5)
    }

    /// SwiftUI may make the view long before it is in a window.
    func testReportsAWindowThatComesLateAndOnlyOnce() {
        var reported: [NSWindow] = []
        let host = NSHostingView(rootView: Color.clear.background(WindowAccessor { reported.append($0) }))
        host.frame = NSRect(x: 0, y: 0, width: 100, height: 100)
        host.layoutSubtreeIfNeeded()
        waitForMainQueue()
        XCTAssertEqual(reported.count, 0)

        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        waitForMainQueue()
        XCTAssertEqual(reported.count, 1)
        XCTAssertTrue(reported.first === window)

        window.contentView = nil
        window.contentView = host
        waitForMainQueue()
        XCTAssertEqual(reported.count, 1)
    }
}
