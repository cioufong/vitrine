import CoreGraphics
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
    static let tile = CGSize(width: 1400, height: 840)
    /// Neighbors share this much, so that every word up to this width is whole in one of them.
    static let overlap = CGSize(width: 480, height: 120)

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

    static func read(_ png: URL) throws -> (lines: [Line], width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithURL(png as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw VitrineError.io("unreadable screenshot") }
        return (try read(image), image.width, image.height)
    }

    static func read(_ image: CGImage) throws -> [Line] {
        var parts: [Line] = []
        for row in spans(image.height, tile: Int(tile.height), overlap: Int(overlap.height)) {
            for column in spans(image.width, tile: Int(tile.width), overlap: Int(overlap.width)) {
                let rect = CGRect(x: column.start, y: row.start, width: column.length, height: row.length)
                guard let part = image.cropping(to: rect) else { throw VitrineError.io("unreadable screenshot") }
                for line in try recognize(part, at: rect) {
                    if let own = clip(line, x: column.core, y: row.core) { parts.append(own) }
                }
            }
        }
        return inReadingOrder(joined(withoutRepeats(parts)))
    }

    private static func recognize(_ image: CGImage, at rect: CGRect) throws -> [Line] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // Better than naming languages, for English too. Correction would change commands, paths and names.
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch {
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

    /// The pieces of a line that lie in a tile's own part. Two tiles place a word slightly differently, so each takes a
    /// little more; `withoutRepeats` drops what both took.
    static func clip(_ line: Line, x: Range<CGFloat>, y: Range<CGFloat>) -> Line? {
        let slack: CGFloat = 8
        let own = line.pieces.indices.filter {
            let box = line.pieces[$0].box
            return box.midX >= x.lowerBound - slack && box.midX < x.upperBound + slack
                && line.box.midY >= y.lowerBound - slack && line.box.midY < y.upperBound + slack
        }
        guard let first = own.first, let last = own.last else { return nil }
        return Line(pieces: Array(line.pieces[first...last]), cutLeft: first > 0, cutRight: last < line.pieces.count - 1)
    }

    static func withoutRepeats(_ lines: [Line]) -> [Line] {
        var kept: [Line] = []
        for line in lines {
            var line = line
            let near = kept.filter { $0.box.intersects(line.box) }.flatMap(\.pieces)
            line.pieces.removeAll { piece in
                near.contains { other in
                    let shared = piece.box.intersection(other.box)
                    guard !shared.isNull else { return false }
                    return shared.width * shared.height > 0.5 * min(piece.box.width * piece.box.height, other.box.width * other.box.height)
                }
            }
            if !line.pieces.isEmpty { kept.append(line) }
        }
        return kept
    }

    static func joined(_ lines: [Line]) -> [Line] {
        var result: [Line] = []
        for line in lines.sorted(by: { $0.box.minX < $1.box.minX }) {
            let box = line.box
            let before = result.lastIndex { left in
                let l = left.box, height = min(l.height, box.height), gap = box.minX - l.maxX
                return (left.cutRight || line.cutLeft) && abs(l.midY - box.midY) < height / 2 && gap > -height && gap < 1.5 * height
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
            var characters: [Character] = [], owner: [Int] = []
            for (i, piece) in line.pieces.enumerated() {
                let text = piece.text.flatMap(folded)
                characters += text
                owner += Array(repeating: i, count: text.count)
            }
            var at = 0
            while at + wanted.count <= characters.count {
                guard Array(characters[at..<(at + wanted.count)]) == wanted else { at += 1; continue }
                let box = Line(pieces: Array(line.pieces[owner[at]...owner[at + wanted.count - 1]])).box
                places.append(Place(x: Int(box.midX), y: Int(box.midY), text: line.text))
                at += wanted.count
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
        if places.count > maxLines { lines.append("… \(places.count - maxLines) more left out") }
        return lines.joined(separator: "\n")
    }
}
