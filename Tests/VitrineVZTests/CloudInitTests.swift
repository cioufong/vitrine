import XCTest
@testable import VitrineVZ
@testable import VitrineCore

final class CloudInitTests: XCTestCase {
    /// What cloud-init reads: the user-data parsed with PyYAML.
    private func parse(_ yaml: String) throws -> [String: Any] {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ud-\(UUID().uuidString).yaml")
        try yaml.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", "import json, sys, yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1], encoding='utf-8'))))", tmp.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw XCTSkip("python3 + PyYAML not available") }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func user(_ parsed: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap((parsed["users"] as? [[String: Any]])?.first)
    }

    private func files(_ parsed: [String: Any]) -> [String: String] {
        var contents: [String: String] = [:]
        for file in parsed["write_files"] as? [[String: Any]] ?? [] {
            contents[file["path"] as? String ?? ""] = file["content"] as? String
        }
        return contents
    }

    private func options(_ distro: CloudImageInstaller.Distro) -> CloudImageInstaller.Options {
        var o = CloudImageInstaller.Options(name: "My VM", fullName: "Test User", username: "tester", password: "x")
        o.distro = distro
        return o
    }

    private static let selfInstalling = [CloudImageInstaller.ubuntu2604, CloudImageInstaller.fedora45]

    func testDistributionsOffered() {
        XCTAssertEqual(CloudImageInstaller.all.map(\.id), ["debian-13", "ubuntu-26.04", "fedora-45"])
        for distro in CloudImageInstaller.all {
            XCTAssertEqual(distro.checksums.scheme, "https")
            XCTAssertEqual(distro.checksums.deletingLastPathComponent(), distro.url.deletingLastPathComponent())
        }
    }

    func testAdministratorGroupIsTheDistributions() throws {
        let ubuntu = try user(parse(CloudImageInstaller.userData(options(CloudImageInstaller.ubuntu2604), hostname: "h")))
        XCTAssertEqual(ubuntu["groups"] as? [String], ["sudo", "adm", "audio", "video", "input"])
        let fedora = try user(parse(CloudImageInstaller.userData(options(CloudImageInstaller.fedora45), hostname: "h")))
        XCTAssertEqual(fedora["groups"] as? [String], ["wheel", "adm", "audio", "video", "input"])
    }

    /// Without a mirror the account, SSH and the shared folders must still work, so the desktop comes
    /// last, from a script that can be run again, and a note says so until it is there.
    func testDesktopIsInstalledByAScriptThatCanRunAgain() throws {
        for distro in Self.selfInstalling {
            let parsed = try parse(CloudImageInstaller.userData(options(distro), hostname: "h"))
            XCTAssertEqual(parsed["packages"] as? [String], ["openssh-server", "curl", "ca-certificates"], distro.id)
            let runcmd = try XCTUnwrap(parsed["runcmd"] as? [String])
            XCTAssertTrue(runcmd.last?.hasPrefix(CloudImageInstaller.desktopInstaller + " ||") ?? false, distro.id)
            XCTAssertTrue(runcmd.joined().contains("autologin-user=tester"), distro.id)
            XCTAssertTrue(runcmd.joined().contains("virtiofs"), distro.id)

            let files = files(parsed)
            let script = try XCTUnwrap(files[CloudImageInstaller.desktopInstaller])
            for package in distro.desktopPackages { XCTAssertTrue(script.contains(package), package) }
            let notes = files.keys.filter { $0 != CloudImageInstaller.desktopInstaller }
            XCTAssertEqual(notes.count, 2, distro.id)
            let lines = script.components(separatedBy: "\n")
            let install = try XCTUnwrap(lines.firstIndex { $0.contains("install $packages") })
            let done = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("rm -f ") })
            let start = try XCTUnwrap(lines.firstIndex { $0.contains("restart lightdm") })
            XCTAssertLessThan(install, done)
            XCTAssertLessThan(done, start)
            for note in notes {
                XCTAssertTrue(lines[done].contains(note), "the note goes once the desktop is there")
                XCTAssertTrue(files[note]?.contains("sudo vitrine-install-desktop") ?? false, note)
            }
            XCTAssertEqual(try shellSyntax(script), "", distro.id)
            for command in runcmd { XCTAssertEqual(try shellSyntax(command), "", command) }
        }
    }

    /// The packages the power went off in the middle of have to be installed again before the rest: dpkg
    /// can't configure them, and rpm believes they are complete.
    func testScriptRepairsAnInstallThatWasCutShort() throws {
        let repairs = [
            (CloudImageInstaller.ubuntu2604, "apt --fix-broken --reinstall install $broken"),
            (CloudImageInstaller.fedora45, "dnf -y reinstall --skip-unavailable $recent"),
        ]
        for (distro, repair) in repairs {
            let parsed = try parse(CloudImageInstaller.userData(options(distro), hostname: "h"))
            let script = try XCTUnwrap(files(parsed)[CloudImageInstaller.desktopInstaller])
            let lines = script.components(separatedBy: "\n")
            let reinstall = try XCTUnwrap(lines.firstIndex { $0.hasSuffix(repair) }, distro.id)
            let install = try XCTUnwrap(lines.firstIndex { $0.contains("install $packages") }, distro.id)
            XCTAssertLessThan(reinstall, install, distro.id)
        }
    }

    /// Vitrine stops a VM with its power button; Xfce would only ask what to do.
    func testPowerButtonShutsTheDesktopDown() throws {
        for distro in Self.selfInstalling {
            let runcmd = try XCTUnwrap(parse(CloudImageInstaller.userData(options(distro), hostname: "h"))["runcmd"] as? [String])
            let command = try XCTUnwrap(runcmd.first { $0.contains("xfce4-power-manager.xml") }, distro.id)
            XCTAssertTrue(command.contains(#"<property name="power-button-action" type="uint" value="4"/>"#), command)
            XCTAssertTrue(command.hasSuffix("chown -R tester: /home/tester/.config"), command)
        }
    }

    private func shellSyntax(_ script: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-n", "-c", script]
        let err = Pipe(); p.standardError = err
        try p.run()
        let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return text
    }

    func testRetinaDisplayDoublesTheDesktop() throws {
        for distro in CloudImageInstaller.all {
            var o = options(distro)
            XCTAssertFalse(CloudImageInstaller.userData(o, hostname: "h").contains("WindowScalingFactor"), distro.id)
            o.display.pixelsPerInch = 254
            let runcmd = try XCTUnwrap(parse(CloudImageInstaller.userData(o, hostname: "h"))["runcmd"] as? [String])
            let command = try XCTUnwrap(runcmd.first { $0.contains("WindowScalingFactor") }, distro.id)
            // 192 on top of the 2× scaling makes the text four times as large.
            let dpi = distro.id == "debian-13" ? 192 : 96
            XCTAssertTrue(command.contains("name=\"DPI\" type=\"int\" value=\"\(dpi)\""), command)
        }
    }

    func testHeadlessHasNoDesktop() throws {
        for distro in Self.selfInstalling {
            var o = options(distro)
            o.desktop = false
            let parsed = try parse(CloudImageInstaller.userData(o, hostname: "h"))
            XCTAssertNil(parsed["write_files"], distro.id)
            let runcmd = try XCTUnwrap(parsed["runcmd"] as? [String])
            XCTAssertEqual(runcmd.count, 1)
            XCTAssertTrue(runcmd[0].contains("virtiofs"), distro.id)
        }
    }

    func testFullNameAndPasswordArriveUnchanged() throws {
        let fullName = #"王小明 "Q" O'Neil $HOME `id` \n \\ {a: b} # %s"#
        let password = #"密碼 "q" 'p' $HOME `id` \n \\ #1"#
        for distro in CloudImageInstaller.all {
            var o = options(distro)
            o.fullName = fullName
            o.password = password
            let user = try user(parse(CloudImageInstaller.userData(o, hostname: "h")))
            XCTAssertEqual(user["gecos"] as? String, fullName, distro.id)
            let hash = try XCTUnwrap(user["passwd"] as? String)
            let salt = hash.components(separatedBy: "$")[2]
            XCTAssertEqual(hash, PasswordHash.sha512Crypt(password, salt: salt), distro.id)
        }
    }

    /// useradd refuses these on the first boot, which would leave a VM nobody can log in to.
    func testRefusesAccountsLinuxCannotHave() {
        var o = options(CloudImageInstaller.ubuntu2604)
        for name in ["tester", "john.doe", "_x-1", "Leo"] {
            o.username = name
            XCTAssertNoThrow(try CloudImageInstaller.validateAccount(o), name)
        }
        for name in ["", "root", "王小明", "a b", "a'b", "a\"b", "$HOME", "a\\b", "-x", "1a", "a:b", "a\n", String(repeating: "a", count: 33)] {
            o.username = name
            XCTAssertThrowsError(try CloudImageInstaller.validateAccount(o), name)
        }
        o.username = "tester"
        o.fullName = #"王小明 "Q" O'Neil $HOME \n, Ltd."#
        XCTAssertNoThrow(try CloudImageInstaller.validateAccount(o))
        for name in ["a:b", "a\nb", "a\0b"] {
            o.fullName = name
            XCTAssertThrowsError(try CloudImageInstaller.validateAccount(o), name)
        }
    }

    /// Parses the generated user-data with PyYAML (if available) and checks the important keys.
    func testUserDataIsValidYAMLWithExpectedContent() throws {
        var o = CloudImageInstaller.Options(name: "My VM", fullName: "Test \"Quote\" User", username: "tester",
                                            password: "p@ss: 'word' #1")
        o.display = VMConfig.DisplayConfig(widthPixels: 3024, heightPixels: 1964, pixelsPerInch: 254)
        let yaml = CloudImageInstaller.userData(o, hostname: GuestNetwork.hostname(forVMName: o.name))
        XCTAssertTrue(yaml.hasPrefix("#cloud-config\n"))

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ud-\(UUID().uuidString).yaml")
        try yaml.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let script = """
        import json, sys, yaml
        d = yaml.safe_load(open(sys.argv[1]))
        print(json.dumps({"user": d["users"][0]["name"], "gecos": d["users"][0]["gecos"],
                          "pw": d["users"][0]["passwd"], "plain": d["users"][0].get("plain_text_passwd"), "host": d["hostname"],
                          "pk": d["packages"], "runcmd": d["runcmd"]}))
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", script, tmp.path]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw XCTSkip("python3 + PyYAML not available") }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(parsed["user"] as? String, "tester")
        XCTAssertEqual(parsed["gecos"] as? String, "Test \"Quote\" User")
        let hash = try XCTUnwrap(parsed["pw"] as? String)
        XCTAssertTrue(hash.hasPrefix("$6$"), "the seed carries a SHA-512 crypt hash, not the password")
        XCTAssertFalse(yaml.contains("p@ss"))
        XCTAssertTrue(parsed["plain"] is NSNull)
        XCTAssertEqual(parsed["host"] as? String, "my-vm")
        XCTAssertTrue((parsed["pk"] as? [String] ?? []).contains("spice-vdagent"))
        let runcmd = (parsed["runcmd"] as? [String] ?? []).joined(separator: "\n")
        XCTAssertTrue(runcmd.contains("autologin-user=tester"))
        XCTAssertTrue(runcmd.contains("WindowScalingFactor"), "Retina hosts get a 2x Xfce")
        XCTAssertTrue(runcmd.contains("virtiofs"))
        let lines = parsed["runcmd"] as? [String] ?? []
        let userRestart = try XCTUnwrap(lines.firstIndex { $0.contains("try-restart user@$(id -u tester)") })
        let lightdm = try XCTUnwrap(lines.firstIndex { $0.contains("restart lightdm") })
        XCTAssertLessThan(userRestart, lightdm, "the session bus must exist before the desktop session starts")
    }
}
