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

    /// What Vision would give for a tile: the words in it, those at its edge cut, as it places words and not characters.
    /// Nothing for the look at the whole screen, which would hide what is lost between the tiles.
    private func seen(_ screen: [(text: String, x: CGFloat, y: CGFloat)], advance: CGFloat, in rect: CGRect) -> [ScreenText.Line] {
        rect.minX < 0 ? [] : screen.compactMap { line in
            // Half a line at the edge of the tile is read as something else.
            let top = max(line.y, rect.minY), bottom = min(line.y + 20, rect.maxY)
            if bottom - top > 5, bottom - top < 20, line.x < rect.maxX, line.x + CGFloat(line.text.count) * advance > rect.minX {
                return .init(pieces: [.init(text: "ovamnla", box: CGRect(x: max(line.x, rect.minX) + 30, y: top, width: 300, height: bottom - top))])
            }
            guard bottom - top == 20 else { return nil }
            var pieces: [ScreenText.Piece] = [], word = "", start: CGFloat = 0, x = line.x
            func end() {
                if !word.isEmpty { pieces.append(piece(word, start, x - start, y: line.y, space: !pieces.isEmpty)) }
                word = ""
            }
            for character in line.text {
                if character == " " || x < rect.minX || x + advance > rect.maxX { end() } else {
                    if word.isEmpty { start = x }
                    word.append(character)
                }
                x += advance
            }
            end()
            return pieces.isEmpty ? nil : .init(pieces: pieces)
        }
    }

    func testEveryLineComesOutOnceAndWhole() {
        let path = "/usr/local/share/applications/org.example.VeryLongName.WithMore.And.More.desktop"
        let hash = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        for (width, height, advance) in [(1280, 800, 8.0), (1920, 1200, 8), (2560, 1600, 8), (3024, 1964, 15.6), (3840, 2160, 15.6), (5120, 2880, 16)] {
            let columns = Int(Double(width - 80) / advance)
            var screen: [(text: String, x: CGFloat, y: CGFloat)] = []
            for (i, y) in stride(from: 10, to: height - 30, by: 31).enumerated() {
                let words = (0..<60).map { "w\(i)x\($0 * 7919 % 997)" }
                // Long words at every place of the line, and one longer than a tile.
                let filler = words.joined(separator: " ").prefix(i * 3).trimmingCharacters(in: .whitespaces)
                let texts = ["\(filler) \(path) end", "\(filler) sha256: \(hash) ok", String(repeating: hash, count: 5), words.joined(separator: " ")]
                screen.append((texts[i % 4].prefix(columns).trimmingCharacters(in: .whitespaces), 40, CGFloat(y)))
            }
            let lines = ScreenText.read(width: width, height: height) { seen(screen, advance: advance, in: $0) }
            XCTAssertEqual(lines.count, screen.count, "\(width)×\(height)")
            for (line, drawn) in zip(lines, screen) where line.text != drawn.text { XCTFail("\(width)×\(height): \(line.text) for \(drawn.text)") }
        }
    }

    func testAWordThatOneTileTakesTogetherWithTheNext() {
        // "open" is in the part of the first tile, and the second reads "open/usr/…" as one word.
        let first = ScreenText.Tile(rect: CGRect(x: 0, y: 0, width: 1400, height: 800), x: 0..<1000, y: 0..<800,
                                    screen: CGSize(width: 2000, height: 800),
                                    lines: [.init(pieces: [piece("open", 900, 80), piece("/usr/local/sha", 1000, 395, space: true)])])
        let second = ScreenText.Tile(rect: CGRect(x: 600, y: 0, width: 1400, height: 800), x: 1000..<2000, y: 0..<800,
                                     screen: CGSize(width: 2000, height: 800),
                                     lines: [.init(pieces: [piece("open/usr/local/share/fonts", 900, 700), piece("now", 1620, 60, space: true)])])
        XCTAssertEqual(ScreenText.joined(ScreenText.chosen([first, second])).map(\.text), ["open/usr/local/share/fonts now"])
    }

    func testATileThatMissesALineLosesOnlyWhatNoOtherSaw() {
        let words = (100..<130).map(String.init)
        let screen = [(text: words.joined(separator: " "), x: CGFloat(40), y: CGFloat(100))] // 40 to 2430
        let lines = ScreenText.read(width: 2560, height: 800) { rect in rect.minX > 0 ? [] : seen(screen, advance: 20, in: rect) }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.text.hasPrefix(words.prefix(12).joined(separator: " ")) ?? false, "up to the end of the tile")
    }

    func testTheWholeScreenFillsOnlyWhatTheTilesMissed() {
        func line(_ y: CGFloat, _ text: String) -> ScreenText.Line { .init(pieces: [piece(text, 100, 200, y: y)]) }
        for width in [1280, 2560] {
            let lines = ScreenText.read(width: width, height: 800) { rect in
                rect.minX < 0 ? [line(50, "misread"), line(300, "missed")] : rect.minX == 0 ? [line(50, "right")] : []
            }
            XCTAssertEqual(lines.map(\.text), ["right", "missed"])
        }
    }

    /// On a large screen the look at the whole gives misplaced nonsense for small text.
    func testTheWholeScreenChangesNothingThatTheTilesRead() {
        let screen = (0..<40).map { i in
            (text: (0..<40).map { "w\(i)x\($0 * 7919 % 997)" }.joined(separator: " "), x: CGFloat(40), y: CGFloat(20 + i * 24))
        }
        let lines = ScreenText.read(width: 3840, height: 1000) { rect in
            guard rect.minX < 0 else { return seen(screen, advance: 8, in: rect) }
            return stride(from: CGFloat(10), to: 960, by: 48).map { y in
                .init(pieces: (0..<4).map { .init(text: "zoraevedu", box: CGRect(x: 20 + CGFloat($0) * 520, y: y, width: 500, height: 40), spaceBefore: true) })
            }
        }
        XCTAssertEqual(lines.map(\.text), screen.map(\.text))
    }

    func testTheWholeScreenReplacesAWordOfWhichThereIsOnlyAPart() {
        let screen = [(text: "see " + String(repeating: "abcdefghij", count: 4) + " end", x: CGFloat(640), y: CGFloat(100))] // the word: 680 to 1080
        let lines = ScreenText.read(width: 2320, height: 800) { rect in
            rect.minX > 0 ? [] : rect.minX == 0 ? seen(screen, advance: 10, in: rect)
                : [.init(pieces: [piece("see", 640, 30), piece(String(repeating: "abcdefghij", count: 4), 680, 400, space: true), piece("end", 1090, 30, space: true)])]
        }
        XCTAssertEqual(lines.map(\.text), screen.map(\.text))
    }

    func testTwoRowsReadAsOneLineAreLeftOut() {
        func line(_ text: String, _ x: CGFloat, _ y: CGFloat, _ height: CGFloat) -> ScreenText.Line {
            .init(pieces: [.init(text: text, box: CGRect(x: x, y: y, width: 300, height: height))])
        }
        let rows = [line("first", 0, 100, 14), line("second", 0, 119, 14)]
        XCTAssertEqual(ScreenText.overTwoRows([line("fseicrosntd", 10, 96, 42)] + rows), [0])
        XCTAssertEqual(ScreenText.overTwoRows(rows + [line("Large", 400, 96, 42)]), [], "a heading beside small lines")
        XCTAssertEqual(ScreenText.overTwoRows([line("Large", 50, 96, 42), rows[0]]), [], "only one row")
        XCTAssertEqual(ScreenText.overTwoRows([line("45%all hosts", -100, 96, 42)] + rows), [], "a large number with a caption")
        XCTAssertEqual(ScreenText.overTwoRows([]), [])
    }

    func testStitchingAWordReadDifferentlyAtTheCuts() {
        // 10 pixels a character; 20 are in both, of which each tile misreads the one at its edge.
        let start = piece("0123456789abcdefghijklmnopqrsX", 0, 300), end = piece("Ybcdefghijklmnopqrstuvwxyz", 100, 260)
        XCTAssertEqual(ScreenText.stitched(start, end), "0123456789abcdefghijklmnopqrstuvwxyz")
        XCTAssertEqual(ScreenText.stitched(piece("==========", 0, 100), piece("==========", 60, 100)), "================")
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
        XCTAssertEqual(ScreenText.find("gn", in: [line]).first?.x, 130, "the middle of the text, not of its word")
        XCTAssertEqual(ScreenText.find("S1gn ln", in: [line]).count, 1, "characters taken for each other")
        XCTAssertEqual(ScreenText.find("Sign out", in: [line]), [])
        XCTAssertEqual(ScreenText.find(" ", in: [line]), [])
    }

    func testFormat() {
        let places = (0..<405).map { ScreenText.Place(x: 200, y: 100 + $0, text: "t\($0)") }
        let lines = ScreenText.format(places, scale: 2).split(separator: "\n")
        XCTAssertEqual(lines.first, "100,50  t0")
        XCTAssertEqual(lines.count, 401)
        XCTAssertEqual(lines.last, "… 5 more left out; look for one with find")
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
        let path = "/usr/local/share/applications/org.example.VeryLongName.WithMore.And.More.desktop"
        draw("open " + path + " now", 900, 1000, 26)
        let lines = try ScreenText.read(try XCTUnwrap(context.makeImage()))
        let read = lines.filter { $0.text.hasPrefix("word") }
        XCTAssertEqual(read.count, 1, "one line, though wider than a tile")
        XCTAssertEqual(read.first?.text.flatMap(ScreenText.folded), long.flatMap(ScreenText.folded))
        XCTAssertEqual(ScreenText.find("open " + path + " now", in: lines).count, 1, "\(lines.map(\.text))")
        XCTAssertEqual(lines.first?.text, "systemctl restart network")
        let place = try XCTUnwrap(ScreenText.find("網路連線", in: lines).first)
        XCTAssertEqual(Double(place.x), 1925, accuracy: 40)
        XCTAssertEqual(Double(place.y), 1515, accuracy: 20)
    }
}
