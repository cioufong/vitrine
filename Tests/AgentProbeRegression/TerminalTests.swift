import XCTest
import VitrineCore
@testable import vitrinectl

final class TerminalTests: XCTestCase {
    func testParse() throws {
        XCTAssertEqual(try TerminalSession.parse(["vm"]).open, .new(command: nil))
        XCTAssertEqual(try TerminalSession.parse(["vm", "--", "vim", "-R", "x"]).open, .new(command: "vim -R x"))
        XCTAssertEqual(try TerminalSession.parse(["vm", "0A1B2C3D"]).open, .existing("0a1b2c3d"))
        for bad in [[], ["--"], ["vm", "--"], ["vm", "htop"], ["vm", "0a1b2c3d", "x"]] as [[String]] {
            XCTAssertThrowsError(try TerminalSession.parse(bad[...]), "\(bad)")
        }
        let start = try Jobs.parse(["start", "vm", "--terminal", "--", "python3"]).call
        XCTAssertEqual(start.terminal, true); XCTAssertEqual(start.command, "python3"); XCTAssertNotNil(start.cols)
        XCTAssertNil(try Jobs.parse(["start", "vm", "--", "x", "--terminal"]).call.terminal)
        let shell = try Jobs.parse(["start", "vm", "--terminal"]).call
        XCTAssertEqual(shell.terminal, true); XCTAssertNil(shell.command)
        XCTAssertEqual(try Jobs.parse(["write", "vm", "0a1b2c3d", "ls", "--key", "Enter"]).call.input, Data("ls\r".utf8))
        XCTAssertEqual(try Jobs.parse(["write", "vm", "0a1b2c3d", "ls", "-l", "--key", "enter", "x"]).call.input, Data("ls -l\rx".utf8))
        XCTAssertEqual(try Jobs.parse(["write", "vm", "0a1b2c3d", "--", "--key", "up"]).call.input, Data("--key up".utf8))
        XCTAssertThrowsError(try Jobs.parse(["write", "vm", "0a1b2c3d", "hi", "--kye", "enter"]))
        XCTAssertThrowsError(try Jobs.parse(["write", "vm", "0a1b2c3d"])); XCTAssertThrowsError(try Jobs.parse(["write", "vm", "0a1b2c3d", "--key"]))
    }

    func testKeys() throws {
        for (name, want) in ["enter": "\r", "ctrl-c": "\u{3}", "Ctrl-Z": "\u{1A}", "ctrl-[": "\u{1B}", "up": "\u{1B}[A", "F5": "\u{1B}[15~", "alt-B": "\u{1B}B"] {
            XCTAssertEqual(String(decoding: try TerminalKeys.bytes(name), as: UTF8.self), want, name)
        }
        XCTAssertEqual(try TerminalKeys.bytes("up", applicationKeys: true), Data("\u{1B}OA".utf8))
        for bad in ["", "ctrl-", "ctrl-1", "ctrl-ab", "hyper-x", "alt-"] { XCTAssertThrowsError(try TerminalKeys.bytes(bad), bad) }
    }

    func testPlain() {
        for (raw, want) in ["a\r\nb\r\n": "a\nb\n", "\u{1B}[1;31mred\u{1B}[0m": "red", "10%\r20%\r100%": "100%", "abc\u{8}\u{8}X": "aXc",
                            "\u{1B}]0;title\u{7}$ ls": "$ ls", "\u{1B}]0;title\u{1B}\\$": "$", "a\u{1B}[3Cb": "a   b", "one\u{1B}[5;3Htwo": "one\n  two",
                            "long line\r\u{1B}[Kx": "x", "\u{1B}(B\u{1B}=中文\u{1B}[?25l字": "中文字", "a\tb": "a       b", "\u{1B}P1$r0m\u{1B}\\ok": "ok",
                            "\u{1B}[999999999999999999999Cx": " x", "\u{1B}[2147483647Cx": String(repeating: " ", count: TerminalKeys.cols - 1) + "x"] {
            let r = TerminalText.plain(raw)
            XCTAssertEqual(r.text, want, raw.debugDescription); XCTAssertEqual(r.left, 0, raw.debugDescription)
        }
        for (raw, left) in ["ok\u{1B}": 1, "ok\u{1B}[3": 3, "ok\u{1B}]0;ti": 6, "ok\u{1B}]0;ti\u{1B}": 7] {
            let r = TerminalText.plain(raw)
            XCTAssertEqual(r.text, "ok"); XCTAssertEqual(r.left, left, raw.debugDescription)
        }
        XCTAssertEqual(TerminalText.plain("\u{1B}]" + String(repeating: "x", count: 5000)).left, 0, "one that never ends isn't waited for")
        XCTAssertEqual(TerminalText.plain("\u{1B}[" + String(repeating: "1", count: 5000)).left, 0)
        XCTAssertEqual(TerminalText.plain("\u{1B}]\u{FFFD}\u{FFFD}").left, 0, "its length in the guest isn't known")
    }

    func testReadsGoOnBeforeACutSequence() {
        let job = VMControl.Job(id: "00000001", command: "", state: "running", started: Date(timeIntervalSince1970: 0), terminal: true)
        let now = Date(timeIntervalSince1970: 5)
        XCTAssertEqual(Jobs.formatRead(.init(jobs: [job], output: "ok\u{1B}[3", offset: 10, nextOffset: 15, size: 15), now: now),
                       "job 00000001 running for 5 s\noutput bytes 10–12 of 15; next offset 12\nok")
        XCTAssertEqual(Jobs.formatList([job], now: now), "00000001  terminal, running for 5 s  (shell)")
    }

    func testQueriesAreNotAskedAgain() {
        for (raw, want) in ["\u{1B}[c\u{1B}[>0c\u{1B}[6n\u{1B}[5nx": "x", "\u{1B}]11;?\u{7}y": "y", "\u{1B}]0;why?\u{7}z": "\u{1B}]0;why?\u{7}z",
                            "\u{1B}P+q544e\u{1B}\\a": "a", "\u{1B}[?2026$pb": "b", "\u{1B}[>q\u{1B}[?uc": "c", "\u{1B}[31mkept\u{1B}[0m\r\n": "\u{1B}[31mkept\u{1B}[0m\r\n",
                            "\u{1B}[18t\u{1B}[2 qd": "\u{1B}[2 qd", "end\u{1B}[3": "end\u{1B}[3", "ding\u{7}": "ding",
                            "\u{1B}]52;c;aGk=\u{7}e": "e", "\u{1B}[?4mf": "f", "\u{1B}[?2048hg": "g", "\u{1B}]1337;ReportCellSize\u{7}h": "h"] {
            XCTAssertEqual(TerminalText.withoutQueries(raw), want, raw.debugDescription)
        }
    }

    func testModesAreUndone() {
        var m = TerminalModes()
        XCTAssertEqual(m.undo, TerminalModes.always)
        m.feed("\u{1B}[?1049h\u{1B}[?1h\u{1B}[?2"); m.feed("5l\u{1B}=\u{1B}[?9999h")
        XCTAssertTrue(m.isSet("1")); XCTAssertFalse(m.isSet("25")); XCTAssertTrue(m.isSet("7"))
        XCTAssertEqual(m.undo, "\u{1B}[?1l\u{1B}[?1049l\u{1B}[?25h\u{1B}>" + TerminalModes.always)
        m.feed("\u{1B}[?1049;1l\u{1B}[?25h\u{1B}>")
        XCTAssertEqual(m.undo, TerminalModes.always)
        m.feed("\u{1B}[>1u\u{1B}[>4;2m\u{1B}[?1049h")
        XCTAssertFalse(TerminalModes.always.contains("?6l"), "it moves the cursor")
        XCTAssertEqual(m.undo, "\u{1B}[<99u\u{1B}[=0u\u{1B}[?1049l\u{1B}[<99u\u{1B}[=0u\u{1B}[>4m" + TerminalModes.always)
    }

    func testLeaveKey() {
        for (typed, want) in ["ab\u{1D}c": .at(2), "x\u{1B}[93;5u": .at(1), "\u{1B}[27;5;93~": .at(0), "\u{1B}[93::93;69:1;29u": .at(0),
                              "\u{1B}[93;5:3u": .no, "\u{1B}[93;6u": .no, "\u{1B}[93u": .no, "\u{1B}[A\u{1D}": .at(3), "ls\r": .no, "\u{1B}b": .no,
                              "a\u{1B}": .maybe, "\u{1B}[93;": .maybe, "\u{1B}[27;5;93": .maybe, "\u{1B}[200~x\u{1B}[201~": .no] as [String: TerminalLeave.Found] {
            XCTAssertEqual(TerminalLeave.find(in: Array(typed.utf8)), want, typed.debugDescription)
        }
    }

    func testPlainWithinALine() {
        let cols = 10
        for (raw, want) in [
            "0123456789 \r\u{1B}[Kab": "0123456789ab", // how zsh goes to the next row
            "0123456789\rX": "X123456789",
            "0123456789abc\u{1B}[A\rX": "X123456789abc", "0123456789abc\u{1B}[A\rX\r\n\r\nnew": "X123456789abc\nnew",
            "中文\u{8}\u{8}字": "中字", "中文\u{8}\u{8}x": "中x", "012345678中": "012345678 中",
            "abcdef\u{8}\u{8}\u{8}\u{1B}[@X": "abcXdef", "abcdef\u{8}\u{8}\u{8}\u{1B}[2P": "abcf", "abcdef\r\u{1B}[2X": "  cdef",
            "old text\r\u{1B}[Jnew": "new", "abc\u{1B}[2K\rx": "x", "e\u{301}x": "e\u{301}x", "👍x\u{8}y": "👍y"
        ] {
            XCTAssertEqual(TerminalText.plain(raw, cols: cols).text, want, raw.debugDescription)
        }
    }

    func testPlainAfterWhatWasThere() {
        for (before, raw, want) in [
            ("x\r\n$ ", "01234567 \r\u{1B}[K9", "012345679"),
            ("$ ", "01234567 \r\u{1B}[Kab\r\nout", "01234567ab\nout"),
            ("$ ab", "\u{8}\u{8}cd", "cd"), ("$ ", "\r\nout", "\nout"), ("$ ", "\u{1B}[Hnew", "new"), ("a prompt of two $ ", "\u{1B}[Hnew", "new"), ("a\u{1B}[3", "1mb", "b"), ("", "a", "a")
        ] {
            XCTAssertEqual(TerminalText.plain(raw, after: before, cols: 10).text, want, "\(before.debugDescription) \(raw.debugDescription)")
        }
    }

    func testPlainAfterRowsWereErased() {
        // Deleted back to the row above, then more is typed; and a line that ends there.
        let back = "0123456789abc\r\u{1B}[K\u{1B}[A\u{1B}[8C\u{1B}[K"
        XCTAssertEqual(TerminalText.plain(back + "Z", cols: 10).text, "01234567Z")
        XCTAssertEqual(TerminalText.plain(back + "\r\n\u{1B}[AZ", cols: 10).text, "Z1234567")
        XCTAssertEqual(TerminalText.plain(back + "\r\nout\r\n", cols: 10).text, "01234567\nout\n")
        let full = "0123456789a\u{8}\u{1B}[K\u{1B}[A" // back to exactly one row
        XCTAssertEqual(TerminalText.plain(full + "\r\nout", cols: 10).text, "0123456789\nout")
        XCTAssertEqual(TerminalText.plain(full + "\r\n\u{1B}[A\u{1B}[9C9ab", cols: 10).text, "0123456789ab")
    }

    func testPlainTakesNoLongForAnything() {
        let began = Date()
        for piece in ["\u{1B}[2K x", "\u{1B}[A\u{1B}[@x", "\u{1B}[P中\u{8}", "\u{1B}[J\u{1B}[99Cx", "\r\u{1B}[1K"] {
            _ = TerminalText.plain(String(repeating: "x", count: 30_000) + String(repeating: piece, count: 34_000 / piece.utf8.count))
        }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
    }
}
