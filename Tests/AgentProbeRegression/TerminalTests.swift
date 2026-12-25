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
                            "\u{1B}[999999999999999999999Cx": " x", "\u{1B}[2147483647Cx": String(repeating: " ", count: 1000) + "x"] {
            let r = TerminalText.plain(raw)
            XCTAssertEqual(r.text, want, raw.debugDescription); XCTAssertEqual(r.left, 0, raw.debugDescription)
        }
        for (raw, left) in ["ok\u{1B}": 1, "ok\u{1B}[3": 3, "ok\u{1B}]0;ti": 6, "ok\u{1B}]0;ti\u{1B}": 7] {
            let r = TerminalText.plain(raw)
            XCTAssertEqual(r.text, "ok"); XCTAssertEqual(r.left, left, raw.debugDescription)
        }
        XCTAssertEqual(TerminalText.plain("\u{1B}]" + String(repeating: "x", count: 5000)).left, 0, "one that never ends isn't waited for")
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
                            "\u{1B}[18t\u{1B}[2 qd": "\u{1B}[2 qd", "end\u{1B}[3": "end\u{1B}[3", "ding\u{7}": "ding"] {
            XCTAssertEqual(TerminalText.withoutQueries(raw), want, raw.debugDescription)
        }
    }

    func testModesAreUndone() {
        var m = TerminalModes()
        XCTAssertEqual(m.undo, "\u{1B}[0m")
        m.feed("\u{1B}[?1049h\u{1B}[?1h\u{1B}[?2"); m.feed("5l\u{1B}=\u{1B}[?9999h")
        XCTAssertTrue(m.isSet("1")); XCTAssertFalse(m.isSet("25")); XCTAssertTrue(m.isSet("7"))
        XCTAssertEqual(m.undo, "\u{1B}[?1l\u{1B}[?1049l\u{1B}[?25h\u{1B}>\u{1B}[0m")
        m.feed("\u{1B}[?1049;1l\u{1B}[?25h\u{1B}>")
        XCTAssertEqual(m.undo, "\u{1B}[0m")
    }
}
