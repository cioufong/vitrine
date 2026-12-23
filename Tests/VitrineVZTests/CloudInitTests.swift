import XCTest
@testable import VitrineVZ
@testable import VitrineCore

final class CloudInitTests: XCTestCase {
    /// What cloud-init reads: the user-data parsed with PyYAML. Skips only without PyYAML; YAML it can't
    /// read is a failure.
    private func parse(_ yaml: String) throws -> [String: Any] {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ud-\(UUID().uuidString).yaml")
        try yaml.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let script = """
        import json, sys
        try:
            import yaml
        except ImportError:
            sys.exit(77)
        print(json.dumps(yaml.safe_load(open(sys.argv[1], encoding="utf-8"))))
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = ["python3", "-c", script, tmp.path]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let problem = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // 127: env found no python3.
        if p.terminationStatus == 77 || p.terminationStatus == 127 { throw XCTSkip("python3 + PyYAML not available") }
        guard p.terminationStatus == 0 else { throw UnreadableYAML(description: problem) }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private struct UnreadableYAML: Error, CustomStringConvertible { let description: String }

    func testBrokenYAMLIsAFailureAndNotASkip() throws {
        _ = try parse("a: 1") // skips without PyYAML
        XCTAssertThrowsError(try parse("a: [1")) { XCTAssertTrue($0 is UnreadableYAML, "\($0)") }
    }

    private func user(_ parsed: [String: Any]) throws -> [String: Any] {
        try XCTUnwrap((parsed["users"] as? [[String: Any]])?.first)
    }

    private func files(_ parsed: [String: Any]) -> [String: String] {
        var contents: [String: String] = [:]
        for file in parsed["write_files"] as? [[String: Any]] ?? [] {
            guard let path = file["path"] as? String else { continue }
            contents[path] = file["content"] as? String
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

    /// The MCP server offers what the app and the CLI do.
    func testEveryDistributionCanBeCreatedOverMCP() {
        let linux = VMCreationJob.Kind.allCases.filter { $0.linuxAccountNames != nil }
        XCTAssertEqual(linux.map(\.rawValue), CloudImageInstaller.all.map(\.id))
        XCTAssertEqual(linux.map(\.linuxAccountNames), CloudImageInstaller.all.map(\.accountNames))
        XCTAssertEqual(CloudImageInstaller.all.map(\.name), CloudImageInstaller.all.map(\.accountNames.system))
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
            let last = try XCTUnwrap(runcmd.last)
            let installer: String = CloudImageInstaller.desktopInstaller
            // 75: the user started the script first.
            XCTAssertTrue(last.hasPrefix(installer + " first-boot || [ $? = 75 ] ||"), last)

            let files = files(parsed)
            let script = try XCTUnwrap(files[installer])
            for package in distro.desktopPackages { XCTAssertTrue(script.contains(package), package) }
            let notes = files.keys.filter { $0 != installer }
            XCTAssertEqual(notes.count, 2, distro.id)
            for note in notes {
                let text = try XCTUnwrap(files[note])
                XCTAssertTrue(text.contains("sudo vitrine-install-desktop"), text)
                XCTAssertTrue(text.contains("/var/log/vitrine-install-desktop.log"), text)
                XCTAssertEqual(try shellSyntax(note.hasSuffix(".sh") ? text : ""), "", note)
            }
            XCTAssertEqual(try shellSyntax(script), "", distro.id)
            for command in runcmd { XCTAssertEqual(try shellSyntax(command), "", command) }
        }
    }

    /// Run again on a VM in use, the script would end the session and reinstall packages; run beside the
    /// first one, it would get in its way.
    func testScriptDoesNothingWhenInstalledOrRunningAlready() throws {
        for distro in Self.selfInstalling {
            let lines = try script(distro)
            let marker = "/etc/issue.d/50-vitrine.issue"
            let lock = try XCTUnwrap(lines.firstIndex { $0.contains("flock ") }, distro.id)
            let check = try XCTUnwrap(lines.firstIndex { $0.contains("[ -e \(marker) ]") }, distro.id)
            let first = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("packages=") }, distro.id)
            XCTAssertLessThan(lock, check, "the first run may have ended just now")
            XCTAssertLessThan(check, first)
            XCTAssertTrue(lines[check].contains("exit 0"), lines[check])
            XCTAssertTrue(lines[lock].contains("exit 75"), lines[lock])
            XCTAssertTrue(lines[lock].contains("/var/log/vitrine-install-desktop.log"), lines[lock])
        }
    }

    /// The notes go last, once LightDM runs; the marker goes after the other, so that it is there as long
    /// as anything is missing.
    func testNotesStayUntilTheDesktopRuns() throws {
        for distro in Self.selfInstalling {
            let lines = try script(distro)
            let install = try XCTUnwrap(lines.firstIndex { $0.contains("install $packages") }, distro.id)
            let start = try XCTUnwrap(lines.firstIndex { $0.contains("restart lightdm") }, distro.id)
            let active = try XCTUnwrap(lines.lastIndex { $0.contains("is-active --quiet lightdm") }, distro.id)
            let done = try XCTUnwrap(lines.firstIndex { $0.hasPrefix("rm -f ") }, distro.id)
            XCTAssertLessThan(install, start)
            XCTAssertLessThan(start, active)
            XCTAssertLessThan(active, done)
            XCTAssertTrue(lines[active].contains("exit 1"), lines[active])
            XCTAssertEqual(lines[done], "rm -f /etc/profile.d/vitrine-install-desktop.sh /etc/issue.d/50-vitrine.issue")
        }
    }

    private func script(_ distro: CloudImageInstaller.Distro) throws -> [String] {
        let parsed = try parse(CloudImageInstaller.userData(options(distro), hostname: "h"))
        let text = try XCTUnwrap(files(parsed)[CloudImageInstaller.desktopInstaller])
        return text.components(separatedBy: "\n")
    }

    func testOnlyTheScriptIsExecutable() throws {
        for distro in Self.selfInstalling {
            let parsed = try parse(CloudImageInstaller.userData(options(distro), hostname: "h"))
            let files = try XCTUnwrap(parsed["write_files"] as? [[String: Any]])
            XCTAssertEqual(files.count, 3)
            for file in files {
                let path = try XCTUnwrap(file["path"] as? String)
                let expected = path == CloudImageInstaller.desktopInstaller ? "0755" : "0644"
                XCTAssertEqual(file["permissions"] as? String, expected, path)
            }
        }
    }

    func testCommandsAreValidWithUnusualAccountNames() throws {
        for distro in CloudImageInstaller.all {
            for name in ["john.doe", "_x-1", "1a", ".x", "a."] {
                var o = options(distro)
                o.username = name
                o.display.pixelsPerInch = 254
                XCTAssertNoThrow(try CloudImageInstaller.validateAccount(o), name)
                let parsed = try parse(CloudImageInstaller.userData(o, hostname: "h"))
                let runcmd = try XCTUnwrap(parsed["runcmd"] as? [String])
                for command in runcmd { XCTAssertEqual(try shellSyntax(command), "", command) }
                XCTAssertEqual(try shellSyntax(files(parsed)[CloudImageInstaller.desktopInstaller] ?? ""), "", "\(distro.id) \(name)")
            }
        }
    }

    /// The packages the power went off in the middle of have to be installed again before the rest: dpkg
    /// can't configure them, and rpm believes they are complete.
    func testScriptRepairsAnInstallThatWasCutShort() throws {
        let repairs: [(CloudImageInstaller.Distro, String)] = [
            (CloudImageInstaller.ubuntu2604, "apt --fix-broken --reinstall install $broken"),
            (CloudImageInstaller.fedora45, "dnf -y reinstall --skip-unavailable $recent"),
        ]
        for (distro, repair) in repairs {
            let lines = try script(distro)
            let reinstall = try XCTUnwrap(lines.firstIndex { $0.hasSuffix(repair) }, distro.id)
            let install = try XCTUnwrap(lines.firstIndex { $0.contains("install $packages") }, distro.id)
            XCTAssertLessThan(reinstall, install, distro.id)
        }
    }

    /// Vitrine stops a VM with its power button; Xfce would only ask what to do.
    func testPowerButtonShutsTheDesktopDown() throws {
        for distro in Self.selfInstalling {
            let lines = try script(distro)
            let index = try XCTUnwrap(lines.firstIndex { $0.contains("xfce4-power-manager.xml") }, distro.id)
            let command: String = lines[index]
            XCTAssertTrue(command.contains(#"<property name="power-button-action" type="uint" value="4"/>"#), command)
            // Without this, Xfce keeps logind from acting on the button, also while the desktop isn't ready to.
            XCTAssertTrue(command.contains(#"<property name="logind-handle-power-key" type="bool" value="true"/>"#), command)
            XCTAssertTrue(lines[index + 1].hasPrefix("chown tester:$(id -g tester) "), lines[index + 1])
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
            let parsed = try parse(CloudImageInstaller.userData(o, hostname: "h"))
            var commands = try XCTUnwrap(parsed["runcmd"] as? [String])
            commands += (files(parsed)[CloudImageInstaller.desktopInstaller] ?? "").components(separatedBy: "\n")
            let command = try XCTUnwrap(commands.first { $0.contains("WindowScalingFactor") }, distro.id)
            // 192 on top of the 2× scaling makes the text four times as large.
            let property: String = "name=\"DPI\" type=\"int\" value=\"96\""
            XCTAssertTrue(command.contains(property), command)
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
    func testRefusesAccountNamesLinuxCannotHave() {
        let tooLong = String(repeating: "a", count: 33)
        let good: [String] = ["tester", "john.doe", "_x-1", "Leo", "1a", "1.5", ".x", "a.", "_", String(tooLong.dropLast())]
        var bad: [String] = ["", "王小明", "a b", "a'b", "a\"b", "$HOME", "a\\b", "-x", "-", "a:b", "a\n", "12", ".", ".."]
        bad.append(tooLong)
        for distro in CloudImageInstaller.all {
            var o = options(distro)
            for name in good {
                o.username = name
                XCTAssertNoThrow(try CloudImageInstaller.validateAccount(o), "\(distro.id) \(name)")
            }
            for name in bad {
                o.username = name
                XCTAssertThrowsError(try CloudImageInstaller.validateAccount(o), "\(distro.id) \(name)")
            }
        }
    }

    /// Users and groups the image or the desktop brings along: useradd or the desktop's install would fail.
    func testRefusesNamesTheSystemUses() {
        let common: [String] = ["root", "adm", "audio", "video", "input", "daemon", "games", "operator", "nobody", "lightdm", "autologin", "ALL"]
        // Read from finished desktops.
        let desktops: [String: [String]] = [
            "debian-13": ["Debian-exim", "avahi", "colord", "crontab", "cups-pk-helper", "dnsmasq", "lpadmin", "netdev", "pulse",
                          "pulse-access", "rtkit", "saned", "scanner", "speech-dispatcher", "ssl-cert", "usbmux"],
            "ubuntu-26.04": ["avahi", "colord", "hplip", "pipewire", "rtkit"],
            "fedora-45": ["geoclue", "openvpn", "pipewire", "polkitd", "wsdd"],
        ]
        for distro in CloudImageInstaller.all {
            var o = options(distro)
            var names: [String] = common
            names += distro.groups
            names += desktops[distro.id] ?? []
            for name in names {
                o.username = name
                XCTAssertThrowsError(try CloudImageInstaller.validateAccount(o), "\(distro.id) \(name)") {
                    XCTAssertTrue($0.localizedDescription.contains("\"\(name)\""), $0.localizedDescription)
                    XCTAssertTrue($0.localizedDescription.contains("itself"), $0.localizedDescription)
                }
            }
        }
        var debian = options(CloudImageInstaller.debian13)
        debian.username = "wheel"
        XCTAssertNoThrow(try CloudImageInstaller.validateAccount(debian), "Debian has no such group")
    }

    /// Ubuntu's sudo takes a name in capitals for an alias, so the account could do nothing as administrator.
    func testUbuntuRefusesNamesInCapitals() {
        for distro in CloudImageInstaller.all {
            var o = options(distro)
            o.username = "LEO_1"
            if distro.id == "ubuntu-26.04" {
                XCTAssertThrowsError(try CloudImageInstaller.validateAccount(o))
            } else {
                XCTAssertNoThrow(try CloudImageInstaller.validateAccount(o), distro.id)
            }
        }
    }

    func testFullNamesArriveUnchangedOrAreRefused() throws {
        var o = options(CloudImageInstaller.debian13)
        // Format characters belong to names: joiners in Persian and Hindi, direction marks, a soft hyphen.
        let good: [String] = ["", "نیما می\u{200C}خواهم", "क्\u{200D}ष", "a\u{AD}b", "\u{200F}דוד", "a\u{FEFF}x", "👩\u{200D}💻", "\u{1FFFE}"]
        for name in good {
            o.fullName = name
            XCTAssertNoThrow(try CloudImageInstaller.validateAccount(o), name.debugDescription)
            let user = try user(parse(CloudImageInstaller.userData(o, hostname: "h")))
            let arrived = try XCTUnwrap(user["gecos"] as? String)
            XCTAssertEqual(Array(arrived.unicodeScalars), Array(name.unicodeScalars), name.debugDescription)
        }
        let bad: [String] = ["a:b", "a\nb", "a\r\nb", "a\0b", "a\u{7F}b", "a\u{85}b", "a\u{2028}b", "a\u{2029}b", "a\u{FFFE}b", "a\u{FFFF}b"]
        for name in bad {
            o.fullName = name
            XCTAssertThrowsError(try CloudImageInstaller.validateAccount(o), name.debugDescription)
        }
    }

    func testCreateChecksTheAccountBeforeItDownloads() async {
        var o = options(CloudImageInstaller.ubuntu2604)
        o.distro.checksums = URL(string: "http://127.0.0.1/none")! // refused before anything is sent
        o.username = "a b"
        do {
            _ = try await CloudImageInstaller.create(o)
            XCTFail("created")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("account name"), error.localizedDescription)
        }
    }

    /// Parses the generated user-data with PyYAML and checks the important keys.
    func testUserDataIsValidYAMLWithExpectedContent() throws {
        var o = CloudImageInstaller.Options(name: "My VM", fullName: "Test \"Quote\" User", username: "tester",
                                            password: "p@ss: 'word' #1")
        o.display = VMConfig.DisplayConfig(widthPixels: 3024, heightPixels: 1964, pixelsPerInch: 254)
        let yaml = CloudImageInstaller.userData(o, hostname: GuestNetwork.hostname(forVMName: o.name))
        XCTAssertTrue(yaml.hasPrefix("#cloud-config\n"))

        let parsed = try parse(yaml)
        let user = try user(parsed)
        XCTAssertEqual(user["name"] as? String, "tester")
        XCTAssertEqual(user["gecos"] as? String, "Test \"Quote\" User")
        let hash = try XCTUnwrap(user["passwd"] as? String)
        XCTAssertTrue(hash.hasPrefix("$6$"), "the seed carries a SHA-512 crypt hash, not the password")
        XCTAssertFalse(yaml.contains("p@ss"))
        XCTAssertNil(user["plain_text_passwd"])
        XCTAssertEqual(parsed["hostname"] as? String, "my-vm")
        XCTAssertTrue((parsed["packages"] as? [String] ?? []).contains("spice-vdagent"))
        let lines = try XCTUnwrap(parsed["runcmd"] as? [String])
        let runcmd = lines.joined(separator: "\n")
        XCTAssertTrue(runcmd.contains("autologin-user=tester"))
        XCTAssertTrue(runcmd.contains("WindowScalingFactor"), "Retina hosts get a 2x Xfce")
        XCTAssertTrue(runcmd.contains("virtiofs"))
        let userRestart = try XCTUnwrap(lines.firstIndex { $0.contains("try-restart user@$(id -u tester)") })
        let lightdm = try XCTUnwrap(lines.firstIndex { $0.contains("restart lightdm") })
        XCTAssertLessThan(userRestart, lightdm, "the session bus must exist before the desktop session starts")
    }
}
