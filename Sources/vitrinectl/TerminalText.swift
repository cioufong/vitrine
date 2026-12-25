import Foundation
import VitrineCore

/// The keys that `job write` and the MCP tool write_job know by name.
enum TerminalKeys {
    /// The size of a terminal that nobody looks at.
    static let cols = 120, rows = 40
    static let help = "enter, tab, escape, space, backspace, delete, insert, up, down, left, right, home, end, pageup, pagedown, f1 to f12, ctrl-a to ctrl-z, alt-<character>"

    private static let cursor = ["up": "A", "down": "B", "right": "C", "left": "D", "home": "H", "end": "F"]
    private static let others = ["enter": "\r", "return": "\r", "tab": "\t", "escape": "\u{1B}", "esc": "\u{1B}", "space": " ", "backspace": "\u{7F}",
                                 "delete": "\u{1B}[3~", "insert": "\u{1B}[2~", "pageup": "\u{1B}[5~", "pagedown": "\u{1B}[6~",
                                 "f1": "\u{1B}OP", "f2": "\u{1B}OQ", "f3": "\u{1B}OR", "f4": "\u{1B}OS", "f5": "\u{1B}[15~", "f6": "\u{1B}[17~",
                                 "f7": "\u{1B}[18~", "f8": "\u{1B}[19~", "f9": "\u{1B}[20~", "f10": "\u{1B}[21~", "f11": "\u{1B}[23~", "f12": "\u{1B}[24~"]

    /// What the key sends. `applicationKeys`: the program asked for the other kind of cursor keys.
    static func bytes(_ name: String, applicationKeys: Bool = false) throws -> Data {
        let key = name.lowercased()
        if let c = cursor[key] { return Data("\u{1B}\(applicationKeys ? "O" : "[")\(c)".utf8) }
        if let s = others[key] { return Data(s.utf8) }
        for prefix in ["ctrl-", "ctrl+", "control-", "c-"] where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count).utf8
            if rest.count == 1, let c = rest.first, (0x61...0x7A).contains(c) || (0x5B...0x5F).contains(c) { return Data([c & 0x1F]) }
        }
        for prefix in ["alt-", "alt+", "m-"] where key.hasPrefix(prefix) && name.count == prefix.count + 1 {
            return Data("\u{1B}\(name.suffix(1))".utf8)
        }
        throw VitrineError.invalidConfig("unknown key \"\(name)\" (\(help))")
    }
}

/// One piece of what a terminal wrote.
private enum TerminalPiece {
    case text(String)
    case control(UInt8)
    /// CSI: parameters with their prefix ("?25"), intermediates and the final byte ("h", "$p").
    case csi(parameters: String, final: String)
    /// OSC (`]`), DCS (`P`), APC (`_`), PM (`^`), SOS (`X`).
    case string(kind: UInt8, body: String)
    /// Any other escape, such as "=" or "(B".
    case escape(String)

    /// Reads all of `s`; returns how many bytes at its end are the beginning of a sequence.
    static func read(_ s: String, _ each: (TerminalPiece, _ raw: ArraySlice<UInt8>) -> Void) -> Int {
        let b = Array(s.utf8)
        var i = 0
        while i < b.count {
            let start = i
            if b[i] >= 0x20, b[i] != 0x7F {
                while i < b.count, b[i] >= 0x20, b[i] != 0x7F { i += 1 }
                each(.text(String(decoding: b[start..<i], as: UTF8.self)), b[start..<i])
                continue
            }
            guard b[i] == 0x1B else {
                i += 1
                each(.control(b[start]), b[start..<i])
                continue
            }
            i += 1
            guard i < b.count else { return b.count - start }
            let kind = b[i]
            i += 1
            switch kind {
            case UInt8(ascii: "["):
                let from = i
                while i < b.count, (0x30...0x3F).contains(b[i]) { i += 1 }
                let parameters = String(decoding: b[from..<i], as: UTF8.self), last = i
                while i < b.count, (0x20...0x2F).contains(b[i]) { i += 1 }
                guard i < b.count else { return b.count - start < 256 ? b.count - start : 0 } // that is none
                i += 1
                each(.csi(parameters: parameters, final: String(decoding: b[last..<i], as: UTF8.self)), b[start..<i])
            case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"), UInt8(ascii: "^"), UInt8(ascii: "X"):
                let from = i
                while i < b.count, b[i] != 0x07, b[i] != 0x1B { i += 1 }
                // Ended by BEL or ESC \. One that never ends isn't waited for.
                if i == b.count || (b[i] == 0x1B && i + 1 == b.count) {
                    if b.count - start < 4096 { return b.count - start }
                    i = b.count
                }
                let body = String(decoding: b[from..<i], as: UTF8.self)
                if i < b.count { i += b[i] == 0x07 ? 1 : b[i + 1] == UInt8(ascii: "\\") ? 2 : 0 }
                each(.string(kind: kind, body: body), b[start..<i])
            case 0x20...0x2F:
                while i < b.count, (0x20...0x2F).contains(b[i]) { i += 1 }
                guard i < b.count else { return b.count - start < 256 ? b.count - start : 0 }
                i += 1
                each(.escape(String(decoding: b[(start + 1)..<i], as: UTF8.self)), b[start..<i])
            default:
                each(.escape(String(decoding: [kind], as: UTF8.self)), b[start..<i])
            }
        }
        return 0
    }
}

/// A line as the terminal has it: cells, of which a wide character takes two, on as many rows as it needs.
private struct TerminalLine {
    let cols: Int
    private var cells: [Character?] = [] // nil: the second half of the one before; blank: nothing written, or erased
    private static let blank: Character = "\0"
    /// The most cells there were: rows that were erased again are still below.
    private var most = 0
    /// The rows that a line feed began, not text that was too long for the one above.
    private var breaks: Set<Int> = []
    /// Where the text begins that is asked for. What is changed before it belongs to it.
    private var from = 0
    private var at = 0
    /// The last column was written. The cursor stays on it until something else is.
    private var full = false

    init(cols: Int) { self.cols = max(cols, 2) }

    var isEmpty: Bool { cells.count <= from }
    var text: String {
        func trimmed(_ start: Int, _ end: Int) -> Int {
            var end = end
            while end > start, cells[end - 1] == " " || cells[end - 1] == Self.blank { end -= 1 }
            return end
        }
        let end = trimmed(from, max(from, cells.count))
        var out = "", start = from
        while start < end {
            let rowEnd = (start / cols + 1) * cols
            // A row that isn't full didn't go on in the next one.
            let cut = rowEnd < end && (cells[rowEnd - 1] == Self.blank || breaks.contains(rowEnd))
            let stop = cut ? trimmed(start, rowEnd) : min(rowEnd, end)
            for case let c? in cells[start..<stop] { out.append(c == Self.blank ? " " : c) }
            if cut { out += "\n" }
            start = rowEnd
        }
        return out
    }
    /// Only what comes from now on is asked for.
    mutating func begin() { from = cursor + (full ? 1 : 0) }
    private var cursor: Int { full ? at - 1 : at }
    private var row: Int { cursor / cols * cols }
    var column: Int { cursor - row }

    /// Writes one cell, and not half of a wide character that was there.
    private mutating func set(_ i: Int, _ c: Character?) {
        while cells.count <= i { cells.append(Self.blank) }
        most = max(most, cells.count)
        from = min(from, i)
        if cells[i] == nil, c != nil, i > 0 { cells[i - 1] = " " }
        if i + 1 < cells.count, cells[i + 1] == nil { cells[i + 1] = " " }
        cells[i] = c
    }
    mutating func put(_ c: Character) {
        let width = Self.width(c)
        if width == 0 { // belongs to the one before
            guard let i = cells[..<min(at, cells.count)].lastIndex(where: { $0 != nil }), let before = cells[i] else { return }
            let both = String(before) + String(c)
            if both.count == 1 { cells[i] = Character(both) }
            return
        }
        if width == 2, at % cols == cols - 1 { set(at, " "); (at, full) = (at + 1, true) }
        if full { breaks.remove(at) }
        set(at, c)
        if width == 2 { set(at + 1, nil) }
        at += width
        full = at % cols == 0
    }
    /// The cursor goes to another line, and there is nothing of this one to show.
    mutating func forget() { (cells, breaks, at, full, most, from) = ([], [], column, false, 0, 0) }
    mutating func move(to column: Int) { (at, full) = (row + min(max(column, 0), cols - 1), false) }
    mutating func move(by n: Int) { move(to: column + n) }
    /// Within the line; false if that is another one.
    mutating func goUp(_ rows: Int) -> Bool {
        guard cursor >= rows * cols else { return false }
        (at, full) = (cursor - rows * cols, false)
        return true
    }
    mutating func feed() -> Bool {
        guard goDown(1) else { return false }
        if row >= cells.count || cells[row..<min(row + cols, cells.count)].allSatisfy({ $0 == Self.blank }) { breaks.insert(row) }
        return true
    }
    mutating func goDown(_ rows: Int) -> Bool {
        guard row + rows * cols < most else { return false }
        (at, full) = (cursor + rows * cols, false)
        return true
    }
    /// 0: from the cursor to the end of the row, 1: to the cursor, 2: all of the row.
    mutating func erase(_ what: Int) {
        let row = row, end = min(row + cols, cells.count), cursor = cursor
        (at, full) = (cursor, false)
        switch what {
        case 0: clear(cursor, end)
        case 1: clear(row, min(cursor + 1, end))
        case 2: clear(row, end)
        default: break
        }
    }
    mutating func eraseRest() {
        (at, full) = (cursor, false)
        clear(at, cells.count)
    }
    mutating func blank(_ n: Int) {
        let end = min(cursor + n, row + cols, cells.count)
        (at, full) = (cursor, false)
        clear(at, end)
    }
    private mutating func clear(_ from: Int, _ to: Int) {
        guard from < to else { return }
        for i in from..<to { set(i, Self.blank) }
        if to == cells.count { cells.removeSubrange(from...) }
    }
    /// Moves the rest of the row to the right, or to the left over what is at the cursor.
    mutating func shift(by n: Int) {
        let end = min(row + cols, cells.count), isLast = end == cells.count
        (at, full) = (cursor, false)
        guard at < end else { return }
        var rest = Array(cells[at..<end])
        if n > 0 { rest.insert(contentsOf: [Character?](repeating: " ", count: n), at: 0) } else { rest.removeFirst(min(-n, rest.count)) }
        if rest.first == .some(nil) { rest[0] = " " }
        let room = (isLast ? row + cols : end) - at
        if rest.count > room { rest.removeSubrange(room...) }
        if !isLast { while rest.count < room { rest.append(Self.blank) } }
        clear(at, end)
        for (i, c) in rest.enumerated() {
            if at + i < cells.count { cells[at + i] = c } else { cells.append(c) }
        }
        most = max(most, cells.count)
    }

    private static let wide: [ClosedRange<UInt32>] = [
        0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xA960...0xA97F, 0xAC00...0xD7A3,
        0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD
    ]
    static func width(_ c: Character) -> Int {
        guard let u = c.unicodeScalars.first else { return 0 }
        if u.value < 0x300 { return 1 }
        switch u.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .format: return 0
        default: break
        }
        if u.properties.isEmojiPresentation || c.unicodeScalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
        return wide.contains { $0.contains(u.value) } ? 2 : 1
    }
}

enum TerminalText {
    /// What a terminal wrote as plain text: without colors and the like, with the last of what was
    /// written over a line, and a new line where the cursor went to another one. `left`: how many bytes
    /// at the end are the beginning of an escape sequence, for the next read. `before`: what it wrote
    /// before that, for where the cursor is.
    static func plain(_ s: String, after before: String = "", cols: Int = TerminalKeys.cols) -> (text: String, left: Int) {
        var done = "", line = TerminalLine(cols: cols)
        func newLine() {
            done += line.text + "\n"
            line = TerminalLine(cols: cols)
        }
        func take(_ piece: TerminalPiece, _: ArraySlice<UInt8>) {
            switch piece {
            case .text(let t): t.forEach { line.put($0) }
            case .control(0x0A): if !line.feed() { newLine() }
            case .control(0x0D): line.move(to: 0)
            case .control(0x08): line.move(by: -1)
            case .control(0x09): line.move(to: line.column / 8 * 8 + 8)
            case .csi(let parameters, let final):
                let n = parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
                let first = n.first ?? 0, count = min(max(first, 1), cols)
                switch final {
                case "C": line.move(by: count)
                case "D": line.move(by: -count)
                case "G", "`": line.move(to: count - 1)
                case "K": line.erase(first)
                case "J" where first == 0: line.eraseRest()
                case "@": line.shift(by: count)
                case "P": line.shift(by: -count)
                case "X": line.blank(count)
                case "A" where line.goUp(count), "B" where line.goDown(count): break
                case "H", "f", "A", "B", "E", "F", "d":
                    if !line.isEmpty { newLine() } else { line.forget() }
                    if final == "H" || final == "f" { line.move(to: n.count > 1 ? min(max(n[1], 1), cols) - 1 : 0) }
                default: break
                }
            default: break
            }
        }
        var s = s
        if !before.isEmpty {
            let cut = TerminalPiece.read(before, take)
            s = String(decoding: Array(before.utf8).suffix(cut), as: UTF8.self) + s
            done = ""
            line.begin()
        }
        let left = TerminalPiece.read(s, take)
        // What wasn't UTF-8 has another length here than in the guest: then nothing is kept for the next read.
        let cut = Array(s.utf8).suffix(left)
        return (done + line.text, String(decoding: cut, as: UTF8.self).contains("\u{FFFD}") ? 0 : left)
    }

    /// What may be sent to a terminal again: titles, links and colors.
    private static let shownAgain: Set<Substring> = ["0", "1", "2", "4", "8", "10", "11", "12", "104", "110", "111", "112"]

    /// What is shown again to somebody who comes back, without the questions to the terminal: it
    /// would answer them now, and the answers would be typed.
    static func withoutQueries(_ s: String) -> String {
        var out: [UInt8] = []
        let left = TerminalPiece.read(s) { piece, raw in
            switch piece {
            case .csi(let parameters, let final):
                if ["c", "n", "$p", "t", "x", "$w", "*y", "$u"].contains(final) { return }
                if final == "q" && parameters.hasPrefix(">") || parameters.hasPrefix("?") && ["u", "m", "S"].contains(final) { return }
                if parameters == "?2048" { return } // makes a terminal report its size
            case .string(let kind, let body):
                let number = body.prefix { $0 != ";" }
                guard kind == UInt8(ascii: "]"), shownAgain.contains(number) else { return } // others set the clipboard, or ask
                if body.contains("?"), !["0", "1", "2", "8"].contains(number) { return }
            case .escape("Z"), .control(0x05), .control(0x07): return
            default: break
            }
            out += raw
        }
        return String(decoding: out + Array(s.utf8).suffix(left), as: UTF8.self)
    }
}

/// The modes that a terminal's output has set, to undo them when leaving it.
struct TerminalModes {
    /// Private modes, with what is normal.
    private static let normal = ["1": false, "6": false, "7": true, "25": true, "47": false, "1000": false, "1002": false, "1003": false, "1004": false,
                                 "1005": false, "1006": false, "1015": false, "1016": false, "1047": false, "1049": false, "2004": false,
                                 "2026": false, "2031": false, "2048": false, "9001": false]
    private struct State {
        var changed: Set<String> = []
        var keypad = false
        /// The keyboard sends more than usual: the kitty protocol, xterm's modifyOtherKeys.
        var kitty = false, otherKeys = false
    }
    private var state = State()
    private var rest = ""

    mutating func feed(_ s: String) {
        let all = rest + s
        var state = state
        let left = TerminalPiece.read(all) { piece, _ in
            switch piece {
            case .csi(let parameters, let final) where parameters.hasPrefix("?") && (final == "h" || final == "l"):
                for n in parameters.dropFirst().split(separator: ";").map(String.init) {
                    guard let normal = Self.normal[n] else { continue }
                    if (final == "h") == normal { state.changed.remove(n) } else { state.changed.insert(n) }
                }
            case .csi(let parameters, "u") where parameters.hasPrefix(">") || parameters.hasPrefix("="): state.kitty = true
            case .csi(let parameters, "m") where parameters.hasPrefix(">4"): state.otherKeys = true
            case .escape("="): state.keypad = true
            case .escape(">"): state.keypad = false
            case .escape("c"): state.changed = []; state.keypad = false
            default: break
            }
        }
        self.state = state
        rest = String(decoding: Array(all.utf8).suffix(left), as: UTF8.self)
    }

    func isSet(_ mode: String) -> Bool { state.changed.contains(mode) != (Self.normal[mode] ?? false) }

    /// What programs change without a mode: margins (setting them moves the cursor), the line-drawing
    /// characters, inserting, the cursor's shape, colors.
    static let always = "\u{1B}7\u{1B}[r\u{1B}8\u{1B}(B\u{0F}\u{1B}[4l\u{1B}[0 q\u{1B}[0m"

    /// Brings the terminal back to normal.
    var undo: String {
        let kitty = state.kitty ? "\u{1B}[<99u\u{1B}[=0u" : "" // each screen has its own
        let modes = state.changed.sorted().map { "\u{1B}[?\($0)\(Self.normal[$0] == true ? "h" : "l")" }.joined()
        return kitty + modes + kitty + (state.otherKeys ? "\u{1B}[>4m" : "") + (state.keypad ? "\u{1B}>" : "") + Self.always
    }
}

/// Finds Ctrl-] in what the keyboard sends: as the one byte, or as programs that want to know every key
/// make a terminal send it (CSI 93;5u, CSI 27;5;93~).
enum TerminalLeave {
    enum Found: Equatable {
        case no
        /// How many bytes come before it.
        case at(Int)
        /// The end may be the beginning of it.
        case maybe
    }

    static func find(in b: [UInt8]) -> Found {
        var i = 0
        while i < b.count {
            if b[i] == 0x1D { return .at(i) }
            guard b[i] == 0x1B else { i += 1; continue }
            guard i + 1 < b.count else { return .maybe }
            guard b[i + 1] == UInt8(ascii: "[") else { i += 1; continue }
            var end = i + 2
            while end < b.count, (0x30...0x3F).contains(b[end]) { end += 1 }
            guard end < b.count else { return end - i < 32 ? .maybe : .no }
            let words = String(decoding: b[(i + 2)..<end], as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
            if b[end] == UInt8(ascii: "u"), words.count >= 2, words[0].split(separator: ":").first == "93", isControl(words[1]) { return .at(i) }
            if b[end] == UInt8(ascii: "~"), words.count == 3, words[0] == "27", words[2] == "93", isControl(words[1]) { return .at(i) }
            i = end
        }
        return .no
    }

    /// One more than the modifiers' bits, of which Caps Lock and Num Lock don't count; then 3 if the key was let go.
    private static func isControl(_ word: Substring) -> Bool {
        let parts = word.split(separator: ":")
        guard let first = parts.first, let n = Int(first), n > 0, n < 1000 else { return false }
        return (n - 1) & 0x3F == 4 && !(parts.count > 1 && parts[1] == "3")
    }
}
