import XCTest
@testable import VitrineApp
import VitrineCore

@MainActor
final class UpdateCheckerTests: XCTestCase {
    private var saved: (Bool, Date?, String?)!

    override func setUp() async throws {
        saved = (VitrinePreferences.checkForUpdates, VitrinePreferences.lastUpdateCheck, VitrinePreferences.skippedVersion)
        VitrinePreferences.checkForUpdates = true
        VitrinePreferences.lastUpdateCheck = nil
        VitrinePreferences.skippedVersion = nil
    }

    override func tearDown() async throws {
        (VitrinePreferences.checkForUpdates, VitrinePreferences.lastUpdateCheck, VitrinePreferences.skippedVersion) = saved
    }

    private final class Server { var tag = "v0.5.0"; var error: Error?; var requests = 0 }

    private func checker(_ s: Server, current: String? = "0.4.2") -> UpdateChecker {
        UpdateChecker(current: current.flatMap(ReleaseVersion.init)) {
            s.requests += 1
            if let e = s.error { throw e }
            return Data(#"{"tag_name":"\#(s.tag)","body":"notes"}"#.utf8)
        }
    }

    func testANewerVersionIsPointedOut() async {
        let c = checker(Server())
        await c.checkIfDue()
        XCTAssertEqual(c.banner?.version.description, "0.5.0")
        c.later()
        XCTAssertNil(c.banner)
    }

    func testTheSameOrAnOlderVersionIsNot() async {
        let s = Server()
        for tag in ["v0.4.2", "v0.4.1"] {
            s.tag = tag
            let c = checker(s)
            await c.check()
            XCTAssertEqual(c.state, .upToDate)
            XCTAssertNil(c.banner)
        }
    }

    func testAutomaticChecksRunOnceADayEvenAfterAFailure() async {
        let s = Server()
        s.error = URLError(.notConnectedToInternet)
        let c = checker(s)
        let now = Date()
        await c.checkIfDue(now: now)
        await c.checkIfDue(now: now.addingTimeInterval(3600))
        XCTAssertEqual(s.requests, 1)
        XCTAssertNil(c.banner)
        s.error = nil
        await c.checkIfDue(now: now.addingTimeInterval(25 * 3600))
        XCTAssertEqual(s.requests, 2)
        XCTAssertNotNil(c.banner)
    }

    func testTurnedOffOnlyTheMenuItemChecks() async {
        VitrinePreferences.checkForUpdates = false
        let s = Server()
        let c = checker(s)
        await c.checkIfDue()
        XCTAssertEqual(s.requests, 0)
        await c.check()
        XCTAssertEqual(s.requests, 1)
    }

    func testASkippedVersionShowsOnlyWhenAskedAndTheNextOneIsPointedOut() async throws {
        let s = Server()
        let c = checker(s)
        await c.check()
        c.skip(try XCTUnwrap(c.banner))
        XCTAssertNil(c.banner)
        await c.check()
        XCTAssertNil(c.banner)
        guard case .available = c.state else { return XCTFail("the window still shows it") }
        s.tag = "v0.5.1"
        await c.check()
        XCTAssertEqual(c.banner?.version.description, "0.5.1")
    }

    func testRunOutsideTheAppBundleNeverChecksByItself() async {
        let s = Server()
        await checker(s, current: nil).checkIfDue()
        XCTAssertEqual(s.requests, 0)
    }

    func testOnlyACaskInstalledCopyGetsTheBrewCommand() throws {
        let prefix = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-brew-\(UUID())")
        defer { try? FileManager.default.removeItem(at: prefix) }
        let app = URL(fileURLWithPath: "/Applications/Vitrine.app")
        XCTAssertNil(UpdateChecker.homebrewCommand(app: app, prefix: prefix.path))
        try FileManager.default.createDirectory(at: prefix.appendingPathComponent("Caskroom/vitrine"), withIntermediateDirectories: true)
        XCTAssertEqual(UpdateChecker.homebrewCommand(app: app, prefix: prefix.path), "brew upgrade --cask vitrine")
        XCTAssertNil(UpdateChecker.homebrewCommand(app: URL(fileURLWithPath: "/tmp/Vitrine.app"), prefix: prefix.path))
    }

    func testReleaseNotesLoseTheirMarkdownMarks() {
        let text = String(ReleaseNotes.styled("**Update:** now\r\n\n### Fixed\n- `x` and [docs](https://example.com)\n   - Or #4 * 2\n#nospace").characters)
        XCTAssertEqual(text, "Update: now\n\nFixed\n•  x and docs\n   •  Or #4 * 2\n#nospace")
    }
}
