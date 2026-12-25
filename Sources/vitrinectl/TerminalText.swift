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
                guard i < b.count else { return b.count - start }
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
                guard i < b.count else { return b.count - start }
                i += 1
                each(.escape(String(decoding: b[(start + 1)..<i], as: UTF8.self)), b[start..<i])
            default:
                each(.escape(String(decoding: [kind], as: UTF8.self)), b[start..<i])
            }
        }
        return 0
    }
}

enum TerminalText {
    /// What a terminal wrote as plain text: without colors and the like, with the last of what was
    /// written over a line, and a new line where the cursor went to another one. `left`: how many bytes
    /// at the end are the beginning of an escape sequence, for the next read.
    static func plain(_ s: String) -> (text: String, left: Int) {
        var done = "", line: [Character] = [], at = 0
        func put(_ c: Character) {
            while line.count < at { line.append(" ") }
            if at < line.count { line[at] = c } else { line.append(c) }
            at += 1
        }
        func newLine() {
            while line.last == " " { line.removeLast() }
            done += String(line) + "\n"
            line = []; at = 0
        }
        let left = TerminalPiece.read(s) { piece, _ in
            switch piece {
            case .text(let t): t.forEach(put)
            case .control(0x0A): newLine()
            case .control(0x0D): at = 0
            case .control(0x08): at = max(0, at - 1)
            case .control(0x09): at = min(at / 8 * 8 + 8, 1000)
            case .csi(let parameters, let final):
                let n = parameters.split(separator: ";", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
                let count = min(max(n.first ?? 0, 1), 1000)
                switch final {
                case "C": at = min(at + count, 1000)
                case "D": at = max(0, at - count)
                case "G": at = count - 1
                case "K" where (n.first ?? 0) == 0: if at < line.count { line.removeSubrange(at...) }
                case "K": line = []
                case "H", "f", "A", "B", "E", "F", "d":
                    if !line.isEmpty { newLine() }
                    if final == "H" || final == "f" { at = n.count > 1 ? min(max(n[1], 1), 1000) - 1 : 0 }
                default: break
                }
            default: break
            }
        }
        return (done + String(line), left)
    }

    /// What is shown again to somebody who comes back, without the questions to the terminal: it
    /// would answer them now, and the answers would be typed.
    static func withoutQueries(_ s: String) -> String {
        var out: [UInt8] = []
        let left = TerminalPiece.read(s) { piece, raw in
            switch piece {
            case .csi(let parameters, let final):
                if ["c", "n", "$p", "t", "x"].contains(final) { return }
                if final == "q" && parameters.hasPrefix(">") || final == "u" && parameters == "?" { return }
            case .string(let kind, let body):
                if kind != UInt8(ascii: "]") || body.contains("?") && !body.hasPrefix("0;") && !body.hasPrefix("2;") && !body.hasPrefix("8;") { return }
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
    private static let normal = ["1": false, "7": true, "25": true, "47": false, "1000": false, "1002": false, "1003": false, "1004": false,
                                 "1005": false, "1006": false, "1015": false, "1047": false, "1049": false, "2004": false, "9001": false]
    private var changed: Set<String> = []
    private var keypad = false
    private var rest = ""

    mutating func feed(_ s: String) {
        let all = rest + s
        var changed = changed, keypad = keypad
        let left = TerminalPiece.read(all) { piece, _ in
            switch piece {
            case .csi(let parameters, let final) where parameters.hasPrefix("?") && (final == "h" || final == "l"):
                for n in parameters.dropFirst().split(separator: ";").map(String.init) {
                    guard let normal = Self.normal[n] else { continue }
                    if (final == "h") == normal { changed.remove(n) } else { changed.insert(n) }
                }
            case .escape("="): keypad = true
            case .escape(">"): keypad = false
            case .escape("c"): changed = []; keypad = false
            default: break
            }
        }
        (self.changed, self.keypad) = (changed, keypad)
        rest = String(decoding: Array(all.utf8).suffix(left), as: UTF8.self)
    }

    func isSet(_ mode: String) -> Bool { changed.contains(mode) != (Self.normal[mode] ?? false) }

    /// Brings the terminal back to normal.
    var undo: String {
        changed.sorted().map { "\u{1B}[?\($0)\(Self.normal[$0] == true ? "h" : "l")" }.joined() + (keypad ? "\u{1B}>" : "") + "\u{1B}[0m"
    }
}
