import AppKit
import XCTest
@testable import vitrinectl

final class ScreenTextTests: XCTestCase {
    private func piece(_ text: String, _ x: CGFloat, _ width: CGFloat, y: CGFloat = 100, space: Bool = false) -> ScreenText.Piece {
        .init(text: text, box: CGRect(x: x, y: y, width: width, height: 20), spaceBefore: space)
    }

    func testTilesCoverTheScreenOnce() {
        XCTAssertEqual(ScreenText.spans(1280, tile: 1400, overlap: 480), [.init(start: 0, length: 1280, core: 0..<1280)])
        for total in [1401, 1920, 2560, 3024, 3840, 5120] {
            let spans = ScreenText.spans(total, tile: 1400, overlap: 480)
            XCTAssertEqual(spans.first?.core.lowerBound, 0)
            XCTAssertEqual(spans.last?.core.upperBound, CGFloat(total))
            XCTAssertEqual(spans.last.map { $0.start + $0.length }, total)
            for (a, b) in zip(spans, spans.dropFirst()) {
                XCTAssertEqual(a.core.upperBound, b.core.lowerBound)
                XCTAssertGreaterThanOrEqual(a.start + 1400 - b.start, 480, "\(total)")
            }
        }
    }

    /// "alpha beta gamma" over two tiles; both see "beta", whose middle is where they meet.
    func testALineOverTwoTiles() throws {
        let left = ScreenText.Line(pieces: [piece("alpha", 0, 90), piece("beta", 100, 80, space: true), piece("gam", 190, 60, space: true)])
        let right = ScreenText.Line(pieces: [piece("eta", 120, 60), piece("beta", 101, 80, space: true), piece("gamma", 190, 90, space: true)])
        let parts = [ScreenText.clip(left, x: 0..<140, y: 0..<500), ScreenText.clip(right, x: 140..<400, y: 0..<500)].compactMap { $0 }
        let lines = ScreenText.joined(ScreenText.withoutRepeats(parts))
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(try XCTUnwrap(lines.first).text.hasPrefix("alpha beta"))
        XCTAssertTrue(try XCTUnwrap(lines.first).text.hasSuffix(" gamma"))
    }

    func testSeparateColumnsStaySeparateAndInOrder() {
        let menu = ScreenText.Line(pieces: [piece("File", 10, 40, y: 103)])
        let other = ScreenText.Line(pieces: [piece("Help", 300, 40, y: 100)])
        let below = ScreenText.Line(pieces: [piece("Open", 10, 40, y: 140)])
        let lines = ScreenText.inReadingOrder(ScreenText.joined([below, other, menu]))
        XCTAssertEqual(lines.map(\.text), ["File", "Help", "Open"])
    }

    func testFindGivesTheMiddleOfTheText() {
        let line = ScreenText.Line(pieces: [piece("Do", 0, 30), piece("you", 40, 40, space: true), piece("Sign", 100, 40, space: true),
                                            piece("In", 150, 20, space: true), piece("確", 200, 20, space: true), piece("定", 220, 20)])
        XCTAssertEqual(ScreenText.find("sign in", in: [line]), [.init(x: 135, y: 110, text: "Do you Sign In 確定")])
        XCTAssertEqual(ScreenText.find("SIGNIN", in: [line]).count, 1)
        XCTAssertEqual(ScreenText.find("確定", in: [line]).first?.x, 220)
        XCTAssertEqual(ScreenText.find("S1gn ln", in: [line]).count, 1, "characters taken for each other")
        XCTAssertEqual(ScreenText.find("Sign out", in: [line]), [])
        XCTAssertEqual(ScreenText.find(" ", in: [line]), [])
    }

    func testFormat() {
        let places = (0..<405).map { ScreenText.Place(x: 200, y: 100 + $0, text: "t\($0)") }
        let lines = ScreenText.format(places, scale: 2).split(separator: "\n")
        XCTAssertEqual(lines.first, "100,50  t0")
        XCTAssertEqual(lines.count, 401)
        XCTAssertEqual(lines.last, "… 5 more left out")
    }

    /// The whole way with macOS's recognition: small text, Chinese, and a line wider than a tile.
    func testReadsADrawnScreen() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["CI"] != nil, "loading the model takes minutes on a hosted runner")
        let width = 2560, height = 1600
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let words = (100..<250).map { "word\($0)" }
        let long = words.prefix(28).joined(separator: " ")
        func draw(_ s: String, _ x: CGFloat, _ top: CGFloat, _ size: CGFloat) {
            (s as NSString).draw(at: NSPoint(x: x, y: CGFloat(height) - top - size),
                                 withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: NSColor.black])
        }
        draw("systemctl restart network", 40, 60, 13)
        draw("設定 網路連線", 1800, 1500, 26)
        draw(long, 40, 800, 13)
        let lines = try ScreenText.read(try XCTUnwrap(context.makeImage()))
        let read = lines.filter { $0.text.hasPrefix("word") }
        XCTAssertEqual(read.count, 1, "one line, though wider than a tile")
        XCTAssertEqual(read.first?.text.flatMap(ScreenText.folded), long.flatMap(ScreenText.folded))
        XCTAssertEqual(lines.first?.text, "systemctl restart network")
        let place = try XCTUnwrap(ScreenText.find("網路連線", in: lines).first)
        XCTAssertEqual(Double(place.x), 1925, accuracy: 40)
        XCTAssertEqual(Double(place.y), 1515, accuracy: 20)
    }
}
