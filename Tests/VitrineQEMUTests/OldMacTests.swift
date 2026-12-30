import XCTest
@testable import VitrineQEMU
@testable import VitrineCore

final class OldMacTests: XCTestCase {
    var dir: URL!
    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("oldmac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// A disc image with an Apple partition map.
    func disc(_ name: String = "Mac.iso", _ change: (inout Data) -> Void = { _ in }) throws -> URL {
        var data = Data(count: 40_000)
        data.replaceSubrange(0..<2, with: Data("ER".utf8))
        data.replaceSubrange(512..<514, with: Data("PM".utf8))
        change(&data)
        let url = dir.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func make(_ system: VMConfig.OldMacSystem = .osx, _ change: (inout OldMacCreator.Options) -> Void = { _ in }) throws -> VMBundle {
        var o = OldMacCreator.Options(name: "g4", system: system, disc: try disc())
        o.bundleURL = dir.appendingPathComponent("g4.vitrinevm")
        change(&o)
        return try OldMacCreator.create(o)
    }

    let sockets = QEMUSockets(directory: URL(fileURLWithPath: "/tmp/s"))
    let env = QEMUEnvironment(binDirectory: URL(fileURLWithPath: "/q/bin"), shareDirectory: URL(fileURLWithPath: "/q/share"))

    func arguments(_ b: VMBundle, _ change: (inout VMConfig, inout QEMUArguments.Options) -> Void = { _, _ in }) throws -> String {
        var c = try b.loadConfig(), o = QEMUArguments.Options(withTPM: false)
        o.disc = c.oldMacDisc(in: b)
        o.startsFromDisc = QEMUArguments.oldMacStartsFromDisc(c, bundle: b, resume: false, requested: false)
        change(&c, &o)
        return QEMUArguments.build(config: c, bundle: b, env: env, sockets: sockets, options: o).joined(separator: " ")
    }

    func testCreatesAValidVM() throws {
        let c = try make().loadConfig()
        XCTAssertEqual(c.guestOS, .oldMac)
        XCTAssertEqual(c.oldMacSystem, .osx)
        XCTAssertEqual(c.effectiveArchitecture, .ppc)
        XCTAssertEqual(c.effectiveBackend, .qemu)
        XCTAssertEqual(c.cpuCount, 1)
        XCTAssertEqual(c.memoryMiB, 1024)
        XCTAssertEqual(DiskImage.virtualSize(of: dir.appendingPathComponent("g4.vitrinevm/disk.img")), 40 << 30)
        XCTAssertEqual(c.installMedia, dir.appendingPathComponent("Mac.iso").path)
    }

    /// What needs the VM off says that it is shut down from its own menu.
    func testASuspendedOldMacSaysHowToShutItDown() throws {
        let b = try make(.os9)
        XCTAssertNil(b.oldMacSuspended)
        try Data().write(to: b.qemuStateURL)
        let attempts: [() throws -> Void] = [
            { try VMBackup.checkCanExport(b) },
            { _ = try VMCloner.clone(b, to: self.dir.appendingPathComponent("copy.vitrinevm"), newName: "copy") },
        ]
        for attempt in attempts {
            XCTAssertThrowsError(try attempt()) {
                XCTAssertEqual($0 as? OldMacSuspended, OldMacSuspended(name: "g4", system: .os9))
                XCTAssertTrue($0.localizedDescription.contains("Shut Down in its Special menu"), $0.localizedDescription)
            }
        }
        try b.updateConfig { $0.guestOS = .linux }
        XCTAssertNil(b.oldMacSuspended)
    }

    func testRefusedSizesLeaveNoVM() throws {
        XCTAssertThrowsError(try make(.os9) { $0.memoryMiB = 2048 })
        XCTAssertThrowsError(try make { $0.memoryMiB = 4096 })
        XCTAssertThrowsError(try make { $0.diskBytes = 200 << 30 })
        XCTAssertThrowsError(try make { $0.diskBytes = 0 })
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("g4.vitrinevm").path))
    }

    func testCommandLine() throws {
        let b = try make()
        let a = try arguments(b)
        for part in ["-machine mac99,via=pmu,usb=off", "-accel tcg", "-m 1024M", "-g 1024x768x32", "-boot order=c,once=d",
                     "ide-hd,bus=ide.0,unit=0,drive=disk0", "ide-cd,id=cdrom0,bus=ide.1,unit=0,drive=cd0", "usb-tablet,bus=ohci.0",
                     "sungem,netdev=net0,mac=", "-rtc base=utc", "-vnc unix:/tmp/s/vnc.sock", "-qmp unix:/tmp/s/qmp-tools.sock", "-serial chardev:ser0"] {
            XCTAssertTrue(a.contains(part), "\(part) in \(a)")
        }
        for part in ["pflash", "xhci", "virtio", "nvme", "tpm", "-smp", "-cpu"] { XCTAssertFalse(a.contains(part), "\(part) in \(a)") }
        // Never probed: neither the disk nor the disc may name another file of the Mac.
        XCTAssertEqual(a.components(separatedBy: "-drive ").dropFirst().filter { $0.contains("format=raw") }.count, 2)
        XCTAssertTrue(try arguments(b) { c, _ in c.oldMacSystem = .os9 }.contains("-rtc base=localtime"))
    }

    func testNetworkModesKeepTheirLimits() throws {
        let b = try make()
        XCTAssertTrue(try arguments(b) { c, _ in c.network.mode = .hostOnly }.contains("user,id=net0,restrict=on"))
        XCTAssertFalse(try arguments(b) { c, _ in c.network.mode = .none }.contains("netdev"))
        XCTAssertFalse(try arguments(b) { c, _ in c.network.mode = .gateway }.contains("netdev"))
        XCTAssertTrue(try arguments(b) { c, o in c.network.mode = .gateway; o.netdev = "stream,addr.type=unix" }.contains("-netdev stream,addr.type=unix,id=net0"))
    }

    func testStartsFromTheDiscUntilTheDiskIsPartitioned() throws {
        let b = try make()
        XCTAssertTrue(try b.loadConfig().oldMacNeedsDisc(in: b))
        let h = try FileHandle(forWritingTo: b.resolve("disk.img"))
        try h.write(contentsOf: Data("ER".utf8))
        XCTAssertTrue(try b.loadConfig().oldMacNeedsDisc(in: b), "a driver descriptor alone is no partition map")
        try h.seek(toOffset: 512)
        try h.write(contentsOf: Data("PM".utf8))
        try h.close()
        var c = try b.loadConfig()
        XCTAssertFalse(c.oldMacNeedsDisc(in: b))
        XCTAssertTrue(try arguments(b).contains("-boot order=c -"))
        func fromDisc(resume: Bool, requested: Bool) -> Bool {
            QEMUArguments.oldMacStartsFromDisc(c, bundle: b, resume: resume, requested: requested)
        }
        XCTAssertFalse(fromDisc(resume: false, requested: false))
        XCTAssertTrue(fromDisc(resume: false, requested: true))
        XCTAssertFalse(fromDisc(resume: true, requested: true))
        c.installMedia = nil
        XCTAssertFalse(fromDisc(resume: false, requested: true), "the drive is empty")
    }

    func testABlankDiskIsNotStartedFromTheDiscWhenResuming() throws {
        let b = try make(), c = try b.loadConfig()
        XCTAssertTrue(QEMUArguments.oldMacStartsFromDisc(c, bundle: b, resume: false, requested: false))
        XCTAssertFalse(QEMUArguments.oldMacStartsFromDisc(c, bundle: b, resume: true, requested: false))
    }

    /// The disc in the drive is no part of what a disposable run throws away.
    func testTheDiscStaysAfterADisposableRun() throws {
        let b = try make(), store = SnapshotStore(bundle: b), first = try b.loadConfig().installMedia
        let snapshot = try store.create(name: "before").id
        for disc in [try disc("Two.iso"), nil] {
            try b.changeDisc(to: disc)
            try store.restore(snapshot, access: .asNowAfterRun)
            XCTAssertEqual(try b.loadConfig().installMedia, disc?.path)
        }
        try store.restore(snapshot)
        XCTAssertEqual(try b.loadConfig().installMedia, first, "restoring one by hand brings its disc back")
    }

    func testAMissingDiscIsAnEmptyDrive() throws {
        let b = try make()
        try FileManager.default.removeItem(at: dir.appendingPathComponent("Mac.iso"))
        let c = try b.loadConfig()
        XCTAssertNoThrow(try c.validate(bundle: b))
        XCTAssertNil(c.oldMacDisc(in: b))
        XCTAssertFalse(c.oldMacNeedsDisc(in: b))
        let a = try arguments(b)
        XCTAssertTrue(a.contains("ide-cd,id=cdrom0,bus=ide.1,unit=0 "))
        XCTAssertFalse(a.contains("cd0,if"))
    }

    func testChangingTheDisc() throws {
        let b = try make(), second = try disc("Disc, 2.cdr")
        XCTAssertEqual(try b.changeDisc(to: second), dir.appendingPathComponent("Mac.iso").path)
        XCTAssertEqual(try b.loadConfig().installMedia, second.path)
        XCTAssertTrue(try arguments(b).contains("Disc,, 2.cdr"))
        try b.changeDisc(to: nil)
        XCTAssertNil(try b.loadConfig().installMedia)
        try Data([1]).write(to: b.qemuStateURL)
        XCTAssertThrowsError(try b.changeDisc(to: second), "suspended")
        XCTAssertNil(try b.loadConfig().installMedia)
    }

    func testRefusedDiscs() throws {
        let raw = try disc("raw.bin") { $0.replaceSubrange(0..<12, with: Data([0] + [UInt8](repeating: 0xFF, count: 10) + [0])) }
        XCTAssertThrowsError(try OldMacDisc.check(raw)) { XCTAssertTrue($0.localizedDescription.contains("2352")) }
        let dmg = try disc("It's.dmg") { $0.replaceSubrange($0.count - 512..<$0.count - 508, with: Data("koly".utf8)) }
        XCTAssertThrowsError(try OldMacDisc.check(dmg)) {
            XCTAssertTrue($0.localizedDescription.contains("hdiutil convert"))
            XCTAssertTrue($0.localizedDescription.contains("It'\\''s.dmg"))
        }
        XCTAssertThrowsError(try OldMacDisc.check(dir))
        XCTAssertThrowsError(try OldMacDisc.check(dir.appendingPathComponent("none.iso")))
        let other = dir.appendingPathComponent("other.iso")
        try Data(count: 40_000).write(to: other)
        XCTAssertNoThrow(try OldMacDisc.check(other))
        XCTAssertThrowsError(try OldMacDisc.checkInstaller(other))
    }

    func testValidationRefusesWhatOldMacsDoNotHave() throws {
        let b = try make(), good = try b.loadConfig()
        let changes: [(String, (inout VMConfig) -> Void)] = [
            ("processors", { $0.cpuCount = 2 }), ("3D", { $0.display.acceleration3D = true }), ("secure boot", { $0.features.secureBoot = true }),
            ("rosetta", { $0.features.rosetta = true }), ("nested", { $0.features.nestedVirtualization = true }),
            ("sound", { $0.features.sound = true }), ("microphone", { $0.features.microphone = true }), ("clipboard", { $0.features.clipboard = true }),
            ("seamless", { $0.features.coherence = true }), ("time", { $0.features.timeSync = true }), ("resize", { $0.display.autoResize = true }),
            ("share", { $0.shares = [.init(hostPath: "/tmp", name: "t")] }), ("grow", { $0.pendingDiskGrow = true }),
            ("read-only disk", { $0.disks[0].readOnly = true }), ("USB devices", { $0.features.usbConnect = .ask }),
            ("account", { $0.account = .init(fullName: "a", username: "a") }), ("backend", { $0.backend = .vz }),
            ("architecture", { $0.architecture = .aarch64 }), ("system", { $0.oldMacSystem = nil }), ("disks", { $0.disks += $0.disks + $0.disks }),
        ]
        XCTAssertNoThrow(try good.validate(bundle: b))
        for (what, change) in changes {
            var c = good
            change(&c)
            XCTAssertThrowsError(try c.validate(bundle: b), what)
        }
        var linux = VMConfig(name: "l", guestOS: .linux)
        linux.disks = [.init(path: "disk.img")]
        linux.backend = .qemu
        linux.architecture = .ppc
        XCTAssertThrowsError(try linux.validate())
    }

    func testAMissingEmulatorSaysWhatToDo() throws {
        let b = try make(), c = try b.loadConfig()
        XCTAssertThrowsError(try QEMUMachine.launchPlan(config: c, env: env, runtime: nil, base: [:])) {
            XCTAssertTrue($0.localizedDescription.contains("brew upgrade qemu"))
        }
    }
}
