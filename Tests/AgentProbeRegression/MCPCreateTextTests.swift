import XCTest
@testable import vitrinectl
@testable import VitrineCore

/// What an agent reads about create_vm, for every system it offers.
final class MCPCreateTextTests: XCTestCase {
    func testToolNamesEverySystem() throws {
        let tool = try XCTUnwrap(MCPServer.tools.first { $0.name == "create_vm" })
        let os = try XCTUnwrap(tool.properties["os"] as? [String: Any])
        XCTAssertEqual(os["enum"] as? [String], ["debian-13", "ubuntu-26.04", "fedora-45", "windows-11", "macos"])
        for system in ["Debian 13", "Ubuntu 26.04", "Fedora 45", "Windows 11", "macOS"] {
            XCTAssertTrue(tool.description.contains(system), system)
            XCTAssertTrue(MCPServer.instructions.contains(system), system)
        }
        let desktop = try XCTUnwrap((tool.properties["desktop"] as? [String: Any])?["description"] as? String)
        XCTAssertFalse(desktop.contains("Debian"), desktop)
    }

    func testAnswerFitsTheSystem() {
        for kind in [VMCreationJob.Kind.debian, .ubuntu, .fedora] {
            var r = VMCreationJob.Request(name: "box", kind: kind)
            XCTAssertTrue(MCPServer.installNote(r).contains("Xfce"), kind.rawValue)
            r.desktop = false
            XCTAssertFalse(MCPServer.installNote(r).contains("Xfce"), kind.rawValue)
            if kind != .debian { XCTAssertFalse(MCPServer.installNote(r).contains("Debian")) }
        }
        XCTAssertTrue(MCPServer.installNote(.init(name: "box", kind: .windows)).contains("Windows 11"))
        XCTAssertTrue(MCPServer.installNote(.init(name: "box", kind: .macOS)).contains("macOS"))
    }
}
