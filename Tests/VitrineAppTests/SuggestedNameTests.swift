import XCTest
@testable import VitrineApp
@testable import VitrineVZ

final class SuggestedNameTests: XCTestCase {
    func testFollowsEveryChoice() {
        var name = SuggestedName("macOS")
        let ids: [String] = CloudImageInstaller.all.map(\.id)
        var shown: [String] = []
        for id in ids + ids.reversed() {
            name.suggest(id.capitalized)
            shown.append(name.text)
        }
        let expected: [String] = ["Debian-13", "Ubuntu-26.04", "Fedora-45"]
        XCTAssertEqual(shown, expected + expected.reversed())
        name.suggest("macOS")
        XCTAssertEqual(name.text, "macOS")
    }

    func testKeepsWhatTheUserTyped() {
        var name = SuggestedName("macOS")
        name.suggest("Debian-13")
        name.text = "work"
        name.suggest("Fedora-45")
        XCTAssertEqual(name.text, "work")

        // Also when it is what another choice would suggest.
        name.text = "Ubuntu-26.04"
        name.suggest("Ubuntu-26.04")
        name.suggest("Fedora-45")
        XCTAssertEqual(name.text, "Ubuntu-26.04")
    }

    func testAnEmptyNameIsNoName() {
        var name = SuggestedName("macOS")
        name.text = ""
        name.suggest("Fedora-45")
        XCTAssertEqual(name.text, "Fedora-45")
    }
}
