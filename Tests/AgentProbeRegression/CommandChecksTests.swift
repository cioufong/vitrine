import XCTest
@testable import VitrineCore
@testable import vitrinectl

final class CommandChecksTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("cli-checks-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    private func command(_ words: String...) throws -> String { try ExecRequest(words[...]).command }

    func testExecPassesTheGuestCommandThrough() throws {
        XCTAssertEqual(try command("dev", "ls", "-la", "--color"), "ls -la --color")
        XCTAssertEqual(try command("dev", "--", "ls", "--help"), "ls --help")
        XCTAssertEqual(try command("dev", "app", "--gui", "--console", "--force", "x"), "app --gui --console --force x")
        XCTAssertEqual(try command("dev", "--", "git", "log", "--", "file"), "git log -- file")
        XCTAssertEqual(try command("dev", "uname -a"), "uname -a")
        XCTAssertEqual(try ExecRequest(["dev", "ls"]).vm, "dev")
        for words in [[], ["dev"], ["dev", "--"], ["--gui", "dev", "ls"]] {
            XCTAssertThrowsError(try ExecRequest(words[...]), "\(words)")
        }
    }

    func testDeleteAcceptsOnlyVMs() throws {
        let vm = try VMBundle.create(at: root.appendingPathComponent("ok.vitrinevm"), config: VMConfig(name: "ok"))
        XCTAssertNoThrow(try checkDeletable(vm))
        // A config that can't be read is a damaged VM, which has to stay deletable.
        try Data("{".utf8).write(to: vm.configURL)
        XCTAssertNoThrow(try checkDeletable(vm))

        let folder = root.appendingPathComponent("Documents"), empty = root.appendingPathComponent("empty.vitrinevm")
        for f in [folder, empty] { try fm.createDirectory(at: f, withIntermediateDirectories: true) }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("config.json"))
        let link = root.appendingPathComponent("link.vitrinevm")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        let file = root.appendingPathComponent("file.vitrinevm")
        try Data().write(to: file)
        for url in [folder, empty, link, file, root!, root.appendingPathComponent("missing.vitrinevm")] {
            XCTAssertThrowsError(try checkDeletable(VMBundle(url: url)), url.lastPathComponent)
        }
    }

    /// A creation interrupted before its config was written is only reachable by name.
    func testDeleteAcceptsAHalfCreatedVMInTheLibrary() throws {
        let saved = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", root.path, 1)
        defer { if let saved { setenv("VITRINE_HOME", saved, 1) } else { unsetenv("VITRINE_HOME") } }
        let half = VMLibrary.bundleURL(named: "half")
        try fm.createDirectory(at: half, withIntermediateDirectories: true)
        XCTAssertNoThrow(try checkDeletable(try VMLibrary.find("half")))
    }

    /// What `pull` got through the agent takes the place of a file, as with scp, but never of a folder.
    func testPulledItemTakesItsPlace() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let item = folder.appendingPathComponent("item"), local = folder.appendingPathComponent("local")
        try Data("new".utf8).write(to: item)
        try Data("old".utf8).write(to: local)
        try AgentRoute.place(item, at: local)
        XCTAssertEqual(try Data(contentsOf: local), Data("new".utf8))
        try fm.createDirectory(at: item, withIntermediateDirectories: true)
        XCTAssertThrowsError(try AgentRoute.place(item, at: local))
        XCTAssertEqual(try Data(contentsOf: local), Data("new".utf8))
        try AgentRoute.place(item, at: folder.appendingPathComponent("copy"))
        XCTAssertFalse(fm.fileExists(atPath: item.path))
    }

    func testAFailedCommandNeverEndsAsSuccess() {
        XCTAssertEqual([0, 7, 255, 256, -1, 0xC000_0005, 0x1_0000].map(AgentRoute.exitStatus), [0, 7, 255, 1, 255, 5, 1])
    }

    func testOnlyAVMBehindAGatewayGoesThroughTheAgentAlone() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vitrinevm")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var c = VMConfig(name: "x", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        c.disks = [.init(path: "disk.img")]
        for (mode, applies) in [(VMConfig.NetworkConfig.Mode.nat, false), (.none, false), (.gateway, true)] {
            c.network.mode = mode
            c.network.gateway = mode == .gateway ? .init(route: .offline) : nil
            try JSONEncoder().encode(c).write(to: folder.appendingPathComponent("config.json"))
            XCTAssertEqual(try AgentRoute.applies(to: VMBundle(url: folder)), applies)
        }
    }
}
