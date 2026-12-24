import XCTest
@testable import VitrineCore

final class GuestTextTests: XCTestCase {
    func testUTF8NeedsNoCodePage() {
        XCTAssertEqual(GuestText.decode(Data("中文\r\n".utf8)) { XCTFail("asked"); return nil }, "中文\r\n")
    }

    func testLinesInACodePageAreReadInIt() {
        let big5 = Data([0xa4, 0xa4, 0xa4, 0xe5, 0x0d, 0x0a]) + Data("中文 as UTF-8\r\n".utf8) + Data([0xc0, 0xc9])
        XCTAssertEqual(GuestText.decode(big5) { 950 }, "中文\r\n中文 as UTF-8\r\n檔")
        XCTAssertEqual(GuestText.decode(Data([0x82])) { 850 }, "é")
        // Only what the page doesn't have is lost: here its euro sign, a stray byte and half a character.
        XCTAssertEqual(GuestText.decode(Data([0xa4, 0xa4, 0xa3, 0xe1, 0xa4, 0xe5, 0x20, 0xff, 0x41])) { 950 }, "中\u{fffd}文 \u{fffd}A")
        XCTAssertEqual(GuestText.decode(Data([0xa4, 0xa4, 0xa4])) { 950 }, "中\u{fffd}")
        XCTAssertEqual(GuestText.decode(Data([0xff, 0xa4, 0xa4, 0xa4, 0xe5])) { 950 }, "\u{fffd}中文")
        for page: UInt32? in [nil, 1] { XCTAssertEqual(GuestText.decode(Data([0x61, 0xff])) { page }, "a\u{fffd}") }
    }
}
