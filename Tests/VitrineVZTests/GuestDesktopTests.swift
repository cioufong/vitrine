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

    /// What the window shows after each of the guest's answers, and the pauses between them. `done` follows the last one.
    @MainActor private func follow(_ distro: CloudImageInstaller.Distro, _ answers: [GuestDesktop.State?],
                                   with watch: GuestDesktopWatch? = nil) async throws -> (shown: [GuestDesktop.State?], pauses: [TimeInterval]) {
        let watch = watch ?? GuestDesktopWatch()
        var left = answers, shown: [GuestDesktop.State?] = [], pauses: [TimeInterval] = [], clock: TimeInterval = 0
        await watch.run(try desktop(distro), ask: { left.isEmpty ? .done : left.removeFirst() },
                        pause: { pauses.append($0); clock += $0; shown.append(watch.shown) }, now: { clock })
        shown.append(watch.shown)
        return (shown, pauses)
    }

    @MainActor func testShowsTheInstallUntilItIsDone() async throws {
        let result = try await follow(CloudImageInstaller.ubuntu2604, [nil, .installing, nil, .installing])
        XCTAssertEqual(result.shown, [nil, .installing, .installing, .installing, nil])
    }

    /// The agent connects between two questions, which starts the next run.
    @MainActor func testTheNextRunClearsWhatTheLastOneShowed() async throws {
        let watch = GuestDesktopWatch(), ubuntu = try desktop(CloudImageInstaller.ubuntu2604)
        let first = Task { @MainActor in
            await watch.run(ubuntu, ask: { .installing }, pause: { _ in withUnsafeCurrentTask { $0?.cancel() } }, now: { 0 })
        }
        await first.value
        XCTAssertEqual(watch.shown, .installing)
        let result = try await follow(CloudImageInstaller.ubuntu2604, [], with: watch)
        XCTAssertEqual(result.shown, [nil])
    }

    @MainActor func testShowsAStoppedInstallAndItsRepairAskingLessAndLess() async throws {
        let stopped = [GuestDesktop.State?](repeating: .stopped, count: 7)
        let result = try await follow(CloudImageInstaller.fedora45, stopped + [.installing])
        XCTAssertEqual(result.shown, stopped + [.installing, nil])
        XCTAssertEqual(result.pauses, [15, 30, 60, 120, 240, 300, 300, 5])
    }

    /// Debian reads "stopped" too when the user removed the desktop, and "installing" for some seconds of every start.
    @MainActor func testDebianShowsAStopOnlyAfterItWasSeenInstalling() async throws {
        let watch = GuestDesktopWatch()
        for _ in 0..<4 { // starts of the guest while its window stays open
            let removed = try await follow(CloudImageInstaller.debian13, [.installing, .installing, .stopped, .stopped], with: watch)
            XCTAssertEqual(removed.shown, [.installing, .installing, nil, nil])
        }
        let installing = [GuestDesktop.State?](repeating: .installing, count: 6)
        let cut = try await follow(CloudImageInstaller.debian13, installing + [.stopped, .stopped], with: watch)
        XCTAssertEqual(cut.shown, installing + [.stopped, .stopped], "it can't change any more, so nobody asks again")
        let resumed = try await follow(CloudImageInstaller.debian13, [.stopped, .stopped], with: watch)
        XCTAssertEqual(resumed.shown, [.stopped, .stopped])
    }

    /// SSH may be off, or the password changed in the guest.
    @MainActor func testStopsAskingASilentGuest() async throws {
        let silence = [GuestDesktop.State?](repeating: nil, count: 61)
        let installing = try await follow(CloudImageInstaller.ubuntu2604, [.installing] + silence)
        XCTAssertEqual(installing.pauses.reduce(0, +), 605)
        XCTAssertEqual(installing.shown.last, .some(nil))
        let stopped = try await follow(CloudImageInstaller.ubuntu2604, [.stopped] + silence)
        XCTAssertEqual(stopped.shown.last, .stopped)
    }
}
