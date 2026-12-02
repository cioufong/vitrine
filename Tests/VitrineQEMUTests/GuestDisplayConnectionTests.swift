import XCTest
import IOSurface
import QuartzCore
import VitrineAgentProtocol
@testable import VitrineQEMU

/// A stub connection: the view must work with anything that conforms to GuestDisplayConnection.
private final class StubDisplay: GuestDisplayConnection, @unchecked Sendable {
    var surface: IOSurface?
    var isFlipped = false
    var currentSurface: IOSurface? { surface }
    var width: Int { surface?.width ?? 0 }
    var height: Int { surface?.height ?? 0 }
    var flipped: Bool { isFlipped }
    var supportsResize: Bool { false }
    var onFrame: ((Rect) -> Void)?
    var onResize: ((Int, Int) -> Void)?
    var onSessionError: ((Error) -> Void)?
    func requestDesktopSize(width: Int, height: Int) {}
    func pointer(x: Int, y: Int, buttons: UInt8) {}
    func key(macKeyCode: UInt16, down: Bool, keysym: UInt32) {}
    func writePNG(to url: URL) throws -> (Int, Int) { (width, height) }
    func close() {}
}

@MainActor
final class GuestDisplayConnectionTests: XCTestCase {
    private func surface2x2() -> IOSurface {
        IOSurface(properties: [
            .width: 2, .height: 2, .bytesPerElement: 4, .pixelFormat: UInt32(0x42475241),
        ])!
    }

    private func imageLayer(of view: NSView) -> CALayer? { view.layer?.sublayers?.first }

    func testViewDrawsFromAnyConnection() {
        let stub = StubDisplay()
        stub.surface = surface2x2()
        let view = QEMUDisplayView(display: stub)
        let layer = imageLayer(of: view)
        XCTAssertNotNil(layer)
        XCTAssertTrue(layer?.contents as AnyObject? === stub.surface)
        XCTAssertTrue(CATransform3DIsIdentity(layer!.transform))

        stub.isFlipped = true
        stub.onFrame?(Rect(x: 0, y: 0, width: 2, height: 2))
        XCTAssertFalse(CATransform3DIsIdentity(layer!.transform))
        XCTAssertEqual(layer!.transform.m22, -1)

        stub.isFlipped = false
        stub.onResize?(2, 2)
        XCTAssertTrue(CATransform3DIsIdentity(layer!.transform))
    }

    func testViewToleratesNilSurface() {
        let stub = StubDisplay()
        let view = QEMUDisplayView(display: stub)
        stub.onFrame?(Rect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertNil(imageLayer(of: view)?.contents)
        let first = surface2x2()
        stub.surface = first
        stub.onFrame?(Rect(x: 0, y: 0, width: 2, height: 2))
        XCTAssertTrue(imageLayer(of: view)?.contents as AnyObject? === first)
        stub.surface = nil
        stub.onFrame?(Rect(x: 0, y: 0, width: 2, height: 2)) // stale: keeps the previous contents, no crash
        XCTAssertTrue(imageLayer(of: view)?.contents as AnyObject? === first)
    }

    func testFlippedViewLaysOutImageLayerToBounds() {
        let stub = StubDisplay()
        stub.surface = surface2x2()
        stub.isFlipped = true
        let view = QEMUDisplayView(display: stub)
        view.autoResize = false
        view.frame = NSRect(x: 0, y: 0, width: 200, height: 100)
        view.layout()
        let layer = imageLayer(of: view)!
        XCTAssertEqual(layer.frame, view.bounds)
        XCTAssertEqual(layer.transform.m22, -1)
    }

    func testConformances() {
        let _: any GuestDisplayConnection.Type = RFBClient.self
        let _: any GuestDisplayConnection.Type = SPICEClient.self
    }
}
