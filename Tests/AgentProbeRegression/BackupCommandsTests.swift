import XCTest
@testable import VitrineCore
@testable import vitrinectl
import VitrineVZ

final class BackupCommandsTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default
    private var savedHome: String?

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("backup-commands-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", root.path, 1)
    }

    override func tearDownWithError() throws {
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        try? fm.removeItem(at: root)
    }

    func testOptions() {
        func refusal(_ words: String..., isImport: Bool = true) -> String? { backupOptionRefusal(Args(words[...]), import: isImport) }
        XCTAssertNil(refusal("f", "--name", "x", "--password-stdin"))
        XCTAssertNil(refusal("vm", "f", "--password-stdin", isImport: false))
        XCTAssertNil(backupOptionRefusal(Args(["f"]), import: true))
        for isImport in [true, false] {
            for words in [["--password", "secret"], ["--password=secret", "x"], ["--cpus", "2", "--password", "secret"]] {
                let text = backupOptionRefusal(Args((["f"] + words)[...]), import: isImport)
                XCTAssertTrue(text?.contains("shell") == true && text?.contains("--password-stdin") == true, "\(words)")
                XCTAssertFalse(text?.contains("secret") == true, "\(words)")
            }
            for option in ["cpus", "memory", "os", "arch", "user"] {
                XCTAssertTrue(refusal("f", "--\(option)", "secret", isImport: isImport)?.contains("--\(option)") == true)
            }
            XCTAssertTrue(refusal("f", "--dry-run", isImport: isImport)?.contains("--dry-run") == true)
            // Would otherwise be passed over, and the backup have no password.
            XCTAssertEqual(refusal("f", "--password-stdin=secret", "x", isImport: isImport), "write --password-stdin without \"=\"")
        }
        XCTAssertNotNil(refusal("vm", "f", "--name", "x", isImport: false))
    }

    /// As the last word there is no value after it, which for the other commands is an error at once.
    func testTrailingOptions() {
        for words in [["f", "--password"], ["f", "--password=secret"]] {
            for isImport in [true, false] {
                let text = backupOptionRefusal(Args(words[...], keepsTrailing: true), import: isImport)
                XCTAssertTrue(text?.contains("the shell keeps it in its history") == true, "\(words): \(text ?? "nil")")
                XCTAssertFalse(text?.contains("secret") == true)
            }
        }
        XCTAssertEqual(Args(["f", "--name"], keepsTrailing: true).withoutValue, "name")
        XCTAssertNil(Args(["f", "--name", "x"], keepsTrailing: true).withoutValue)
        XCTAssertEqual(backupOptionRefusal(Args(["f", "--cpus"], keepsTrailing: true), import: true)?.contains("--cpus"), true)
    }

    func testOptionThatTookTheBackup() throws {
        let renamed = try backup("renamed.bak", password: nil).path
        for file in ["f.vitrinebackup", renamed] {
            for option in ["--password", "--password=secret"] {
                let text = refusalOfTakenBackup(Args([option, file]))
                XCTAssertTrue(text?.contains("the shell keeps it in its history") == true, "\(option) \(file): \(text ?? "nil")")
                XCTAssertFalse(text?.contains("secret") == true)
            }
        }
        XCTAssertNil(refusalOfTakenBackup(Args(["--password", "secret"])))
        XCTAssertNil(refusalOfTakenBackup(Args(["--name", "f.vitrinebackup"])))
    }

    func testRefusalsFitTheOption() {
        func refusal(_ words: String...) -> String? { backupOptionRefusal(Args(words[...]), import: true) }
        XCTAssertTrue(refusal("f", "--memory", "4G")?.contains("keeps the settings") == true)
        XCTAssertTrue(refusal("f", "--dry-run")?.contains("plan") == true)
        XCTAssertFalse(refusal("f", "--dry-run")?.contains("settings") == true)
        for flag in ["--force", "--gui"] { XCTAssertEqual(refusal("f", flag), "import has no option \(flag)") }
    }

    /// Later signals end the process again.
    func testStoppableRestoresSignals() {
        func isDefault(_ number: Int32) -> Bool {
            var action = sigaction()
            sigaction(number, nil, &action)
            return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_DFL, to: Int.self)
        }
        stoppable(leaves: "") { _ in for number in [SIGINT, SIGTERM] { XCTAssertFalse(isDefault(number)) } }
        for number in [SIGINT, SIGTERM] { XCTAssertTrue(isDefault(number)) }
    }

    func testDestination() throws {
        let here = URL(fileURLWithPath: fm.currentDirectoryPath).standardizedFileURL.path
        func check(_ path: String, _ expected: String, added: Bool) throws {
            let (url, addedExtension) = try backupDestination(path)
            XCTAssertEqual(url.path, expected)
            XCTAssertEqual(addedExtension, added, path)
        }
        try check("a.vitrinebackup", here + "/a.vitrinebackup", added: false)
        try check("/x/../y/a.VitrineBackup", "/y/a.VitrineBackup", added: false)
        try check("~/a", NSHomeDirectory() + "/a.vitrinebackup", added: true)
        try check("/x/a.img", "/x/a.img.vitrinebackup", added: true)
        XCTAssertThrowsError(try backupDestination(root.path))
        XCTAssertThrowsError(try backupDestination("/missing/"))
    }

    func testFreeName() throws {
        func take(_ name: String) throws { try fm.createDirectory(at: VMLibrary.bundleURL(named: name), withIntermediateDirectories: true) }
        XCTAssertEqual(VMImportName.unused(like: "My VM"), "My-VM")
        try take("My-VM")
        XCTAssertEqual(VMImportName.unused(like: "My VM"), "My-VM-2")
        try take("My-VM-2")
        XCTAssertEqual(VMImportName.unused(like: "My VM"), "My-VM-3")
        let long = String(repeating: "a", count: 64)
        try take(long)
        XCTAssertEqual(VMImportName.unused(like: long), String(repeating: "a", count: 62) + "-2")
        XCTAssertEqual(VMImportName.unused(like: "../../\u{1B}[2J"), "2J")
    }

    private func backup(_ name: String, password: String?) throws -> URL {
        let vm = root.appendingPathComponent("source.vitrinevm")
        if !fm.fileExists(atPath: vm.path) {
            var config = VMConfig(name: "source", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
            config.disks = [.init(path: "disk.img")]
            try VMBundle.create(at: vm, config: config) { bundle, _ in try Data("disk".utf8).write(to: bundle.resolve("disk.img")) }
        }
        let url = root.appendingPathComponent(name)
        try VMBackup.export(VMBundle(url: vm), to: url, password: password, vitrineVersion: "", library: root)
        return url
    }

    func testKnowsBackups() throws {
        XCTAssertTrue(ImportSource.isBackup(URL(fileURLWithPath: "/missing/a.VitrineBackup")))
        XCTAssertTrue(ImportSource.isBackup(try backup("open", password: nil)))
        XCTAssertTrue(ImportSource.isBackup(try backup("locked.bak", password: "long enough")))
        // The other importers get everything they got before.
        for name in ["a.img", "a.ova", "a.utm"] { XCTAssertFalse(ImportSource.isBackup(try backup(name, password: nil)), name) }
        for (name, contents) in [("raw", Data(count: 4096)), ("qcow", Data("QFI\u{FB}".utf8)), ("empty", Data()), ("other", Data("pbze".utf8) + Data(count: 100))] {
            let url = root.appendingPathComponent(name)
            try contents.write(to: url)
            XCTAssertFalse(ImportSource.isBackup(url), name)
        }
        XCTAssertFalse(ImportSource.isBackup(root))
        XCTAssertFalse(ImportSource.isBackup(URL(fileURLWithPath: "/missing/disk")))
    }

    func testNotes() {
        func check(_ note: VMBackup.Note, _ words: String...) {
            let text = text(of: note, vm: "work")
            for word in words { XCTAssertTrue(text.contains(word), "\(word): \(text)") }
            XCTAssertFalse(text.contains("Optional") || text.contains("PortForward"), text)
        }
        check(.newIdentity, "original", "can't be read", "MAC")
        check(.sharesLeftOut(["a", "b"]), "a, b", "share add work")
        check(.externalFilesLeftOut(["/x.iso"]), "/x.iso", "disk add work <image> [--ro]", "usb attach work <image> --ro")
        check(.networkReplaced(.network, name: "lab", by: .none), "\"lab\"", "no network now", "set work --network")
        check(.networkReplaced(.bridged, name: "en0", by: .nat), "bridged to en0", "NAT", "set work --network")
        check(.portForwardsKept([.init(hostPort: 8080, guestPort: 80)]), "tcp 127.0.0.1:8080 → guest 80", "port remove work")
        check(.portForwardsLeftOut([.init(proto: .udp, hostAddress: "0.0.0.0", hostPort: 53, guestPort: 54)]), "udp 0.0.0.0:53 → guest 54", "port add work")
        check(.turnedOff([.microphone, .startWithVitrine, .connectNewUSBDevices]), "microphone", "Start when Vitrine opens", "When a USB device is connected", "Vitrine")
        check(.turnedOff([.gdbPort]), "GDB", "vitrinectl set work --gdb <PORT>")
        check(.cpusReduced(from: 64, to: 8), "64 to 8")
        check(.memoryReduced(fromMiB: 9000, toMiB: 8000), "9000 MiB to 8000 MiB")
        check(.notProtected, "isn't protected")
    }

    func testUnprotectedWarning() throws {
        var config = VMConfig(name: "vm", guestOS: .linux)
        config.disks = [.init(path: "disk.img")]
        let bundle = try VMBundle.create(at: root.appendingPathComponent("vm.vitrinevm"), config: config)
        for word in ["password of the guest", "shared folders", "outside"] { XCTAssertFalse(unprotectedWarning(config, of: bundle).contains(word), word) }
        try GuestCredentialStore.setPassword("secret-1", in: bundle)
        config.shares = [.init(hostPath: "/x", name: "x")]
        config.installMedia = "~/x.iso"
        let text = unprotectedWarning(config, of: bundle)
        for word in ["password of the guest", "shared folders", "outside"] { XCTAssertTrue(text.contains(word), word) }
        XCTAssertFalse(text.contains("secret-1"))
    }

    func testControlCharacters() { XCTAssertEqual(withoutControls("a\u{1B}[2J\r\n\u{202E}b é"), "a[2Jb é") }

    /// A backup holds passwords, and restoring one makes a VM of a stranger's settings: neither is for AI agents.
    func testNoBackupTool() {
        for tool in MCPServer.tools {
            for word in ["export", "import", "backup"] { XCTAssertFalse(tool.name.contains(word), tool.name) }
            XCTAssertFalse(tool.description.contains("vitrinebackup"), tool.name)
        }
        // The only tool that runs vitrinectl's own commands.
        XCTAssertEqual(MCPServer.tools.map(\.name).filter { $0.contains("create") }, ["create_vm", "create_status", "create_sandbox", "create_snapshot"])
        for kind in VMCreationJob.Kind.allCases {
            var request = VMCreationJob.Request(name: "vm", kind: kind)
            request.image = "/x/a.vitrinebackup"
            let words = try? VMCreationJob.arguments(for: request, windowsISO: URL(fileURLWithPath: "/x/a.vitrinebackup"))
            XCTAssertTrue(["create", "create-linux", "create-windows"].contains(words?.first), "\(kind): \(words ?? [])")
        }
    }
}
