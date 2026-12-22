import XCTest
@testable import VitrineCore

final class ReleaseCheckTests: XCTestCase {
    private func v(_ s: String) throws -> ReleaseVersion { try XCTUnwrap(ReleaseVersion(s), s) }

    func testVersionsCompareByNumber() throws {
        XCTAssertLessThan(try v("0.4.9"), try v("v0.4.10"))
        XCTAssertLessThan(try v("0.4.2"), try v("0.5"))
        XCTAssertLessThan(try v("0.4"), try v("0.4.1"))
        XCTAssertEqual(try v("0.5.0"), try v("v0.5"))
        XCTAssertEqual(try v("v0.5.0").description, "0.5.0")
    }

    func testOtherTagsAreNotVersions() {
        for s in ["runtime3d-0.1.1", "", "v", "1", "0.4.2-3-gabcdef", "0..4", "0.4.x", "1.2.3.4.5", "0.99999999999999999999", "٠.٤", "0.4/../x"] {
            XCTAssertNil(ReleaseVersion(s), s)
        }
    }

    func testParsesGitHubsResponseAndBuildsThePageItself() throws {
        let r = try Release.parse(Data(##"{"tag_name":"v0.4.2","body":"# Hi","html_url":"https://evil.example/"}"##.utf8))
        XCTAssertEqual(r.notes, "# Hi")
        XCTAssertEqual(r.page.absoluteString, "https://github.com/cioufong/vitrine/releases/tag/v0.4.2")
        XCTAssertEqual(try Release.parse(Data(#"{"tag_name":"v0.4.2","body":null}"#.utf8)).notes, "")
        XCTAssertThrowsError(try Release.parse(Data(#"{"tag_name":"runtime3d-0.1.2"}"#.utf8)))
        XCTAssertThrowsError(try Release.parse(Data(#"{"message":"API rate limit exceeded"}"#.utf8)))
    }

    func testDueOnceADay() {
        let now = Date()
        XCTAssertTrue(ReleaseCheck.isDue(last: nil, now: now))
        XCTAssertFalse(ReleaseCheck.isDue(last: now.addingTimeInterval(-23 * 3600), now: now))
        XCTAssertTrue(ReleaseCheck.isDue(last: now.addingTimeInterval(-24 * 3600), now: now))
        XCTAssertTrue(ReleaseCheck.isDue(last: now.addingTimeInterval(3600), now: now), "the clock was set back")
    }
}
