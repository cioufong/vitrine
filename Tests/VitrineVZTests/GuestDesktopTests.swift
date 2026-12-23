import XCTest
@testable import VitrineVZ
@testable import VitrineCore

/// Runs the question about the desktop in a folder that stands for the guest's root, with stand-ins for its programs.
final class GuestDesktopTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("guest-\(UUID().uuidString)")
        for folder in ["bin", "etc/issue.d", "run"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try write("etc/fstab", "")
        try program("systemctl", #"[ "$*" != "show -P Job cloud-final" ] || echo "$JOB""#)
        // The script ends while the question is asked when ENDS is set.
        try program("flock", #"[ -z "$ENDS" ] || rm "$ROOT/etc/issue.d/50-vitrine.issue"; [ -z "$LOCKED" ]"#)
        try program("dpkg-query", #"case "$*" in *task-xfce-desktop) printf %s "$TASK" ;; *lightdm) printf %s "$LIGHTDM" ;; esac"#)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func write(_ path: String, _ text: String) throws {
        try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
    }

    private func program(_ name: String, _ body: String) throws {
        try write("bin/\(name)", "#!/bin/sh\n\(body)\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("bin/\(name)").path)
    }

    private func options(_ distro: CloudImageInstaller.Distro, desktop: Bool = true) -> CloudImageInstaller.Options {
        var o = CloudImageInstaller.Options(name: "VM", fullName: #"A, "task-xfce-desktop""#, username: "tester", password: "x")
        o.distro = distro
        o.desktop = desktop
        return o
    }

    private func desktop(_ distro: CloudImageInstaller.Distro) throws -> GuestDesktop {
        let seed = Data(CloudImageInstaller.userData(options(distro), hostname: "vm").utf8)
        return try XCTUnwrap(GuestDesktop(seed: seed), distro.id)
    }

    private func ask(_ distro: CloudImageInstaller.Distro, _ environment: [String: String] = [:]) throws -> GuestDesktop.State? {
        var command: String = try desktop(distro).command
        for folder in ["/etc/", "/run/"] { command = command.replacingOccurrences(of: folder, with: root.path + folder) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        var variables: [String: String] = environment
        variables["ROOT"] = root.path
        variables["PATH"] = "\(root.path)/bin:/usr/bin:/bin"
        p.environment = variables
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let output = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        return GuestDesktop.state(in: output)
    }

    func testUbuntuAndFedora() throws {
        for distro in [CloudImageInstaller.ubuntu2604, CloudImageInstaller.fedora45] {
            try write("etc/issue.d/50-vitrine.issue", "missing")
            XCTAssertEqual(try ask(distro, ["JOB": "123"]), .installing, "cloud-init's turn is still to come")
            XCTAssertEqual(try ask(distro), .stopped)
            try write("run/vitrine-install-desktop.lock", "")
            XCTAssertEqual(try ask(distro, ["LOCKED": "1"]), .installing, "run by the user")
            XCTAssertEqual(try ask(distro), .stopped)
            XCTAssertEqual(try ask(distro, ["ENDS": "1"]), .done, "ended between two looks")
            XCTAssertEqual(try ask(distro, ["JOB": "123"]), .done, "a later boot")
            try FileManager.default.removeItem(at: root.appendingPathComponent("run/vitrine-install-desktop.lock"))
        }
    }

    func testDebian() throws {
        let debian = CloudImageInstaller.debian13
        let installed: [String: String] = ["TASK": "installed", "LIGHTDM": "installed"]
        let busy: [String: String] = ["JOB": "123"]
        let installedAndBusy: [String: String] = ["TASK": "installed", "LIGHTDM": "installed", "JOB": "123"]
        XCTAssertEqual(try ask(debian, busy), .installing)
        XCTAssertEqual(try ask(debian), .stopped, "no network")
        XCTAssertEqual(try ask(debian, ["TASK": "unpacked", "LIGHTDM": "installed"]), .stopped, "cut short")
        XCTAssertEqual(try ask(debian, installedAndBusy), .installing, "the settings are still to come")
        XCTAssertEqual(try ask(debian, installed), .done)
        XCTAssertEqual(try ask(debian, ["LIGHTDM": "installed"]), .stopped, "cut short before the task package's turn")
        try write("etc/fstab", "vitrine /mnt/vitrine virtiofs rw,nofail 0 0\n")
        XCTAssertEqual(try ask(debian, installedAndBusy), .done, "a later boot")
        XCTAssertEqual(try ask(debian, busy), .installing)
        XCTAssertEqual(try ask(debian, ["LIGHTDM": "installed"]), .done, "the user removed the task package")
        XCTAssertEqual(try ask(debian), .stopped, "the settings came without the packages")
    }

    /// Told from the disc as the VM has it, also for VMs made before this question existed.
    func testOnlyVMsWithADesktop() throws {
        for distro in CloudImageInstaller.all {
            for wanted in [true, false] {
                let bundle = VMBundle(url: root)
                let iso = root.appendingPathComponent("seed.iso")
                try? FileManager.default.removeItem(at: iso)
                try CloudImageInstaller.makeSeedISO(at: iso, options: options(distro, desktop: wanted), hostname: "vm", mac: "02:00:00:00:00:01")
                var config = VMConfig(name: "VM", guestOS: .linux)
                config.disks = [.init(path: "disk.img"), .init(path: "seed.iso", readOnly: true)]
                XCTAssertEqual(GuestDesktop(of: bundle, config) != nil, wanted, distro.id)
                config.disks.removeLast()
                XCTAssertNil(GuestDesktop(of: bundle, config))
                config = VMConfig(name: "VM", guestOS: .windows)
                config.disks = [.init(path: "seed.iso", readOnly: true)]
                XCTAssertNil(GuestDesktop(of: bundle, config))
            }
        }
    }

    func testAsksTheAgentThenSSHAndTakesSilenceForNoAnswer() async throws {
        let desktop = try desktop(CloudImageInstaller.ubuntu2604)
        let away: (VMControl.Request, TimeInterval) throws -> VMControl.Response = { _, _ in throw VMControl.OwnerUnreachable(message: "") }
        let viaAgent = await desktop.state(agent: { request, _ in
            XCTAssertEqual(request.op, .exec)
            XCTAssertEqual(request.timeout, 5)
            return VMControl.Response(ok: true, via: "agent", exitCode: 0, stdout: "vitrine-desktop: installing\n")
        }, ssh: { _, _ in XCTFail("the agent answered"); return "" })
        XCTAssertEqual(viaAgent, .installing)
        let viaSSH = await desktop.state(agent: away, ssh: { _, _ in "Welcome\r\nvitrine-desktop: stopped\r\n" })
        XCTAssertEqual(viaSSH, .stopped)

        let silent = await desktop.state(agent: away, ssh: { _, _ in throw VitrineError.backend("no address yet") })
        XCTAssertNil(silent)
        let other = await desktop.state(agent: away, ssh: { _, _ in "sh: something else\n" })
        XCTAssertNil(other)
        let late = await desktop.state(agent: { _, _ in VMControl.Response(ok: false, error: "too late", via: "agent", timedOut: true) },
                                       ssh: { _, _ in XCTFail("asked already"); return "" })
        XCTAssertNil(late)
    }

    // MARK: Following it in the window

    /// What the window shows for these answers of the guest, one after the other; `done` in the end stops the questions.
    @MainActor private func shown(_ distro: CloudImageInstaller.Distro, _ answers: [GuestDesktop.State?]) async throws -> [GuestDesktop.State?] {
        var left = answers, shown: [GuestDesktop.State?] = []
        await (try desktop(distro)).watch(ask: { left.isEmpty ? .done : left.removeFirst() }, pause: { _ in }, report: { shown.append($0) })
        XCTAssertTrue(left.isEmpty, "stopped asking too early")
        return shown
    }

    @MainActor func testShowsTheInstallUntilItIsDone() async throws {
        let states = try await shown(CloudImageInstaller.ubuntu2604, [nil, .installing, nil, .installing])
        XCTAssertEqual(states, [.installing, nil])
    }

    @MainActor func testShowsNothingForAFinishedDesktop() async throws {
        let states = try await shown(CloudImageInstaller.fedora45, [nil, nil])
        XCTAssertEqual(states, [])
    }

    @MainActor func testShowsAStoppedInstallAndItsRepair() async throws {
        let states = try await shown(CloudImageInstaller.fedora45, [.stopped, .stopped, .installing])
        XCTAssertEqual(states, [.stopped, .installing, nil])
    }

    /// Debian reads "stopped" too when the user removed the desktop, and "installing" for some seconds of every start.
    @MainActor func testDebianShowsAStopOnlyAfterItWasSeenInstalling() async throws {
        let removed = try await shown(CloudImageInstaller.debian13, [.installing, .stopped])
        XCTAssertEqual(removed, [.installing, nil])
        let cut = try await shown(CloudImageInstaller.debian13, Array(repeating: .installing, count: 6) + [.stopped])
        XCTAssertEqual(cut, [.installing, .stopped, nil])
    }

    /// SSH may be off, or the password changed in the guest.
    @MainActor func testStopsAskingAGuestThatNeverAnswers() async throws {
        var asked = 0, shown: [GuestDesktop.State?] = []
        await (try desktop(CloudImageInstaller.ubuntu2604)).watch(ask: { asked += 1; return asked == 1 ? .installing : nil }, pause: { _ in },
                                              report: { shown.append($0) })
        XCTAssertEqual(asked, 31)
        XCTAssertEqual(shown, [.installing, nil])
    }
}
