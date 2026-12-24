import XCTest
@testable import VitrineCore
@testable import vitrinectl

/// An agent can make and delete sandboxes, and has no tool to open one up.
final class MCPSandboxTests: XCTestCase {
    private var home: URL!
    private var before: String?

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-sandbox-\(UUID())")
        before = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", home.path, 1)
        guard VMLibrary.root.path.hasPrefix(home.path) else { throw XCTSkip("the library doesn't follow VITRINE_HOME") }
        try FileManager.default.createDirectory(at: VMLibrary.root, withIntermediateDirectories: true)
        var c = VMConfig(name: "base", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        c.disks = [.init(path: "disk.img")]
        c.shares = [.init(hostPath: "/tmp", name: "tmp")]
        let vm = try VMBundle.create(at: VMLibrary.bundleURL(named: "base"), config: c)
        try Data("disk".utf8).write(to: vm.resolve("disk.img"))
    }

    override func tearDownWithError() throws {
        if let before { setenv("VITRINE_HOME", before, 1) } else { unsetenv("VITRINE_HOME") }
        try? FileManager.default.removeItem(at: home)
    }

    @discardableResult
    private func call(_ tool: String, _ values: [String: Any]) throws -> String {
        let found = try XCTUnwrap(MCPServer.tools.first { $0.name == tool })
        return try found.run(.init(values: values)).compactMap { $0["text"] as? String }.joined()
    }

    private func config(_ name: String) throws -> VMConfig { try VMLibrary.findByName(name).loadConfig() }

    func testMakingAndDeletingOne() throws {
        try call("create_sandbox", ["name": "base", "new_name": "box", "disposable": true])
        let box = try config("box")
        XCTAssertTrue(box.features.isolated && box.features.sandbox && box.features.disposable)
        XCTAssertEqual(box.network.gateway?.route, .offline)
        XCTAssertEqual(try config("base").shares.count, 1, "the VM stays as it was")

        try call("create_sandbox", ["name": "base", "new_name": "web", "sites": ["Example.com", "*.example.org"]])
        XCTAssertEqual(try config("web").network.gateway, .init(route: .allowlist, allow: ["example.com", "*.example.org"]))

        for sites in [["http://example.com"], ["1.2.3.4"], "example.com", [1]] as [Any] {
            XCTAssertThrowsError(try call("create_sandbox", ["name": "base", "new_name": "bad", "sites": sites]), "\(sites)")
        }
        XCTAssertThrowsError(try call("create_sandbox", ["name": "box", "new_name": "bad", "sites": ["example.com"]]))
        XCTAssertThrowsError(try call("create_sandbox", ["name": "base", "new_name": "box"]))
        XCTAssertThrowsError(try config("bad"))

        XCTAssertThrowsError(try call("delete_sandbox", ["name": "base"]))
        XCTAssertNoThrow(try config("base"))
        try call("delete_sandbox", ["name": "box"])
        XCTAssertThrowsError(try config("box"))
        // Once the user has opened it, it is theirs.
        try VMLibrary.findByName("web").updateConfig { $0.features.isolated = false }
        XCTAssertThrowsError(try call("delete_sandbox", ["name": "web"]))
        XCTAssertNoThrow(try config("web"))
    }

    func testAnOldSnapshotDoesNotOpenAVM() throws {
        let vm = try VMLibrary.findByName("base")
        try call("create_snapshot", ["name": "base", "snapshot": "open"])
        try vm.updateConfig { $0.features.isolated = true }
        XCTAssertThrowsError(try call("restore_snapshot", ["name": "base", "snapshot": "open"]))
        XCTAssertTrue(try config("base").features.isolated)
        try call("create_snapshot", ["name": "base", "snapshot": "closed"])
        try call("restore_snapshot", ["name": "base", "snapshot": "closed"])
        try vm.updateConfig { $0.features.isolated = false }
        try call("restore_snapshot", ["name": "base", "snapshot": "open"])
    }

    func testNoToolSetsIsolationOrNetwork() {
        for tool in MCPServer.tools where tool.name != "create_sandbox" {
            for word in ["isolated", "network", "sites", "share"] { XCTAssertNil(tool.properties[word], tool.name) }
        }
    }
}
