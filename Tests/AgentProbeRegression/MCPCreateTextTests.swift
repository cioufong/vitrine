import XCTest
@testable import vitrinectl
@testable import VitrineCore
@testable import VitrineVZ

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

    func testStatusTellsHowFarTheDesktopIs() throws {
        let script = try XCTUnwrap(GuestDesktop(seed: Data("  - path: /usr/local/sbin/vitrine-install-desktop\n".utf8)))
        let debian = try XCTUnwrap(GuestDesktop(seed: Data(#"packages: ["curl", "task-xfce-desktop"]"#.utf8)))
        func next(_ desktop: GuestDesktop?, _ state: GuestDesktop.State?, agent: Bool = true) -> String {
            MCPServer.nextStep("box", .running, agent: agent, desktop: desktop, state) ?? ""
        }
        for desktop in [script, debian] {
            for agent in [true, false] {
                XCTAssertTrue(next(desktop, .installing, agent: agent).hasPrefix("Still installing the desktop"))
                XCTAssertTrue(next(desktop, .stopped, agent: agent).contains("stopped"))
            }
            XCTAssertTrue(next(desktop, .done).hasPrefix("Set up, with the desktop"))
            // No answer: neither finished nor stopped.
            XCTAssertFalse(next(desktop, nil).contains("Set up"))
            XCTAssertFalse(next(desktop, nil).contains("stopped"))
            XCTAssertTrue(next(desktop, nil).contains("If it stays that way, look with screenshot"), "polling has an end")
            XCTAssertEqual(next(desktop, nil, agent: false), next(nil, nil, agent: false))
        }
        XCTAssertTrue(next(script, .stopped).contains("sudo vitrine-install-desktop"))
        XCTAssertTrue(next(script, .stopped).contains("/var/log/vitrine-install-desktop.log"))
        XCTAssertFalse(next(debian, .stopped).contains("vitrine-install-desktop"), "Debian doesn't have it")
        XCTAssertFalse(next(debian, .stopped).contains("delete"))
        // Headless, Windows and macOS.
        XCTAssertTrue(next(nil, nil).hasPrefix("Set up, with Vitrine's agent installed. Once it has booted, exec, screenshot"))
        XCTAssertTrue(next(nil, nil, agent: false).hasPrefix("The guest is booting and finishing setup"))
    }
}
