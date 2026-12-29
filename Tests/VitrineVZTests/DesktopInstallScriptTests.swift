import XCTest
@testable import VitrineVZ
@testable import VitrineCore

/// Runs the script that installs the desktop in Ubuntu and Fedora, in a folder that stands for the guest's
/// root and with stand-ins for the guest's programs, which only write down how they were called.
final class DesktopInstallScriptTests: XCTestCase {
    private var root: URL!
    private let marker = "etc/issue.d/50-vitrine.issue"
    private let log = "var/log/vitrine-install-desktop.log"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("guest-\(UUID().uuidString)")
        for folder in ["bin", "etc/issue.d", "etc/profile.d", "etc/netplan", "run", "var/log", "home/tester", "mnt"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        try "".write(to: root.appendingPathComponent("etc/fstab"), atomically: true, encoding: .utf8)

        let silent: [String] = ["flock", "dpkg", "dpkg-query", "netplan", "chown", "groupadd", "usermod", "mount", "sync", "sleep", "dnf", "rpm", "stat", "pkill"]
        for name in silent { try program(name, "") }
        try program("id", "echo 0")
        // JOB: cloud-final's place in the queue of the boot. LIGHTDM: its state before the install.
        try program("systemctl", """
        case "$*" in
          "show -P Job cloud-final") echo "$JOB" ;;
          "is-active lightdm") echo "$LIGHTDM"; [ "$LIGHTDM" = active ] ;;
        esac
        """)
        try program("timeout", "shift; exec \"$@\"")
        // Makes the picture that its script names; NOPICTURE: can't.
        try program("python3", "[ -z \"$NOPICTURE\" ] && echo picture > \"$(printf '%s' \"$2\" | sed 's/.*savev(\"\\([^\"]*\\)\".*/\\1/')\"")
        // The package lists can be read after FAILURES tries; until then apt gives REASON.
        try program("apt-get", """
        case "$*" in *" update"*) ;; *) exit 0 ;; esac
        echo x >> "$ROOT/updates"
        [ $(wc -l < "$ROOT/updates") -gt "$FAILURES" ] || { echo "$REASON" >&2; exit 100; }
        """)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func program(_ name: String, _ body: String) throws {
        let url = root.appendingPathComponent("bin/\(name)")
        let text = "#!/bin/bash\necho \"\(name) $*\" >> \"$ROOT/calls\"\n\(body)\n"
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    private func text(_ path: String) -> String {
        (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
    }

    private func count(_ part: String, in text: String) -> Int { text.components(separatedBy: part).count - 1 }

    private func run(_ distro: CloudImageInstaller.Distro, _ arguments: [String] = [],
                     _ environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        var o = CloudImageInstaller.Options(name: "VM", fullName: "T", username: "tester", password: "x")
        o.distro = distro
        o.display.pixelsPerInch = 254
        var script: String = CloudImageInstaller.desktopInstallScript(o)
        for folder in ["/etc/", "/run/", "/var/log/", "/home/", "/mnt/", "/usr/local/"] {
            script = script.replacingOccurrences(of: folder, with: root.path + folder)
        }
        let file = root.appendingPathComponent("script")
        try script.write(to: file, atomically: true, encoding: .utf8)

        var variables: [String: String] = ["ROOT": root.path, "JOB": "", "LIGHTDM": "inactive", "FAILURES": "0", "REASON": ""]
        variables["PATH"] = root.path + "/bin:/usr/bin:/bin"
        variables.merge(environment) { $1 }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [file.path] + arguments
        p.environment = variables
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, output)
    }

    private static let distros = [CloudImageInstaller.ubuntu2604, CloudImageInstaller.fedora45]
    private static let held = "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 7 (apt-get)"

    /// cloud-init doesn't repeat its commands after a first start that was cut short.
    func testTheScriptAloneSetsEverythingUp() throws {
        for distro in Self.distros {
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try "".write(to: root.appendingPathComponent("etc/fstab"), atomically: true, encoding: .utf8)
            let (status, output) = try run(distro)
            XCTAssertEqual(status, 0, output)
            let settings = "home/tester/.config/xfce4/xfconf/xfce-perchannel-xml"
            XCTAssertTrue(text("etc/lightdm/lightdm.conf.d/50-vitrine.conf").contains("autologin-user=tester\n"), distro.id)
            XCTAssertTrue(text("\(settings)/xsettings.xml").contains("WindowScalingFactor"), distro.id)
            XCTAssertTrue(text("\(settings)/xfce4-power-manager.xml").contains("power-button-action"), distro.id)
            for file in ["xsettings.xml", "xfce4-power-manager.xml"] {
                XCTAssertNoThrow(try XMLDocument(contentsOf: root.appendingPathComponent("\(settings)/\(file)")), file)
            }
            XCTAssertEqual(count("virtiofs", in: text("etc/fstab")), 1, distro.id)
            XCTAssertEqual(text(marker), "", distro.id)
            XCTAssertFalse(output.contains("Restart the VM"), output)
        }
    }

    /// Fedora's own wallpaper can hang Xfce's desktop.
    func testFedoraGetsItsWallpaperAsAJPEG() throws {
        let settings = "etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml"
        let (status, output) = try run(CloudImageInstaller.fedora45)
        XCTAssertEqual(status, 0, output)
        let xml = try XMLDocument(contentsOf: root.appendingPathComponent(settings))
        let path = "/channel/property[@name='backdrop']/property[@name='screen0']/property[@name='monitorVirtual-1']"
            + "/property[@name='workspace0']/property[@name='last-image']/@value"
        let picture = try XCTUnwrap(xml.nodes(forXPath: path).first?.stringValue)
        XCTAssertEqual(picture, root.path + "/usr/local/share/backgrounds/fedora.jpg")
        XCTAssertEqual(try String(contentsOfFile: picture, encoding: .utf8), "picture\n")

        // The decoder that can hang makes the JPEG too, and only once the packages are there.
        let calls: [String] = text("calls").components(separatedBy: "\n")
        let convert = try XCTUnwrap(calls.firstIndex { $0.hasPrefix("timeout 60 python3 -c ") && $0.contains("/usr/share/backgrounds/default.jxl") })
        XCTAssertGreaterThan(convert, try XCTUnwrap(calls.firstIndex { $0.hasPrefix("dnf ") && $0.contains(" install ") }))
        XCTAssertLessThan(convert, try XCTUnwrap(calls.firstIndex { $0.contains("restart lightdm") }))

        // A power cut can leave either file empty.
        for file in [settings, "usr/local/share/backgrounds/fedora.jpg"] {
            let whole = text(file)
            try "".write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            XCTAssertEqual(try run(CloudImageInstaller.fedora45).status, 0)
            XCTAssertEqual(text(file), whole, file)
        }

        // In a repair, what an administrator has set stays.
        try "mine".write(to: root.appendingPathComponent(settings), atomically: true, encoding: .utf8)
        try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
        XCTAssertEqual(try run(CloudImageInstaller.fedora45).status, 0)
        XCTAssertEqual(text(settings), "mine")
    }

    func testTheDesktopIsInstalledWithoutTheJPEGToo() throws {
        let (status, output) = try run(CloudImageInstaller.fedora45, [], ["NOPICTURE": "1"])
        XCTAssertEqual(status, 0, output)
        XCTAssertEqual(text(marker), "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("etc/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-desktop.xml").path))
    }

    func testAFinishedDesktopIsLeftAlone() throws {
        for distro in Self.distros {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(marker))
            let (status, output) = try run(distro)
            XCTAssertEqual(status, 0)
            XCTAssertTrue(output.contains("installed already"), output)
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("etc/lightdm").path))
        }
    }

    /// SSH answers before cloud-init gets to the script. Run by hand then, it would take cloud-init's place
    /// before the account's settings are there. After a cut first start nothing is queued any more.
    func testDuringTheFirstStartOnlyCloudInitRunsIt() throws {
        for distro in Self.distros {
            let (status, output) = try run(distro, [], ["JOB": "123"])
            XCTAssertEqual(status, 75, output)
            XCTAssertTrue(output.contains("/var/log/vitrine-install-desktop.log"), output)
            XCTAssertNotEqual(text(marker), "")
            XCTAssertEqual(text(log), "")
        }
        let (status, output) = try run(CloudImageInstaller.ubuntu2604, ["first-boot"], ["JOB": "123"])
        XCTAssertEqual(status, 0, output)
        XCTAssertEqual(text(marker), "")
    }

    func testWaitsForTheLockOfThePackageLists() throws {
        let (status, output) = try run(CloudImageInstaller.ubuntu2604, [], ["FAILURES": "3", "REASON": Self.held])
        XCTAssertEqual(status, 0, output)
        XCTAssertEqual(count("x", in: text("updates")), 4)
        XCTAssertFalse(text(log).contains(Self.held), "it got the lock in the end")
    }

    func testGivesUpOnALockThatIsNeverFree() throws {
        let (status, _) = try run(CloudImageInstaller.ubuntu2604, [], ["FAILURES": "1000", "REASON": Self.held])
        XCTAssertEqual(status, 1)
        XCTAssertEqual(count(Self.held, in: text(log)), 1, "once, not for each try")
        XCTAssertFalse(text("calls").contains(" install "), text("calls"))
        XCTAssertNotEqual(text(marker), "")
    }

    /// With old lists, or none, the install would only fail later, saying that packages don't exist.
    func testStopsWithAptsReasonWhenTheListsCannotBeFetched() throws {
        let reason = "E: Failed to fetch http://ports.ubuntu.com/InRelease  Temporary failure resolving"
        let (status, output) = try run(CloudImageInstaller.ubuntu2604, [], ["FAILURES": "1000", "REASON": reason])
        XCTAssertEqual(status, 1, output)
        XCTAssertEqual(count("x", in: text("updates")), 3)
        XCTAssertEqual(count(reason, in: text(log)), 1)
        XCTAssertFalse(text("calls").contains(" install "), text("calls"))
        // By itself apt takes a mirror it can't reach for a warning.
        XCTAssertTrue(text("calls").contains("update --error-on=any"), text("calls"))
        XCTAssertNotEqual(text(marker), "")
    }

    func testOneLostConnectionDoesNotStopTheInstall() throws {
        let reason = "E: Failed to fetch http://ports.ubuntu.com/InRelease  Connection reset by peer"
        for failures in ["1", "2"] {
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("updates"))
            let (status, output) = try run(CloudImageInstaller.ubuntu2604, [], ["FAILURES": failures, "REASON": reason])
            XCTAssertEqual(status, 0, output)
            XCTAssertEqual(text(marker), "")
        }
    }

    /// Bash's -e overlooks a command that fails in front of an &&, and all of a pipe but its end.
    func testStopsWhereAnythingFails() throws {
        let steps: [(CloudImageInstaller.Distro, String)] = [
            (CloudImageInstaller.ubuntu2604, "mkdir"), (CloudImageInstaller.ubuntu2604, "groupadd"),
            (CloudImageInstaller.ubuntu2604, "usermod"), (CloudImageInstaller.ubuntu2604, "chown"),
            (CloudImageInstaller.ubuntu2604, "dpkg-query"), (CloudImageInstaller.fedora45, "rpm"),
        ]
        for (distro, name) in steps {
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try program(name, "exit 3")
            let (status, output) = try run(distro)
            XCTAssertNotEqual(status, 0, "\(name): \(output)")
            XCTAssertNotEqual(text(marker), "", name)
            XCTAssertFalse(text("calls").contains(" install "), name)
            if name == "mkdir" {
                try FileManager.default.removeItem(at: root.appendingPathComponent("bin/mkdir"))
            } else {
                try program(name, "")
            }
        }
    }

    /// xfconfd would write the settings it holds over the new ones. Killed, it writes nothing, and it starts
    /// again when somebody asks for a setting.
    func testARepairUnderARunningDesktopKeepsItsSettings() throws {
        for distro in Self.distros {
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("calls"))
            _ = try run(distro)
            XCTAssertFalse(text("calls").contains("pkill"), "nobody is logged in to the desktop")
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            _ = try run(distro, [], ["LIGHTDM": "active"])
            let calls: [String] = text("calls").components(separatedBy: "\n")
            let kill = try XCTUnwrap(calls.firstIndex(of: "pkill -KILL -u tester -x xfconfd"), distro.id)
            let written = try XCTUnwrap(calls.lastIndex { $0.hasPrefix("chown tester:") }, distro.id)
            XCTAssertGreaterThan(kill, written)
        }
    }

    /// Files of others in .config keep their owner: in a repair the account may have been in use for long.
    func testGivesTheAccountOnlyWhatTheScriptMakes() throws {
        for distro in Self.distros {
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("calls"))
            _ = try run(distro)
            var given: Set<String> = []
            for call in text("calls").components(separatedBy: "\n") where call.hasPrefix("chown ") {
                XCTAssertTrue(call.hasPrefix("chown tester:0 "), call)
                for path in call.split(separator: " ").dropFirst(2) { given.insert(String(path)) }
            }
            let config: String = root.path + "/home/tester/.config"
            var made: Set<String> = [config]
            for item in try FileManager.default.subpathsOfDirectory(atPath: config) { made.insert(config + "/" + item) }
            XCTAssertEqual(given, made, distro.id)
        }
    }

    /// The running session is left alone, so what was repaired shows only after a restart.
    func testARepairUnderARunningDesktopAsksForARestart() throws {
        for distro in Self.distros {
            try "missing".write(to: root.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: root.appendingPathComponent("calls"))
            let (status, output) = try run(distro, [], ["LIGHTDM": "active"])
            XCTAssertEqual(status, 0, output)
            XCTAssertTrue(output.contains("Restart the VM"), output)
            XCTAssertFalse(text("calls").contains("systemctl restart lightdm"), text("calls"))
        }
    }
}
