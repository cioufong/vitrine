import XCTest
@testable import VitrineApp
@testable import VitrineVZ

final class NewVMSettingsTests: XCTestCase {
    func testFollowsEveryChoice() {
        var settings = NewVMSettings()
        let ids: [String] = CloudImageInstaller.all.map(\.id)
        var shown: [String] = []
        for id in ids + ids.reversed() {
            settings.suggest(name: id.capitalized, memoryGB: 4, diskGB: 32)
            shown.append(settings.name.value)
            XCTAssertEqual(settings.memoryGB.value, 4)
            XCTAssertEqual(settings.diskGB.value, 32)
        }
        let expected: [String] = ["Debian-13", "Ubuntu-26.04", "Fedora-45"]
        XCTAssertEqual(shown, expected + expected.reversed())
        // A macOS VM with a Linux VM's 32 GB would be too small.
        settings.suggestMacOS()
        XCTAssertEqual(settings, NewVMSettings())
    }

    func testKeepsWhatTheUserSet() {
        var settings = NewVMSettings()
        settings.suggest(name: "Debian-13", memoryGB: 4, diskGB: 32)
        settings.name.value = "work"
        settings.diskGB.value = 100
        settings.suggestMacOS()
        XCTAssertEqual(settings.name.value, "work")
        XCTAssertEqual(settings.diskGB.value, 100)
        XCTAssertEqual(settings.memoryGB.value, 8, "not touched, so it follows")
    }

    func testKeepsATypedNameThatAnotherChoiceSuggests() {
        var settings = NewVMSettings()
        settings.name.value = "Ubuntu-26.04"
        settings.suggest(name: "Ubuntu-26.04", memoryGB: 4, diskGB: 32)
        settings.suggest(name: "Fedora-45", memoryGB: 4, diskGB: 32)
        XCTAssertEqual(settings.name.value, "Ubuntu-26.04")
    }

    func testAnEmptyNameIsNoName() {
        var settings = NewVMSettings()
        settings.name.value = ""
        settings.suggest(name: "Fedora-45", memoryGB: 4, diskGB: 32)
        XCTAssertEqual(settings.name.value, "Fedora-45")
    }
}
