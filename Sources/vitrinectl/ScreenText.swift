import CoreGraphics
import CoreText
import Foundation
import ImageIO
import VitrineCore
import Vision

/// The text on a guest's screen, recognized on this Mac, as `vitrinectl read-screen` and the MCP tool `read_screen`.
enum ScreenText {
    /// What Vision places separately: a word, or one character of Chinese or Japanese.
    struct Piece: Equatable {
        var text: String
        /// In pixels of the image, origin top left.
        var box: CGRect
        var spaceBefore = false
        /// Put together from two tiles, but its start is still missing.
        var startCut = false
    }

    struct Line: Equatable {
        var pieces: [Piece]
        /// Vision saw more of the line on that side, which belongs to the next tile.
        var cutLeft = false, cutRight = false

        var box: CGRect { pieces.dropFirst().reduce(pieces.first?.box ?? .zero) { $0.union($1.box) } }
        var text: String { pieces.enumerated().map { ($0.offset > 0 && $0.element.spaceBefore ? " " : "") + $0.element.text }.joined() }
    }

    /// A text and the point to click for it.
    struct Place: Equatable { var x: Int, y: Int, text: String }

    // MARK: Tiles

    /// Vision shrinks large images before it reads them, and small text is lost. It gets parts of this size instead.
    static let tile = CGSize(width: 1000, height: 600)
    /// Neighbors share this much. A word up to this width is whole in one of them; a longer one is put together (`stitched`).
    static let overlap = CGSize(width: 400, height: 120)

    struct Span: Equatable {
        var start: Int, length: Int
        /// The part whose text is taken from this tile: up to the middle of what it shares with its neighbors.
        var core: Range<CGFloat>
    }

    static func spans(_ total: Int, tile: Int, overlap: Int) -> [Span] {
        guard total > tile else { return [Span(start: 0, length: total, core: 0..<CGFloat(total))] }
        let count = Int((Double(total - overlap) / Double(tile - overlap)).rounded(.up))
        let starts = (0..<count).map { $0 * (total - tile) / (count - 1) }
        var spans: [Span] = []
        for (i, start) in starts.enumerated() {
            let from = i == 0 ? 0 : CGFloat(start + starts[i - 1] + tile) / 2
            let to = i == count - 1 ? CGFloat(total) : CGFloat(starts[i + 1] + start + tile) / 2
            spans.append(Span(start: start, length: tile, core: from..<to))
        }
        return spans
    }

    // MARK: Recognition

    static func read(_ png: URL) throws -> (lines: [Line], width: Int) {
        guard let source = CGImageSourceCreateWithURL(png as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw VitrineError.io("unreadable screenshot") }
        return (try read(image), image.width)
    }

    static func read(_ image: CGImage) throws -> [Line] {
        try read(width: image.width, height: image.height) { rect in
            guard let part = rect.minX < 0 ? framed(image, in: rect) : image.cropping(to: rect) else {
                throw VitrineError.io("unreadable screenshot")
            }
            return try recognize(part, at: rect)
        }
    }

    /// The screen with a gray frame around it.
    private static func framed(_ image: CGImage, in rect: CGRect) -> CGImage? {
        guard let context = CGContext(data: nil, width: Int(rect.width), height: Int(rect.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(origin: .zero, size: rect.size))
        context.draw(image, in: CGRect(x: -rect.minX, y: -rect.minY, width: CGFloat(image.width), height: CGFloat(image.height)))
        return context.makeImage()
    }

    /// `lines` gives what is recognized in one tile, in pixels of the whole screen.
    static func read(width: Int, height: Int, lines: (CGRect) throws -> [Line]) rethrows -> [Line] {
        var tiles: [Tile] = []
        for row in spans(height, tile: Int(tile.height), overlap: Int(overlap.height)) {
            var before: Tile?
            for column in spans(width, tile: Int(tile.width), overlap: Int(overlap.width)) {
                let rect = CGRect(x: column.start, y: row.start, width: column.length, height: row.length)
                var next = Tile(rect: rect, x: column.core, y: row.core, screen: CGSize(width: width, height: height),
                                lines: try lines(rect))
                if var left = before {
                    stitch(&left, &next)
                    tiles.append(left)
                }
                before = next
            }
            if let before { tiles.append(before) }
        }
        // Vision sometimes finds nothing in an image, or misses a line, that it reads when it is cut differently. So it
        // gets the whole screen too, with a frame that makes this another image also where there is one tile.
        let screen = CGRect(x: 0, y: 0, width: width, height: height), all = screen.insetBy(dx: -64, dy: -64)
        tiles.append(Tile(rect: all, x: 0..<CGFloat(width), y: 0..<CGFloat(height), screen: screen.size, lines: try lines(all), onlyFills: true))
        return inReadingOrder(joined(chosen(tiles)))
    }

    /// Loads macOS's model, which takes a minute or two the first time a new build uses it.
    static func prepare() {
        guard let context = CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 60))
        context.textPosition = CGPoint(x: 20, y: 20)
        let font = CTFontCreateWithName("Helvetica" as CFString, 26, nil)
        CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Vitrine", attributes: [.init(kCTFontAttributeName as String): font])), context)
        if let image = context.makeImage() { _ = try? recognize(image, at: CGRect(x: 0, y: 0, width: 200, height: 60)) }
    }

    private static func recognize(_ image: CGImage, at rect: CGRect) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Better than naming languages, for English too. Correction would change commands, paths and names.
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        do {
            // Seen once, while the model was first loaded: CRImageReaderError. The next run was fine, so try again.
            do { try VNImageRequestHandler(cgImage: image).perform([request]) }
            catch { try VNImageRequestHandler(cgImage: image).perform([request]) }
        } catch {
            throw VitrineError.backend("macOS couldn't read the text of the screen: \(error.localizedDescription)")
        }
        return (request.results ?? []).compactMap { found in
            guard let best = found.topCandidates(1).first else { return nil }
            func place(_ r: CGRect) -> CGRect { // Vision: 0...1, origin bottom left
                CGRect(x: rect.minX + r.minX * rect.width, y: rect.minY + (1 - r.maxY) * rect.height,
                       width: r.width * rect.width, height: r.height * rect.height)
            }
            var pieces: [Piece] = []
            var space = false
            for i in best.string.indices {
                let character = best.string[i]
                if character.isWhitespace { space = true; continue }
                let next = best.string.index(after: i)
                let box = place(((try? best.boundingBox(for: i..<next)) ?? nil)?.boundingBox ?? found.boundingBox)
                guard [box.minX, box.minY, box.width, box.height].allSatisfy(\.isFinite), rect.intersects(box) else { continue }
                if !space, let last = pieces.last, last.box == box {
                    pieces[pieces.count - 1].text.append(character)
                } else {
                    pieces.append(Piece(text: String(character), box: box, spaceBefore: space))
                }
                space = false
            }
            return pieces.isEmpty ? nil : Line(pieces: pieces)
        }
    }

    // MARK: Putting the tiles together

    struct Tile {
        var rect: CGRect
        /// Its own part (`Span.core`).
        var x: Range<CGFloat>, y: Range<CGFloat>
        var screen: CGSize
        var lines: [Line]
        /// Used only where no other tile has anything.
        var onlyFills = false

        /// Whether a box ends where the tile does and the screen goes on, so that it may be only a part of a word.
        func cutsLeft(_ box: CGRect) -> Bool { rect.minX > 0 && abs(box.minX - rect.minX) < ScreenText.edge(box) }
        func cutsRight(_ box: CGRect) -> Bool { rect.maxX < screen.width && abs(box.maxX - rect.maxX) < ScreenText.edge(box) }
        func cutsRow(_ box: CGRect) -> Bool {
            (rect.minY > 0 && box.minY < rect.minY + ScreenText.edge) || (rect.maxY < screen.height && box.maxY > rect.maxY - ScreenText.edge)
        }
    }

    /// How close to a tile's edge Vision places a word that the edge cuts.
    static let edge: CGFloat = 12
    /// Sideways it can leave out the character that is cut, which is at most about as wide as the line is high.
    static func edge(_ box: CGRect) -> CGFloat { max(edge, box.height) }

    /// Words that both edges cut, as they are longer than what the tiles share: puts them together in `right`, where the
    /// next tile can continue them.
    static func stitch(_ left: inout Tile, _ right: inout Tile) {
        for l in left.lines.indices {
            guard let start = left.lines[l].pieces.last, left.cutsRight(start.box), start.box.minX < right.rect.minX + edge(start.box) else { continue }
            let match = right.lines.indices.first { r in
                guard let end = right.lines[r].pieces.first, right.cutsLeft(end.box) else { return false }
                return abs(end.box.midY - start.box.midY) < min(end.box.height, start.box.height) / 2
                    && end.box.maxX > start.box.maxX - edge(start.box) // else the right tile has split the word
            }
            guard let match else { continue }
            let end = right.lines[match].pieces[0]
            right.lines[match].pieces[0] = Piece(text: stitched(start, end), box: start.box.union(end.box), spaceBefore: start.spaceBefore,
                                                  startCut: start.startCut || left.cutsLeft(start.box))
            right.lines[match].cutLeft = left.lines[l].pieces.count > 1 || left.lines[l].cutLeft
            left.lines[l].pieces.removeLast()
            left.lines[l].cutRight = true
        }
        left.lines.removeAll(where: \.pieces.isEmpty)
    }

    /// The text of a word from its two ends, which share some characters: about as many as fit in the shared width, and
    /// exactly as many as make them agree best. Each end gives half of these, away from where its own tile cut it.
    static func stitched(_ start: Piece, _ end: Piece) -> String {
        let a = Array(start.text), b = Array(end.text)
        let advance = (start.box.width + end.box.width) / CGFloat(a.count + b.count)
        let expected = min(a.count, b.count, max(0, Int(((start.box.maxX - end.box.minX) / max(advance, 1)).rounded())))
        let foldedA = a.map(folded), foldedB = b.map(folded)
        let slack = max(3, expected / 4)
        var best = expected, bestScore = -Double.infinity
        for shared in max(1, expected - slack)...max(1, min(a.count, b.count, expected + slack)) {
            let agreeing = (0..<shared).filter { foldedA[a.count - shared + $0] == foldedB[$0] }.count
            let score = Double(agreeing) / Double(shared) - 0.001 * Double(abs(shared - expected))
            if score > bestScore { (best, bestScore) = (shared, score) }
        }
        if bestScore < 0.5 { best = expected }
        return String(a.dropLast(best - best / 2)) + String(b.dropFirst(best / 2))
    }

    /// Each word once: from the tile whose own part it is in, else from one that has it whole, else what there is of it.
    static func chosen(_ tiles: [Tile]) -> [Line] {
        var candidates: [(rank: Int, line: Int, piece: Int)] = []
        var lines: [Line] = []
        for tile in tiles {
            for line in tile.lines {
                let ownRow = tile.y.contains(line.box.midY)
                // Half a line, read as something else; the tile above or below has it whole.
                if !ownRow && tile.cutsRow(line.box) { continue }
                for (i, piece) in line.pieces.enumerated() {
                    let own = ownRow && tile.x.contains(piece.box.midX)
                    let whole = !piece.startCut && !tile.cutsLeft(piece.box) && !tile.cutsRight(piece.box)
                    candidates.append((whole ? (tile.onlyFills ? 2 : own ? 0 : 1) : (own ? 3 : 4), lines.count, i))
                }
                lines.append(line)
            }
        }
        let nonsense = overTwoRows(lines)
        candidates.removeAll { nonsense.contains($0.line) }
        var taken = lines.map { [Bool](repeating: false, count: $0.pieces.count) }
        typealias Place = (box: CGRect, line: Int, piece: Int)
        var rows: [Int: [Place]] = [:] // what is taken, by the 64-pixel rows it touches
        for rank in 0...4 {
            for candidate in candidates where candidate.rank == rank {
                let box = lines[candidate.line].pieces[candidate.piece].box
                // The whole screen is read small, so its boxes are rough, over the next lines too, and its text can be
                // nonsense. It counts only where there is nothing.
                let fills = rank == 2
                let touched = Int(box.minY / 64)...Int(max(box.minY, box.maxY) / 64)
                var there: [Place] = []
                for row in touched {
                    for other in rows[row] ?? [] where taken[other.line][other.piece] {
                        guard fills ? min(other.box.maxY, box.maxY) > max(other.box.minY, box.minY)
                                : abs(other.box.midY - box.midY) < min(other.box.height, box.height) / 2,
                              min(other.box.maxX, box.maxX) > max(other.box.minX, box.minX),
                              !there.contains(where: { $0.line == other.line && $0.piece == other.piece }) else { continue }
                        there.append(other)
                    }
                }
                func shared(_ other: Place) -> CGFloat { min(other.box.maxX, box.maxX) - max(other.box.minX, box.minX) }
                if fills && !there.isEmpty { continue }
                let covered = there.reduce(0) { $0 + shared($1) }
                if covered > box.width / 2 { continue }
                // What is left of a cut word next to the whole one, as two tiles place it slightly differently.
                if rank > 2 && covered > 0 && box.width - covered < box.height / 3 { continue }
                // One tile can take several words as one, so this may have words that are taken already.
                for other in there where shared(other) > other.box.width / 2 { taken[other.line][other.piece] = false }
                taken[candidate.line][candidate.piece] = true
                for row in touched { rows[row, default: []].append((box, candidate.line, candidate.piece)) }
            }
        }
        var result: [Line] = []
        for (l, line) in lines.enumerated() {
            var i = 0
            while i < line.pieces.count {
                guard taken[l][i] else { i += 1; continue }
                let first = i
                while i < line.pieces.count, taken[l][i] { i += 1 }
                result.append(Line(pieces: Array(line.pieces[first..<i]), cutLeft: first > 0 || line.cutLeft,
                                   cutRight: i < line.pieces.count || line.cutRight))
            }
        }
        return result
    }

    /// Vision sometimes takes two rows for one line, which gives nonsense: the lines that lie over two that were also
    /// read one by one.
    static func overTwoRows(_ lines: [Line]) -> Set<Int> {
        let boxes = lines.map(\.box)
        let byRow = boxes.indices.sorted { boxes[$0].midY < boxes[$1].midY }
        var found: Set<Int> = []
        for (i, box) in boxes.enumerated() where box.height > 0 {
            var low = 0, high = byRow.count
            while low < high { // the first whose middle is in the box
                let middle = (low + high) / 2
                if boxes[byRow[middle]].midY < box.minY { low = middle + 1 } else { high = middle }
            }
            var small: [CGRect] = []
            while low < byRow.count, boxes[byRow[low]].midY <= box.maxY {
                let other = boxes[byRow[low]]
                low += 1
                if other.height < 0.65 * box.height, other.maxX > box.minX, other.minX < box.maxX { small.append(other) }
            }
            guard let first = small.first, small.contains(where: { $0.midY - first.midY > 0.7 * max(first.height, $0.height) })
            else { continue }
            // Text of its own beside two small rows, such as a large number with a caption, isn't in the rows: keep that.
            var end = box.minX, widest: CGFloat = 0
            for other in small.sorted(by: { $0.minX < $1.minX }) {
                widest = max(widest, other.minX - end)
                end = max(end, other.maxX)
            }
            if max(widest, box.maxX - end) < box.height / 2 { found.insert(i) }
        }
        return found
    }

    static func joined(_ lines: [Line]) -> [Line] {
        var result: [Line] = []
        for line in lines.sorted(by: { $0.box.minX < $1.box.minX }) {
            let box = line.box
            let before = result.lastIndex { left in
                let l = left.box, height = min(l.height, box.height), gap = box.minX - l.maxX
                // Vision also ends a line for no reason, but then the rest is as close as the next word.
                return abs(l.midY - box.midY) < height / 2 && gap > -height && gap < (left.cutRight || line.cutLeft ? 1.5 : 0.8) * height
            }
            guard let before else { result.append(line); continue }
            var rest = line.pieces
            if !line.cutLeft { rest[0].spaceBefore = box.minX - result[before].box.maxX > box.height / 4 }
            result[before].pieces += rest
            result[before].cutRight = line.cutRight
        }
        return result
    }

    static func inReadingOrder(_ lines: [Line]) -> [Line] {
        var rows: [[Line]] = []
        for line in lines.sorted(by: { $0.box.midY < $1.box.midY }) {
            if let first = rows.last?.first, line.box.midY - first.box.midY < min(first.box.height, line.box.height) / 2 {
                rows[rows.count - 1].append(line)
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap { $0.sorted { $0.box.minX < $1.box.minX } }
    }

    // MARK: Results

    static func places(_ lines: [Line]) -> [Place] {
        lines.map { Place(x: Int($0.box.midX), y: Int($0.box.midY), text: $0.text) }
    }

    /// Every place of `query`, with the point in the middle of it and the whole line as text.
    static func find(_ query: String, in lines: [Line]) -> [Place] {
        let wanted = query.flatMap(folded)
        guard !wanted.isEmpty else { return [] }
        var places: [Place] = []
        for line in lines {
            // Each character with where it is, taking those of a piece as equally wide.
            var characters: [Character] = [], boxes: [CGRect] = []
            for piece in line.pieces {
                let text = piece.text.flatMap(folded)
                let width = piece.box.width / CGFloat(max(1, text.count))
                characters += text
                boxes += text.indices.map {
                    CGRect(x: piece.box.minX + CGFloat($0) * width, y: piece.box.minY, width: width, height: piece.box.height)
                }
            }
            var at = 0
            while at + wanted.count <= characters.count {
                let end = at + wanted.count
                guard characters[at..<end].elementsEqual(wanted) else { at += 1; continue }
                let box = boxes[at..<end].reduce(boxes[at]) { $0.union($1) }
                places.append(Place(x: Int(box.midX), y: Int(box.midY), text: line.text))
                at = end
            }
        }
        return places
    }

    /// For comparing: no spaces (Vision adds and drops them), no case, accents or full-width forms, and one character
    /// for those it takes for each other.
    static func folded(_ character: Character) -> [Character] {
        if character.isWhitespace { return [] }
        return String(character).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).map {
            switch $0 {
            case "1", "i", "|": "l"
            case "0", "ø": "o" // ø: a zero with a slash
            default: $0
            }
        }
    }

    static let maxLines = 400

    /// One "x,y  text" a line, in pixels of a screenshot that is `scale` times smaller than the display.
    static func format(_ places: [Place], scale: Double = 1) -> String {
        var lines = places.prefix(maxLines).map { "\(Int(Double($0.x) / scale)),\(Int(Double($0.y) / scale))  \($0.text)" }
        if places.count > maxLines { lines.append("… \(places.count - maxLines) more left out; look for one with find") }
        return lines.joined(separator: "\n")
    }
}
