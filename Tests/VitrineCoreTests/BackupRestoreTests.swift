import AppleArchive
import Foundation
import System
import XCTest
@testable import VitrineCore

final class BackupRestoreTests: XCTestCase {
    private var root: URL!
    private var library: URL!
    private let fm = FileManager.default
    private let password = "correct horse"

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-backup-restore-\(UUID())")
        library = root.appendingPathComponent("library")
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    // MARK: Helpers

    private func random(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
        return data
    }

    private func put(_ path: String, _ data: Data, in folder: URL) throws {
        let url = folder.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private var backup: URL { root.appendingPathComponent("work.vitrinebackup") }

    private func linux(_ change: (inout VMConfig) -> Void = { _ in }) -> VMConfig {
        var config = VMConfig(name: "work", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        config.disks = [.init(path: "disk.img")]
        change(&config)
        return config
    }

    /// A backup of these files with these settings, whatever they are: an export would refuse many of them.
    @discardableResult
    private func pack(_ config: VMConfig, files: [String: Data] = ["disk.img": Data("disk".utf8)], password: String? = nil,
                      settings: Data? = nil, manifest change: (inout BackupManifest) -> Void = { _ in }) throws -> URL {
        let folder = root.appendingPathComponent("package-\(UUID())")
        try put("config.json", try settings ?? JSONEncoder().encode(config), in: folder)
        for (path, data) in files { try put(path, data, in: folder) }
        var manifest = BackupManifest(created: Date(), vitrineVersion: "0.5.0", vmID: config.id, name: config.name, guestOS: config.guestOS.rawValue,
                                      architecture: config.effectiveArchitecture.rawValue, backend: config.effectiveBackend.rawValue,
                                      installedOS: nil, files: try (["config.json"] + files.keys.sorted()).map { try BackupArchive.file($0, in: folder) })
        change(&manifest)
        try? fm.removeItem(at: backup)
        fm.createFile(atPath: backup.path, contents: nil)
        let fd = open(backup.path, O_RDWR)
        defer { close(fd) }
        try BackupArchive.write(manifest: manifest, root: folder, to: fd, password: password)
        return backup
    }

    private func restore(_ name: String = "work", password: String? = nil, cancellation: BackupCancellation = .init(),
                         hooks: VMBackup.Hooks = .init(freeSpace: { _ in 1 << 40 }),
                         progress: (VMBackup.Progress) -> Void = { _ in }) throws -> VMBackup.Restored {
        try VMBackup.restore(backup, name: name, password: password, library: library, cancellation: cancellation, hooks: hooks, progress: progress)
    }

    private func names(_ url: URL) throws -> [String] { try fm.contentsOfDirectory(atPath: url.path).sorted() }

    private func assertRefused(_ words: String, _ message: String = "", password: String? = nil, hooks: VMBackup.Hooks = .init(freeSpace: { _ in 1 << 40 }),
                               file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertThrowsError(try restore(password: password, hooks: hooks), message, file: file, line: line) {
            XCTAssertTrue($0.localizedDescription.contains(words), "\(message): \($0.localizedDescription)", file: file, line: line)
        }
        XCTAssertEqual(try names(library), [], message, file: file, line: line)
    }

    private static let files = ["aux-storage.bin", "disk.img", "efivars.fd", "efivars.secureboot", "guest-account.secret", "hardware-model.bin",
                                "machine-identifier.bin", "nvram.bin", "tpm/state/permall", "tpm/tpm2-00.permall"]

    /// A VM with every kind of file, exported by the real export.
    private func exportVM(_ config: VMConfig, password: String? = nil) throws -> VMBundle {
        let bundle = try VMBundle.create(at: library.appendingPathComponent("original.vitrinevm"), config: config)
        for path in Self.files { try put(path, random(5000), in: bundle.url) }
        try put("disk.img", random(3 << 20), in: bundle.url)
        truncate(bundle.resolve("disk.img").path, 300 << 20)
        try VMBackup.export(bundle, to: backup, password: password, vitrineVersion: "0.5.0", library: library, cancellation: .init(),
                            hooks: .init(freeSpace: { _ in 1 << 40 }), progress: { _ in })
        return bundle
    }

    // MARK: Round trip and identity

    func testRoundTripKeepsEverything() throws {
        for password in [nil, password] {
            let config = linux {
                $0.name = "Debian Box"
                $0.notes = "one\n\ttwo"
                $0.network.portForwards = [.init(hostPort: 2222, guestPort: 22)]
                $0.features.disposable = true
                $0.account = .init(fullName: "Ann Example", username: "ann")
                $0.disks[0].caching = .fast
            }
            let source = try exportVM(config, password: password)
            let elsewhere = root.appendingPathComponent("elsewhere.vitrinevm")
            try fm.moveItem(at: source.url, to: elsewhere)

            var steps: [VMBackup.Progress] = []
            let restored = try restore("copy", password: password) { steps.append($0) }
            XCTAssertEqual(restored.notes, [.portForwardsKept(config.network.portForwards)])
            let bundle = restored.bundle
            XCTAssertEqual(try names(library), ["copy.vitrinevm"])
            XCTAssertFalse(bundle.isLocked)
            XCTAssertFalse(bundle.isInstalling)
            XCTAssertEqual(try names(bundle.url).filter { $0 != "run.lock" }, ["aux-storage.bin", "config.json", "disk.img", "efivars.fd", "efivars.secureboot",
                "guest-account.secret", "hardware-model.bin", "machine-identifier.bin", "nvram.bin", "tpm"])
            for path in Self.files {
                XCTAssertTrue(fm.contentsEqual(atPath: bundle.resolve(path).path, andPath: elsewhere.appendingPathComponent(path).path), path)
            }
            var info = stat()
            XCTAssertEqual(stat(bundle.resolve("disk.img").path, &info), 0)
            XCTAssertEqual(info.st_size, 300 << 20)
            XCTAssertLessThan(info.st_blocks * 512, 10 << 20)

            // Everything but the name; the disk still announces the host name it had.
            var expected = config
            expected.name = "copy"
            expected.guestHostname = "debian-box"
            XCTAssertEqual(try bundle.loadConfig(), expected)

            var stages: [VMBackup.Progress.Stage] = []
            for (step, next) in zip(steps, steps.dropFirst()) where step.stage == next.stage { XCTAssertLessThanOrEqual(step.fraction, next.fraction) }
            for step in steps where stages.last != step.stage { stages.append(step.stage) }
            XCTAssertEqual(stages, [.preparing, .writing, .checking])
            XCTAssertEqual(steps.last?.fraction, 1)
            for url in [bundle.url, elsewhere, backup] { try fm.removeItem(at: url) }
        }
    }

    func testNewIdentityWhenOriginalExists() throws {
        let config = linux { $0.name = "Debian Box" }
        let source = try exportVM(config)
        func assertNewIdentity(_ name: String, _ message: String) throws {
            let restored = try restore(name)
            let new = try restored.bundle.loadConfig()
            XCTAssertEqual(restored.notes, [.newIdentity], message)
            XCTAssertNotEqual(new.id, config.id, message)
            XCTAssertNotEqual(new.network.macAddress, config.network.macAddress, message)
            XCTAssertEqual(new.dhcpHostname, "debian-box", message)
            XCTAssertFalse(fm.fileExists(atPath: restored.bundle.machineIdentifierURL.path), message)
            XCTAssertTrue(fm.contentsEqual(atPath: restored.bundle.hardwareModelURL.path, andPath: source.hardwareModelURL.path), message)
            var expected = config
            (expected.id, expected.name, expected.guestHostname, expected.network.macAddress) = (new.id, name, "debian-box", new.network.macAddress)
            XCTAssertEqual(new, expected, message)
        }
        try assertNewIdentity("one", "an ordinary VM")
        try put("state.vzvmsave", Data("ram".utf8), in: source.url)
        try assertNewIdentity("two", "suspended")
        try fm.removeItem(at: source.savedStateURL)
        // Another process is still creating it.
        try put(".installing", Data(), in: source.url)
        try source.acquireRunLock(role: .operation)
        try assertNewIdentity("three", "unfinished")
        source.releaseRunLock()
        try fm.removeItem(at: source.installingMarkerURL)
        // Written by a newer Vitrine: all but the id may look different.
        try Data(#"{"version": 99, "id": "\#(config.id)"}"#.utf8).write(to: source.configURL)
        try assertNewIdentity("four", "newer")
    }

    func testKeepsIdentityOtherwise() throws {
        let config = linux()
        try pack(config, files: ["disk.img": Data("disk".utf8), "machine-identifier.bin": Data("machine".utf8)])
        // Another VM, folders that are no VMs, a link to nothing, and what a crashed restore of the same backup left.
        try VMBundle.create(at: library.appendingPathComponent("other.vitrinevm"), config: linux())
        try fm.createSymbolicLink(at: library.appendingPathComponent("link.vitrinevm"), withDestinationURL: root.appendingPathComponent("nowhere"))
        let left = try VMBundle.create(at: library.appendingPathComponent("left.vitrinevm"), config: config)
        try put(".installing", Data(), in: left.url)
        try put("empty.vitrinevm/run.lock", Data(), in: library)
        try put("folder/config.json", try JSONEncoder().encode(config), in: library)
        // What a crash left can stay unreadable for ever: no reason to wait.
        let restored = try restore(hooks: .init(freeSpace: { _ in 1 << 40 }, beforeLookingAgain: { XCTFail("waited") }))
        XCTAssertEqual(restored.notes, [])
        XCTAssertEqual(try restored.bundle.loadConfig().id, config.id)
        XCTAssertEqual(try restored.bundle.loadConfig().network.macAddress, config.network.macAddress)
        XCTAssertEqual(try Data(contentsOf: restored.bundle.machineIdentifierURL), Data("machine".utf8))
    }

    func testSettingsThatCantBeRead() throws {
        let config = linux()
        try pack(config)
        for (other, isOriginal) in [(linux(), false), (config, true)] {
            let bundle = try VMBundle.create(at: library.appendingPathComponent("other.vitrinevm"), config: other)
            let aside = bundle.url.appendingPathComponent("aside")
            // Away for a moment, as while a snapshot is restored: looked at again.
            var looks = 0
            var hooks = VMBackup.Hooks(freeSpace: { _ in 1 << 40 })
            hooks.lock = { fd in
                XCTAssertEqual(rename(bundle.configURL.path, aside.path), 0)
                return flock(fd, LOCK_EX | LOCK_NB)
            }
            hooks.beforeLookingAgain = {
                looks += 1
                if looks == 2 { XCTAssertEqual(rename(aside.path, bundle.configURL.path), 0) }
            }
            var restored = try restore(hooks: hooks)
            XCTAssertEqual(looks, 2)
            XCTAssertEqual(restored.notes, isOriginal ? [.newIdentity] : [])
            try fm.removeItem(at: restored.bundle.url)

            // It stays unreadable: that may be the original.
            try fm.moveItem(at: bundle.configURL, to: aside)
            restored = try restore()
            XCTAssertEqual(restored.notes, [.newIdentity])
            XCTAssertNotEqual(try restored.bundle.loadConfig().id, config.id)
            try fm.removeItem(at: restored.bundle.url)
            try Data("{".utf8).write(to: bundle.configURL)
            restored = try restore()
            XCTAssertEqual(restored.notes, [.newIdentity])
            for url in [restored.bundle.url, bundle.url] { try fm.removeItem(at: url) }
        }
    }

    func testWaitingForTheIdentityLock() throws {
        try pack(linux())
        let fd = open(library.path, O_RDONLY)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        try assertRefused("another restore", hooks: .init(freeSpace: { _ in 1 << 40 }, identityWait: 0.2))
        let cancellation = BackupCancellation()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { cancellation.cancel() }
        let start = Date()
        XCTAssertThrowsError(try restore(cancellation: cancellation, hooks: .init(freeSpace: { _ in 1 << 40 }, identityWait: 5))) {
            XCTAssertEqual($0 as? VitrineError, .cancelled)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(try names(library), [])
    }

    /// The same backup twice at the same time: exactly one VM keeps the identity.
    func testTwoRestoresAtOnce() throws {
        let config = linux()
        try pack(config)
        // The first is complete but still hidden when the second starts and ends.
        var second: VMBackup.Restored?
        let first = try restore("first", hooks: .init(freeSpace: { _ in 1 << 40 }, beforeFinish: { bundle in
            XCTAssertTrue(bundle.isInstalling)
            XCTAssertTrue(bundle.isLocked)
            second = try self.restore("second")
        }))
        XCTAssertEqual(first.notes, [])
        XCTAssertEqual(second?.notes, [.newIdentity])
        for name in ["first", "second"] { try fm.removeItem(at: library.appendingPathComponent("\(name).vitrinevm")) }

        // In the last rounds without locks: then possibly none keeps it, but never two.
        for round in 0..<10 {
            DispatchQueue.concurrentPerform(iterations: 6) { index in
                var hooks = VMBackup.Hooks(freeSpace: { _ in 1 << 40 })
                if round >= 5 { hooks.lock = { _ in errno = ENOTSUP; return -1 } }
                do { _ = try self.restore("vm\(index)", hooks: hooks) } catch { XCTFail("\(error)") }
            }
            let ids = try (0..<6).map { try VMBundle(url: library.appendingPathComponent("vm\($0).vitrinevm")).loadConfig().id }
            XCTAssertEqual(Set(ids).count, 6, "round \(round)")
            if round < 5 { XCTAssertEqual(ids.filter { $0 == config.id }.count, 1, "round \(round)") }
            for name in try names(library) { try fm.removeItem(at: library.appendingPathComponent(name)) }
        }
    }

    // MARK: Untrusted settings

    func testLeavesOutShares() throws {
        try pack(linux { $0.shares = [.init(hostPath: "/", name: "root"), .init(hostPath: "~/Documents", name: "a\u{1B}[2J\nb")] })
        let restored = try restore()
        XCTAssertEqual(try restored.bundle.loadConfig().shares, [])
        XCTAssertEqual(restored.notes, [.sharesLeftOut(["root", "a[2Jb"])])
    }

    func testLeavesOutOutsideFiles() throws {
        let files = ["disk.img", "data.img", "seed.iso", "media/setup.iso", "vmlinuz", "initrd"].reduce(into: [:]) { $0[$1] = Data($1.utf8) }
        let config = linux {
            $0.disks += [.init(path: "/dev/disk0", readOnly: true), .init(path: "data.img", readOnly: true), .init(path: "../other.vitrinevm/disk.img", readOnly: true)]
            $0.extraMedia = ["seed.iso", "~/x.iso"]
            $0.installMedia = "/etc/passwd"
            $0.driverMedia = "media/setup.iso"
            $0.boot = .kernel(kernel: "vmlinuz", initrd: "initrd", commandLine: "console=hvc0 root=/dev/vda1")
        }
        try pack(config, files: files)
        let restored = try restore()
        XCTAssertEqual(restored.notes, [.externalFilesLeftOut(["/dev/disk0", "../other.vitrinevm/disk.img", "/etc/passwd", "~/x.iso"])])
        let taken = try restored.bundle.loadConfig()
        XCTAssertEqual(taken.disks, [.init(path: "disk.img"), .init(path: "data.img", readOnly: true)])
        XCTAssertEqual([taken.extraMedia, [taken.installMedia ?? "none"], [taken.driverMedia ?? "none"]], [["seed.iso"], ["none"], ["media/setup.iso"]])
        XCTAssertEqual(taken.boot, config.boot)
        for (path, data) in files { XCTAssertEqual(try Data(contentsOf: restored.bundle.resolve(path)), data) }
        try fm.removeItem(at: restored.bundle.url)

        // The VM can't work without these.
        for path in ["/dev/disk0", "~/disk.img", "../x/disk.img", "./disk.img", "a/../disk.img", "/\u{301}etc/passwd"] {
            try pack(linux { $0.disks.append(.init(path: path)) })
            try assertRefused("not in a backup", "writable \(path)")
            try pack(linux { $0.disks.insert(.init(path: path, readOnly: true), at: 0) })
            try assertRefused("not in a backup", "first \(path)")
            try pack(linux { $0.boot = .kernel(kernel: path, initrd: nil, commandLine: "") })
            try assertRefused("not in a backup", "kernel \(path)")
            try pack(linux { $0.boot = .kernel(kernel: "disk.img", initrd: path, commandLine: "") })
            try assertRefused("not in a backup", "initrd \(path)")
        }
        // Inside, but not one of its files.
        for path in ["missing.img", "Disk.img", "config.json", "Config.json", "guest-account.secret", "run.lock", "tpm/x", "snapshots/x", ".restore-1/x"] {
            try pack(linux { $0.disks.append(.init(path: path, readOnly: true)) })
            try assertRefused("isn't one of its files", path)
            try pack(linux { $0.installMedia = path })
            try assertRefused("isn't one of its files", path)
        }
    }

    func testRefusesInvalidSettings() throws {
        let disk = ["disk.img": Data("disk".utf8)]
        func refuse(_ words: String, _ name: String, files: [String: Data] = [:], _ change: (inout VMConfig) -> Void) throws {
            try pack(linux(change), files: disk.merging(files) { $1 })
            try assertRefused(words, name)
        }
        try refuse("comma", "initrd", files: ["k": Data(), "i,": Data(), "etc": Data()]) { $0.boot = .kernel(kernel: "k", initrd: "i,", commandLine: "") }
        try refuse("change commandLine", "control character") { $0.boot = .kernel(kernel: "disk.img", initrd: nil, commandLine: "a\nb") }
        try refuse("invalid name", "line break", files: ["a\nb": Data()]) { $0.disks.append(.init(path: "a\nb")) }
        try refuse("display size", "wide") { $0.display.widthPixels = .max }
        try refuse("display size", "high") { $0.display.heightPixels = 20000 }
        try refuse("display size", "ppi") { $0.display.pixelsPerInch = 0 }
        try refuse("640", "small") { $0.display.widthPixels = -1 }
        try refuse("cpuCount", "no CPUs") { $0.cpuCount = 0 }
        try refuse("at least", "no memory") { $0.memoryMiB = 0 }
        try refuse("at least one disk", "no disk") { $0.disks = []; $0.installMedia = "disk.img" }
        try refuse("change network.macAddress", "group") { $0.network.macAddress = "ff:ff:ff:ff:ff:ff" }
        try refuse("six hex pairs", "odd and malformed") { $0.network.macAddress = "ff:zz" }
        try refuse("MAC", "QEMU option") { $0.network.macAddress = "52:54:00:aa:bb:cc,x=y" }
        try refuse("username", "option") { $0.account = .init(fullName: "", username: "-oProxyCommand=x") }
        try refuse("user name", "long") { $0.account = .init(fullName: "", username: String(repeating: "a", count: 300)) }

        // Files that no export writes. Some file systems take "ſ" for an "s".
        for path in ["x", "tpm", "drivers.iso", "agent.token", "cache/x", "vitrine.log", "state.vzvmsave", ".installing", "snapshots/x", "disposable-session.json"] {
            try pack(linux(), files: disk.merging([path: Data("x".utf8)]) { $1 })
            try assertRefused(["x", "tpm", "drivers.iso"].contains(path) ? "doesn't belong" : "uses itself", path)
        }
        for path in ["agent.token", "Agent.Token", "cache/x", ".installing", "disposable-session.json", "di\u{17F}po\u{17F}able-session.json"] {
            try pack(linux { $0.disks.append(.init(path: path)) }, files: disk.merging([path: Data("x".utf8)]) { $1 })
            try assertRefused("uses itself", path)
        }

        // The description and the settings.
        try pack(linux()) { $0.vmID = UUID() }
        try assertRefused("don't match", "id")
        try pack(linux()) { $0.guestOS = "windows" }
        try assertRefused("don't match", "guest")
        try pack(linux(), settings: Data("{}".utf8))
        try assertRefused("missing", "unreadable")
        try pack(linux(), settings: Data(count: 2 << 20))
        try assertRefused("backup is damaged: config.json is too large", "size")
        try pack(linux()) { $0.files.removeFirst() }
        try assertRefused("no settings", "none")
    }

    func testReplacesWhatReachesThisMac() throws {
        func config(_ change: (inout VMConfig) -> Void) throws -> (VMConfig, [VMBackup.Note]) {
            try pack(linux(change))
            let restored = try restore()
            defer { try? fm.removeItem(at: restored.bundle.url) }
            return (try restored.bundle.loadConfig(), restored.notes)
        }
        var (taken, notes) = try config {
            $0.backend = .qemu
            $0.features.microphone = true; $0.features.startWithVitrine = true; $0.features.usbConnect = .connect; $0.features.gdbPort = 1234
        }
        XCTAssertFalse(taken.features.microphone || taken.features.startWithVitrine)
        XCTAssertEqual(taken.features.usbConnect, .ask)
        XCTAssertNil(taken.features.gdbPort)
        XCTAssertEqual(notes, [.turnedOff([.microphone, .startWithVitrine, .connectNewUSBDevices, .gdbPort])])

        try pack(linux { $0.cpuCount = 64; $0.memoryMiB = 1 << 30 })
        let restored = try restore(hooks: .init(freeSpace: { _ in 1 << 40 }, hostCPUs: 8, hostMemoryMiB: 16384))
        XCTAssertEqual(try restored.bundle.loadConfig().cpuCount, 8)
        XCTAssertEqual(try restored.bundle.loadConfig().memoryMiB, 16384)
        XCTAssertEqual(restored.notes, [.cpusReduced(from: 64, to: 8), .memoryReduced(fromMiB: 1 << 30, toMiB: 16384)])
        try fm.removeItem(at: restored.bundle.url)

        // Text for display and for lookups.
        (taken, notes) = try config {
            $0.name = "Box\u{1B}"; $0.guestHostname = "evil\nhost"
            $0.installedOS = "Linux\u{202E}\u{7}\n1"; $0.notes = "a\u{1B}\n" + String(repeating: "x", count: 200_000)
        }
        XCTAssertEqual([taken.name, taken.dhcpHostname, taken.installedOS], ["work", "box", "Linux1"])
        XCTAssertTrue(taken.notes.hasPrefix("a\nx"))
        XCTAssertEqual(taken.notes.count, 100_000)
    }

    /// A restored VM never has more network than before.
    func testNetworks() throws {
        let local = [VMConfig.PortForward(hostPort: 8080, guestPort: 80), .init(proto: .udp, hostAddress: "::1", hostPort: 53, guestPort: 53)]
        let open = ["0.0.0.0", "::", "192.168.1.2", "127.0.0.1,guestfwd=x"].map { VMConfig.PortForward(hostAddress: $0, hostPort: 1, guestPort: 1) }
        func check(_ mode: VMConfig.NetworkConfig.Mode, internet: Bool? = nil, forwards: [VMConfig.PortForward] = [], becomes: VMConfig.NetworkConfig.Mode,
                   _ expected: [VMBackup.Note], line: UInt = #line) throws {
            try pack(linux {
                $0.network.mode = mode; $0.network.networkName = "lab"; $0.network.bridgeInterface = "en0"; $0.network.fixedIPv4 = "10.0.0.2"
                $0.network.portForwards = forwards
            }) { $0.networkGivesInternet = internet }
            let restored = try restore()
            defer { try? fm.removeItem(at: restored.bundle.url) }
            let taken = try restored.bundle.loadConfig().network
            XCTAssertEqual(taken.mode, becomes, line: line)
            XCTAssertEqual([taken.networkName, taken.bridgeInterface, taken.fixedIPv4], [nil, nil, nil], line: line)
            XCTAssertEqual(taken.portForwards, becomes == .none ? [] : forwards.filter(local.contains), line: line)
            XCTAssertEqual(restored.notes, expected, line: line)
        }
        try check(.network, internet: true, becomes: .nat, [.networkReplaced(.network, name: "lab", by: .nat)])
        try check(.network, internet: false, becomes: .none, [.networkReplaced(.network, name: "lab", by: .none)])
        try check(.network, becomes: .none, [.networkReplaced(.network, name: "lab", by: .none)])
        try check(.bridged, becomes: .nat, [.networkReplaced(.bridged, name: "en0", by: .nat)])
        for mode in [VMConfig.NetworkConfig.Mode.nat, .hostOnly, .none] { try check(mode, internet: true, becomes: mode, []) }

        // Behind its gateway a VM is as limited as before.
        let gateway = VMConfig.NetworkConfig.Gateway(route: .allowlist, allow: ["example.com"])
        try pack(linux { $0.network.mode = .gateway; $0.network.gateway = gateway })
        let limited = try restore()
        XCTAssertEqual(try limited.bundle.loadConfig().network.gateway, gateway)
        XCTAssertEqual(try limited.bundle.loadConfig().network.mode, .gateway)
        XCTAssertEqual(limited.notes, [])
        try fm.removeItem(at: limited.bundle.url)
        XCTAssertThrowsError(try { try pack(linux { $0.network.mode = .gateway }); _ = try restore() }(), "a gateway without settings")
        let tunnel = VMConfig.NetworkConfig.Gateway(wireguard: .init(
            address: "10.9.0.2", dns: ["10.9.0.1"], publicKey: Data(repeating: 7, count: 32).base64EncodedString(), endpoint: "vpn.example.com:1"))
        try pack(linux { $0.network.mode = .gateway; $0.network.gateway = tunnel; $0.features.timeZone = "Asia/Tokyo" })
        let second = try restore()
        let tunneled = try second.bundle.loadConfig()
        try fm.removeItem(at: second.bundle.url)
        XCTAssertEqual(tunneled.network.gateway, tunnel)
        XCTAssertEqual(tunneled.features.timeZone, "Asia/Tokyo")

        try check(.nat, forwards: local + open, becomes: .nat, [.portForwardsKept(local), .portForwardsLeftOut(open)])
        try check(.network, internet: true, forwards: local, becomes: .nat, [.networkReplaced(.network, name: "lab", by: .nat), .portForwardsKept(local)])
        try check(.network, internet: false, forwards: local + open, becomes: .none,
                  [.networkReplaced(.network, name: "lab", by: .none), .portForwardsLeftOut(local + open)])
        try check(.none, forwards: local, becomes: .none, [.portForwardsLeftOut(local)])
    }

    /// Whether a named network had internet comes from the library the VM is in.
    func testExportRecordsTheNetwork() throws {
        func recorded(_ networks: String?, mode: VMConfig.NetworkConfig.Mode = .network) throws -> Bool? {
            let file = library.appendingPathComponent("networks.json")
            try? fm.removeItem(at: file)
            if let networks { try Data(networks.utf8).write(to: file) }
            try? fm.removeItem(at: backup)
            let source = try exportVM(linux { $0.network.mode = mode; $0.network.networkName = "lab" })
            try fm.removeItem(at: source.url)
            return try BackupArchive.readManifest(backup, password: nil).networkGivesInternet
        }
        let other = #"{"name": "other", "kind": "shared"}"#
        XCTAssertEqual(try recorded(#"[\#(other), {"name": "lab", "kind": "shared", "dhcp": true}]"#), true)
        XCTAssertEqual(try recorded(#"[\#(other), {"name": "lab", "kind": "hostOnly"}]"#), false)
        XCTAssertNil(try recorded(#"[\#(other)]"#))
        XCTAssertNil(try recorded(#"[{"name": "lab", "kind": "something new"}]"#))
        XCTAssertNil(try recorded("{"))
        XCTAssertNil(try recorded(nil))
        XCTAssertNil(try recorded(#"[{"name": "lab", "kind": "shared"}]"#, mode: .nat))
    }

    /// A file from before the field was there.
    func testManifestWithoutTheNetwork() throws {
        let json = #"{"version": 1, "created": "2026-12-23T00:00:00Z", "vitrineVersion": "0.5.0", "vmID": "\#(UUID())", "name": "a", "guestOS": "linux", "architecture": "aarch64", "backend": "vz", "files": []}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertNil(try decoder.decode(BackupManifest.self, from: Data(json.utf8)).networkGivesInternet)
    }

    /// What a restore refuses, an export refuses for the same reason, before anything is made.
    func testExportRefusesWhatRestoreRefuses() throws {
        func check(_ words: String, _ name: String, files: [String] = [], _ change: (inout VMConfig) -> Void) throws {
            let config = linux(change)
            let contents = (["disk.img"] + files).reduce(into: [:]) { $0[$1] = Data($1.utf8) }
            let bundle = try VMBundle.create(at: root.appendingPathComponent("\(UUID()).vitrinevm"), config: config)
            for (path, data) in contents { try put(path, data, in: bundle.url) }
            for path in ["vitrine.log", "cache/other"] where contents[path] == nil { try put(path, Data(), in: bundle.url) }
            try pack(config, files: contents)
            var restoring = "", exporting = ""
            XCTAssertThrowsError(try restore(), name) { restoring = $0.localizedDescription }
            let target = root.appendingPathComponent("refused.vitrinebackup")
            XCTAssertThrowsError(try VMBackup.export(bundle, to: target, password: nil, vitrineVersion: "", library: library, cancellation: .init(),
                                                     hooks: .init(freeSpace: { _ in 1 << 40 }, beforeClones: { XCTFail("cloned: \(name)") }), progress: { _ in }), name) {
                exporting = $0.localizedDescription
            }
            XCTAssertTrue(restoring.contains(words), "\(name): \(restoring)")
            XCTAssertEqual(exporting, restoring, name)
            try? fm.removeItem(at: target)
            XCTAssertEqual(try names(library), [], name)
        }
        try check("not in a backup", "first disk") { $0.disks.insert(.init(path: "/dev/disk0", readOnly: true), at: 0) }
        for path in ["cache/x", "transfer/x", "vitrine.log", "Console.log", ".unpacked", ".unpacked/x"] {
            try check("uses itself", path, files: [path]) { $0.disks.append(.init(path: path)) }
        }
        try check("comma", "initrd", files: ["a,b"]) { $0.boot = .kernel(kernel: "disk.img", initrd: "a,b", commandLine: "") }
        try check("command line", "control character") { $0.boot = .kernel(kernel: "disk.img", initrd: nil, commandLine: "a\u{1}") }
        try check("command line", "long") { $0.boot = .kernel(kernel: "disk.img", initrd: nil, commandLine: String(repeating: "a", count: 4097)) }
        try check("display size", "display") { $0.display.widthPixels = 20000 }
        try check("640", "small display") { $0.display.widthPixels = 1 }
        try check("MAC", "MAC") { $0.network.macAddress = "01:00:00:00:00:00" }
        try check("doesn't belong to the VM", "a file where the TPM's folder is", files: ["tpm"]) { _ in }
    }

    /// The name that a restore gives the settings in between is gone by the time anybody reads the message.
    func testNamesTheSettingsOfTheBackup() throws {
        try pack(linux(), settings: Data("{ no JSON".utf8))
        XCTAssertThrowsError(try restore()) {
            XCTAssertTrue($0.localizedDescription.hasSuffix(" in the backup's config.json"), $0.localizedDescription)
            XCTAssertFalse($0.localizedDescription.contains(".unpacked"), $0.localizedDescription)
        }
    }

    // MARK: Sizes of the disks

    func testDisksBeyondTheLimit() throws {
        let bundle = try VMBundle.create(at: library.appendingPathComponent("original.vitrinevm"), config: linux())
        try put("disk.img", Data("disk".utf8), in: bundle.url)
        func export() throws {
            try? fm.removeItem(at: backup)
            try VMBackup.export(bundle, to: backup, password: nil, vitrineVersion: "", library: library, cancellation: .init(),
                                hooks: .init(freeSpace: { _ in 1 << 40 }), progress: { _ in })
        }
        let limit = BackupArchive.maximumFileSize
        XCTAssertEqual(truncate(bundle.resolve("disk.img").path, off_t(limit) + 1), 0)
        XCTAssertThrowsError(try export()) { XCTAssertEqual($0 as? BackupError, .diskTooLarge("disk.img", size: limit + 1)) }
        XCTAssertFalse(fm.fileExists(atPath: backup.path))
        // The largest one comes back.
        XCTAssertEqual(truncate(bundle.resolve("disk.img").path, off_t(limit)), 0)
        try export()
        XCTAssertEqual(DiskImage.virtualSize(of: try restore("copy").bundle.resolve("disk.img")), limit)

        // Of a backup that Vitrine didn't make, the description is enough.
        for size in [limit + 1, .max] {
            try? fm.removeItem(at: library.appendingPathComponent("copy.vitrinevm"))
            try pack(linux()) { $0.files[1].virtualSize = size }
            XCTAssertThrowsError(try BackupArchive.readManifest(backup, password: nil)) {
                guard case .diskTooLarge("disk.img", _)? = $0 as? BackupError else { return XCTFail("\($0)") }
                XCTAssertTrue($0.localizedDescription.contains("64 TB"), $0.localizedDescription)
            }
            XCTAssertThrowsError(try restore("copy"))
            XCTAssertEqual(try names(library), ["original.vitrinevm"])
        }
    }

    /// An ASIF image is a small file, whatever the size of the disk in it.
    func testSizeOfADiskInAnImage() throws {
        let bundle = try VMBundle.create(at: root.appendingPathComponent("original.vitrinevm"), config: linux())
        guard try DiskImage.create(at: bundle.resolve("disk.img"), sizeBytes: 8 << 30, format: .asif) == .asif else { throw XCTSkip("no ASIF here") }
        try VMBackup.export(bundle, to: backup, password: nil, vitrineVersion: "", library: library, cancellation: .init(),
                            hooks: .init(freeSpace: { _ in 1 << 40 }), progress: { _ in })
        let manifest = try BackupArchive.readManifest(backup, password: nil)
        XCTAssertEqual(manifest.files.first { $0.path == "disk.img" }?.virtualSize, 8 << 30)
        XCTAssertNil(manifest.files.first { $0.path == "config.json" }?.virtualSize)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(VMBackup.sizeWithFullDisks(of: manifest, in: library)), 8 << 30)
        XCTAssertEqual(DiskImage.virtualSize(of: try restore("copy").bundle.resolve("disk.img")), 8 << 30)

        // One that says less than there is.
        try fm.removeItem(at: library.appendingPathComponent("copy.vitrinevm"))
        let image = try Data(contentsOf: bundle.resolve("disk.img"))
        try pack(linux(), files: ["disk.img": image]) { $0.files[1].virtualSize = 4 << 30 }
        try assertRefused("larger than its description says")
    }

    /// On some Macs macOS may not be able to read an image that it can read on others.
    func testSizeOfADiskThatCannotBeRead() throws {
        let image = Data("shdw and more".utf8)
        let bundle = try VMBundle.create(at: root.appendingPathComponent("original.vitrinevm"), config: linux())
        try put("disk.img", image, in: bundle.url)
        func hooks(_ size: UInt64?, beforeClones: @escaping () throws -> Void = {}) -> VMBackup.Hooks {
            .init(freeSpace: { _ in 1 << 40 }, beforeClones: beforeClones, supportsASIF: true, virtualSize: { _ in size })
        }
        func export(_ hooks: VMBackup.Hooks) throws {
            try VMBackup.export(bundle, to: backup, password: nil, vitrineVersion: "", library: library, cancellation: .init(), hooks: hooks, progress: { _ in })
        }
        XCTAssertThrowsError(try export(hooks(nil) { XCTFail("cloned") })) { XCTAssertEqual($0 as? BackupError, .diskSizeUnknown("disk.img")) }
        XCTAssertFalse(fm.fileExists(atPath: backup.path))
        XCTAssertFalse(bundle.isLocked)

        // What was exported can be restored where the size can be read, and where it can't.
        try export(hooks(8 << 30))
        for size in [8 << 30, nil] as [UInt64?] {
            XCTAssertNoThrow(try restore(hooks: hooks(size)))
            try? fm.removeItem(at: library.appendingPathComponent("work.vitrinevm"))
        }
        // No export leaves the size out, so whoever did wanted it not to be shown.
        for size in [8 << 30, 1, nil] as [UInt64?] {
            try pack(linux(), files: ["disk.img": image])
            try assertRefused("doesn't say how large the disk disk.img is", hooks: hooks(size))
        }
    }

    func testSizeWithFullDisks() {
        func full(_ files: BackupManifest.File...) -> UInt64? {
            let manifest = BackupManifest(created: Date(), vitrineVersion: "", vmID: UUID(), name: "", guestOS: "linux", architecture: "aarch64",
                                          backend: "vz", installedOS: nil, files: files)
            return VMBackup.sizeWithFullDisks(of: manifest, in: library)
        }
        XCTAssertEqual(full(.init(path: "disk.img", size: 64 << 30, dataBytes: 5 << 20)), 64 << 30)
        XCTAssertEqual(full(.init(path: "a", size: 64 << 30, dataBytes: 5 << 20), .init(path: "b", size: 6 << 20, dataBytes: 6 << 20, virtualSize: 32 << 30)), 96 << 30)
        // Not worth mentioning.
        XCTAssertNil(full(.init(path: "disk.img", size: 64 << 30, dataBytes: 62 << 30)))
        XCTAssertNil(full(.init(path: "disk.img", size: 1 << 20, dataBytes: 1 << 10)))
        XCTAssertNil(full())
    }

    // MARK: Guests

    func testWindowsShaped() throws {
        var config = VMConfig(name: "win", guestOS: .windows, cpuCount: 1, memoryMiB: 4096)
        config.backend = .qemu
        config.architecture = .x86_64
        config.features.secureBoot = true
        config.disks = [.init(path: "disk.img", interface: .nvme)]
        config.driverMedia = "drivers.iso"
        config.account = .init(fullName: "Ann", username: "Ann")
        try checkGuest(config, files: ["disk.img", "drivers.iso", "efivars.fd", "efivars.secureboot", "tpm/tpm2-00.permall", "guest-account.secret"])
    }

    func testMacShaped() throws {
        var config = VMConfig(name: "mac", guestOS: .macOS, cpuCount: 1, memoryMiB: 4096)
        config.disks = [.init(path: "disk.img")]
        config.installedOS = "macOS 27.2 (27C100)"
        config.account = .init(fullName: "Ann", username: "ann")
        try checkGuest(config, files: ["disk.img", "aux-storage.bin", "hardware-model.bin", "machine-identifier.bin", "guest-account.secret"])
    }

    /// Exported, restored, and as Vitrine would check it before a start.
    private func checkGuest(_ config: VMConfig, files: [String]) throws {
        let source = try VMBundle.create(at: library.appendingPathComponent("source.vitrinevm"), config: config)
        for path in files { try put(path, random(3000), in: source.url) }
        try VMBackup.export(source, to: backup, password: password, vitrineVersion: "0.5.0", library: library, cancellation: .init(),
                            hooks: .init(freeSpace: { _ in 1 << 40 }), progress: { _ in })
        let elsewhere = root.appendingPathComponent("elsewhere.vitrinevm")
        try fm.moveItem(at: source.url, to: elsewhere)
        let restored = try restore(config.name, password: password)
        XCTAssertEqual(restored.notes, [])
        let bundle = restored.bundle, taken = try bundle.loadConfig()
        XCTAssertEqual(taken, config)
        XCTAssertNoThrow(try taken.validate(bundle: bundle))
        func mode(_ url: URL) throws -> Int? { try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        XCTAssertEqual(try mode(bundle.url), 0o700)
        for path in files {
            XCTAssertTrue(fm.contentsEqual(atPath: bundle.resolve(path).path, andPath: elsewhere.appendingPathComponent(path).path), path)
            XCTAssertEqual(try mode(bundle.resolve(path)), 0o600, path)
        }
        if files.contains(where: { $0.hasPrefix("tpm/") }) { XCTAssertEqual(try mode(bundle.tpmStateDirectory), 0o700) }
    }

    /// Fails for a setting that was added later: decide in `VMBackup.Reviewed` whether a stranger's VM may
    /// have it, then add it here.
    func testEveryConfigPropertyWasConsidered() throws {
        func labels(_ value: Any) -> Set<String> { Set(Mirror(reflecting: value).children.compactMap(\.label)) }
        XCTAssertEqual(labels(linux()), ["version", "id", "name", "guestOS", "cpuCount", "memoryMiB", "disks", "shares", "network", "display", "features",
            "account", "installedOS", "boot", "installMedia", "backend", "architecture", "extraMedia", "driverMedia", "notes", "pendingDiskGrow",
            "windowsSetupOffline", "windowsSetupAgentSeen", "windows3DDriverRemovalPending", "windows3DDriverRemoved", "windows3DDriverRemovalFailure",
            "guestHostname", "virtualizationHardware", "oldMacSystem"])
        XCTAssertEqual(labels(VMConfig.DiskConfig(path: "x")), ["path", "readOnly", "interface", "caching"])
        XCTAssertEqual(labels(VMConfig.NetworkConfig()), ["mode", "networkName", "bridgeInterface", "fixedIPv4", "gateway", "macAddress", "portForwards"])
        XCTAssertEqual(labels(VMConfig.PortForward(hostPort: 1, guestPort: 1)), ["proto", "hostAddress", "hostPort", "guestPort"])
        XCTAssertEqual(labels(VMConfig.DisplayConfig()), ["widthPixels", "heightPixels", "pixelsPerInch", "autoResize", "basicFramebuffer", "acceleration3D"])
        XCTAssertEqual(labels(VMConfig.Features()), ["clipboard", "coherence", "sound", "microphone", "closeAction", "startWithVitrine", "rosetta", "timeSync", "timeZone",
            "usbConnect", "nestedVirtualization", "disposable", "swapCommandOption", "pixelPerfectScaling", "gdbPort", "secureBoot", "isolated", "sandbox"])
        XCTAssertEqual(labels(VMConfig.GuestAccount(fullName: "", username: "")), ["fullName", "username", "autoLogin", "remoteLogin", "provisioned",
            "agentInstalled", "setupFinalized"])

        // Every setting that is taken over arrives, with another value than the default.
        var config = linux {
            $0.id = UUID(); $0.cpuCount = 3; $0.memoryMiB = 3000; $0.backend = .qemu; $0.architecture = .x86_64
            $0.disks[0].interface = .nvme; $0.disks[0].readOnly = true; $0.disks[0].caching = .uncached
            $0.network.mode = .hostOnly; $0.network.portForwards = [.init(proto: .udp, hostPort: 5, guestPort: 6)]
            $0.display = .init(widthPixels: 1000, heightPixels: 700, pixelsPerInch: 90)
            $0.display.autoResize = false; $0.display.basicFramebuffer = true; $0.display.acceleration3D = true
            $0.account = .init(fullName: "Ann", username: "ann")
            $0.account?.autoLogin = false; $0.account?.remoteLogin = false; $0.account?.provisioned = true
            $0.account?.agentInstalled = true; $0.account?.setupFinalized = true
            $0.installedOS = "Debian"; $0.boot = .efi; $0.installMedia = "a"; $0.extraMedia = ["b"]; $0.driverMedia = "c"; $0.notes = "n"
            $0.pendingDiskGrow = true; $0.windowsSetupOffline = true; $0.windowsSetupAgentSeen = true
            $0.windows3DDriverRemovalPending = true; $0.windows3DDriverRemoved = true; $0.windows3DDriverRemovalFailure = "f"; $0.guestHostname = "h"
            $0.virtualizationHardware = true; $0.oldMacSystem = .os9
        }
        for path in [\VMConfig.Features.clipboard, \.coherence, \.sound, \.timeSync] { config.features[keyPath: path] = false }
        for path in [\VMConfig.Features.rosetta, \.nestedVirtualization, \.disposable, \.swapCommandOption, \.pixelPerfectScaling, \.secureBoot, \.isolated] {
            config.features[keyPath: path] = true
        }
        config.features.closeAction = .ask
        config.features.usbConnect = .keepOnMac
        let reviewed = try VMBackup.Reviewed(config, files: ["disk.img", "a", "b", "c"], networkGivesInternet: nil, hooks: .init(hostCPUs: 8, hostMemoryMiB: 8192))
        XCTAssertEqual(reviewed.config, config)
        XCTAssertEqual(reviewed.notes, [.portForwardsKept(config.network.portForwards)])
    }

    // MARK: Failures

    func testDamageLeavesNoVM() throws {
        _ = try fm.removeItem(at: exportVM(linux(), password: password).url)
        let good = try Data(contentsOf: backup)
        for offset in [0, 1000, good.count / 2, good.count - 1] {
            var bad = good
            bad[offset] ^= 1
            try bad.write(to: backup)
            XCTAssertThrowsError(try restore(password: password), "\(offset)")
            XCTAssertEqual(try names(library), [], "\(offset)")
        }
        try good.dropLast(100).write(to: backup)
        XCTAssertThrowsError(try restore(password: password))
        try good.write(to: backup)
        XCTAssertThrowsError(try restore(password: "wrong horse")) { XCTAssertEqual($0 as? BackupError, .wrongPasswordOrDamaged) }
        XCTAssertThrowsError(try restore()) { XCTAssertEqual($0 as? BackupError, .needsPassword) }
        XCTAssertEqual(try names(library), [])
        // Another backup in its place while it is read: the open file counts.
        let restored = try restore(password: password) { [backup] in
            if $0.stage == .writing, $0.fraction == 0 { try? self.fm.removeItem(at: backup); try? Data("other".utf8).write(to: backup) }
        }
        XCTAssertEqual(restored.notes, [])
    }

    func testTellsThatThePasswordWasNotNeeded() throws {
        try pack(linux())
        XCTAssertEqual(try restore(password: password).notes, [.notProtected])
    }

    func testNameTaken() throws {
        try pack(linux())
        let other = try VMBundle.create(at: library.appendingPathComponent("work.vitrinevm"), config: linux())
        let before = try Data(contentsOf: other.configURL)
        XCTAssertThrowsError(try restore()) { XCTAssertTrue($0.localizedDescription.contains("already exists"), "\($0)") }
        XCTAssertEqual(try Data(contentsOf: other.configURL), before)
        XCTAssertEqual(try names(library), ["work.vitrinevm"])
        // A link to nowhere is there too.
        try fm.createSymbolicLink(at: library.appendingPathComponent("link.vitrinevm"), withDestinationURL: root.appendingPathComponent("nowhere"))
        XCTAssertThrowsError(try restore("link"))
        for name in ["", ".x", "../x", "a/b", "a b", "a\n", "~x", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try restore(name), name.debugDescription) { XCTAssertTrue($0.localizedDescription.contains("VM names use"), "\($0)") }
        }
        XCTAssertEqual(try names(library), ["link.vitrinevm", "work.vitrinevm"])
    }

    func testSpace() throws {
        let gigabyte: UInt64 = 1 << 30
        try pack(linux(), files: ["disk.img": random(20 << 20)])
        func assertNoSpace(_ free: @escaping (URL) -> UInt64?, line: UInt = #line) throws {
            XCTAssertThrowsError(try restore(hooks: .init(freeSpace: free)), line: line) {
                guard case .noSpace(let needed)? = $0 as? BackupError else { return XCTFail("\($0)", line: line) }
                XCTAssertTrue((5 * gigabyte + 20 << 20...5 * gigabyte + 21 << 20).contains(needed), "\(needed)", line: line)
            }
            XCTAssertEqual(try names(library), [], line: line)
        }
        try assertNoSpace { _ in 5 * gigabyte + 19 << 20 }
        // Something else fills the disk meanwhile.
        var asked = 0
        try assertNoSpace { _ in asked += 1; return asked < 4 ? 100 * gigabyte : 5 * gigabyte }
        XCTAssertEqual(asked, 4)
        XCTAssertNoThrow(try restore(hooks: .init(freeSpace: { _ in 5 * gigabyte + 30 << 20 })))
        try fm.removeItem(at: library.appendingPathComponent("work.vitrinevm"))

        // A description that claims more than this disk has.
        let config = linux(), huge = BackupArchive.maximumFileSize
        let manifest = BackupManifest(created: Date(), vitrineVersion: "", vmID: config.id, name: "", guestOS: "linux", architecture: "aarch64", backend: "vz",
                                      installedOS: nil, files: [.init(path: "config.json", size: 1, dataBytes: 1), .init(path: "disk.img", size: huge, dataBytes: huge)])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(manifest)
        try fm.removeItem(at: backup)
        let file = try XCTUnwrap(ArchiveByteStream.fileStream(path: FilePath(backup.path), mode: .writeOnly, options: [.create], permissions: [.ownerReadWrite]))
        let coded = try XCTUnwrap(ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file, blockSize: 1 << 20))
        let header = ArchiveHeader()
        header.append(.uint(key: .init("TYP"), value: UInt64(UInt8(ascii: "F"))))
        header.append(.string(key: .init("PAT"), value: "manifest.json"))
        header.append(.blob(key: .init("DAT"), size: UInt64(json.count)))
        for bytes in [header.withAAEncodedData { Data(buffer: $0) }, json] { _ = try bytes.withUnsafeBytes { try coded.write(from: $0) } }
        try coded.close()
        try file.close()
        XCTAssertThrowsError(try restore()) { XCTAssertEqual($0 as? BackupError, .noSpace(needed: huge + 1 + 5 * gigabyte)) }
        XCTAssertEqual(try names(library), [])
    }

    func testCancelLeavesNoVM() throws {
        try pack(linux(), files: ["disk.img": random(9 << 20)])
        for stage in [VMBackup.Progress.Stage.preparing, .writing, .checking] {
            let cancellation = BackupCancellation()
            XCTAssertThrowsError(try restore(cancellation: cancellation) { if $0.stage == stage { cancellation.cancel() } }, "\(stage)") {
                XCTAssertEqual($0 as? VitrineError, .cancelled, "\(stage)")
            }
            XCTAssertEqual(try names(library), [], "\(stage)")
        }
    }

    func testSyncs() throws {
        try pack(linux(), files: ["disk.img": Data("disk".utf8), "tpm/x": Data("tpm".utf8)])
        let vm = library.appendingPathComponent("work.vitrinevm")
        // Everything while the VM is still hidden, the package last; once more when it isn't.
        var before: [String] = [], after: [String] = []
        var hooks = VMBackup.Hooks(freeSpace: { _ in 1 << 40 })
        hooks.sync = { url, full in
            let name = (full ? "full " : "") + url.lastPathComponent
            if VMBundle(url: vm).isInstalling { before.append(name) } else { after.append(name) }
        }
        _ = try restore(hooks: hooks)
        XCTAssertTrue(Set(before).isSuperset(of: ["config.json", "disk.img", "tpm", "x"]), "\(before)")
        XCTAssertEqual(before.last, "full work.vitrinevm")
        XCTAssertEqual(after, ["full work.vitrinevm", "library"])
        try fm.removeItem(at: vm)

        // The VM is there by the last ones: a failure is only noted.
        hooks.sync = { url, _ in if !VMBundle(url: vm).isInstalling { throw VitrineError.io("no sync for \(url.lastPathComponent)") } }
        let restored = try restore(hooks: hooks)
        XCTAssertTrue(try String(contentsOf: restored.bundle.logURL, encoding: .utf8).contains("no sync for work.vitrinevm"))
        try fm.removeItem(at: vm)

        // Before, it isn't. Cancelling works between two files.
        hooks.sync = { _, _ in throw VitrineError.io("no sync") }
        try assertRefused("no sync", hooks: hooks)
        let cancellation = BackupCancellation()
        var synced = 0
        hooks.sync = { _, _ in synced += 1; cancellation.cancel() }
        XCTAssertThrowsError(try restore(cancellation: cancellation, hooks: hooks)) { XCTAssertEqual($0 as? VitrineError, .cancelled) }
        XCTAssertEqual(synced, 1)
        XCTAssertEqual(try names(library), [])
    }

    /// Whenever the process dies, what it leaves is hidden and can be cleaned up.
    func testInterruptedRestoreIsHidden() throws {
        try pack(linux(), files: ["disk.img": random(9 << 20)])
        let vm = library.appendingPathComponent("work.vitrinevm")
        var seen = 0
        /// A copy of the unfinished VM is what a crash would leave: nobody holds its lock.
        func check() {
            guard fm.fileExists(atPath: vm.path) else { return }
            seen += 1
            let left = VMBundle(url: root.appendingPathComponent("left-\(seen).vitrinevm"))
            XCTAssertNoThrow(try fm.copyItem(at: vm, to: left.url))
            XCTAssertTrue(left.isInstalling)
            XCTAssertThrowsError(try left.acquireRunLock(role: .app))
        }
        _ = try restore(hooks: .init(freeSpace: { _ in 1 << 40 }, beforeFinish: { _ in check() })) { if $0.fraction < 1 || $0.stage == .writing { check() } }
        XCTAssertGreaterThan(seen, 4)
        XCTAssertFalse(VMBundle(url: vm).isInstalling)

        // Killed before the marker was written, or after it was deleted again.
        let empty = VMBundle(url: root.appendingPathComponent("empty.vitrinevm"))
        try fm.createDirectory(at: empty.url, withIntermediateDirectories: true)
        XCTAssertTrue(empty.isInstalling)
        try put("run.lock", Data(), in: empty.url)
        XCTAssertTrue(empty.isInstalling)
        try put("disk.img", Data(), in: empty.url)
        XCTAssertFalse(empty.isInstalling)
    }

    /// Where something can't be deleted, the rest of a failed creation stays hidden.
    func testAbandonedCreationStaysHidden() throws {
        // Several names: which file is deleted first depends on them.
        for name in (0..<20).map({ "stuck\($0)" }) {
            let bundle = try VMBundle.beginCreation(at: library.appendingPathComponent("\(name).vitrinevm"), config: linux())
            try put(name, Data(), in: bundle.url)
            XCTAssertEqual(chflags(bundle.resolve(name).path, UInt32(UF_IMMUTABLE)), 0)
            bundle.abandonCreation()
            XCTAssertTrue(bundle.isInstalling, name)
            XCTAssertFalse(bundle.isLocked, name)
            XCTAssertEqual(chflags(bundle.resolve(name).path, 0), 0)
        }
    }

    func testRefusesASIFBeforeMacOS26() throws {
        try pack(linux(), files: ["disk.img": Data("shdw and more".utf8)]) { $0.files[1].virtualSize = 8 << 30 }
        try assertRefused("macOS 26", hooks: .init(freeSpace: { _ in 1 << 40 }, supportsASIF: false))
        XCTAssertNoThrow(try restore(hooks: .init(freeSpace: { _ in 1 << 40 }, supportsASIF: true)))
    }

    /// Before the first VM there is no library folder.
    func testSizeWithoutALibrary() {
        let manifest = BackupManifest(created: Date(), vitrineVersion: "", vmID: UUID(), name: "", guestOS: "linux", architecture: "aarch64", backend: "vz",
                                      installedOS: nil, files: [.init(path: "disk.img", size: 64 << 30, dataBytes: 1 << 20)])
        XCTAssertEqual(VMBackup.sizeOnDisk(of: manifest, in: library), 1 << 20)
        XCTAssertEqual(VMBackup.sizeOnDisk(of: manifest, in: library.appendingPathComponent("not/there/yet")), 1 << 20)
    }

    /// A disk without holes needs room for the full size of the files.
    func testDiskWithoutHoles() throws {
        let image = root.appendingPathComponent("disk.sparseimage"), mount = root.appendingPathComponent("disk")
        guard try runTool("/usr/bin/hdiutil", ["create", "-quiet", "-type", "SPARSE", "-size", "60m", "-fs", "ExFAT", "-volname", "VITRINETEST", image.path]) == 0,
              try runTool("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path]) == 0
        else { throw XCTSkip("can't make a disk image here") }
        addTeardownBlock { _ = try? runTool("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }
        var disk = random(1 << 20)
        disk.append(Data(count: 30 << 20))
        try pack(linux(), files: ["disk.img": disk]) { $0.files[1].dataBytes = 1 << 20 }
        let other = mount.appendingPathComponent("VMs")
        XCTAssertThrowsError(try VMBackup.restore(backup, name: "work", password: nil, library: other, cancellation: .init(),
                                                  hooks: .init(freeSpace: { _ in 5 << 30 + 20 << 20 }), progress: { _ in })) {
            guard case .noSpace(let needed)? = $0 as? BackupError else { return XCTFail("\($0)") }
            XCTAssertGreaterThan(needed, 5 << 30 + 31 << 20)
        }
        let restored = try VMBackup.restore(backup, name: "work", password: nil, library: other, cancellation: .init(),
                                            hooks: .init(freeSpace: { _ in 1 << 40 }), progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: restored.bundle.resolve("disk.img")), disk)
    }
}
