import XCTest
@testable import VitrineCore
@testable import VitrineQEMU

final class LinuxToQEMUTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-convert-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func vm(format: DiskImageFormat = .raw, _ change: (inout VMConfig) -> Void = { _ in }) throws -> VMBundle {
        var config = VMConfig(name: "box", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        change(&config)
        let bundle = try VMBundle.create(at: folder.appendingPathComponent("box.vitrinevm"), config: config) { bundle, config in
            config.disks = [.init(path: try bundle.createMainDisk(sizeBytes: 32 << 20, format: format))] + config.disks
        }
        try EFIBootEntries.armStore([entry(3, partition: true), entry(1, partition: false), order([1, 3])]).write(to: bundle.nvramURL)
        return bundle
    }

    private func convert(_ bundle: VMBundle, free: UInt64? = 1 << 40) throws -> LinuxToQEMU.Result {
        try LinuxToQEMU.convert(bundle, freeSpace: { _ in free }, progress: { _ in })
    }

    /// An EFI_LOAD_OPTION: a loader on a partition, or a PCI device.
    private func entry(_ number: Int, partition: Bool) -> EFIBootEntries.Variable {
        let path = partition ? Data([4, 1, 42, 0]) + Data(repeating: 0xAB, count: 36) + Data([2, 2]) : Data([1, 1, 6, 0, 0, 6])
        let option = Data([1, 0, 0, 0]) + SecureBootVars.le(UInt16(path.count + 4)) + Data("U\0b\0\0\0".utf8) + path + Data([0x7F, 0xFF, 4, 0])
        return .init(name: String(format: "Boot%04X", number), attributes: 7, data: option)
    }
    private func order(_ numbers: [UInt16]) -> EFIBootEntries.Variable {
        .init(name: "BootOrder", attributes: 7, data: numbers.reduce(into: Data()) { $0 += SecureBootVars.le($1) })
    }

    // MARK: Boot entries

    func testKeepsOnlyEntriesThatNameAPartition() {
        let kept = EFIBootEntries.portable([entry(0, partition: false), entry(0x1A, partition: true), entry(3, partition: true),
                                            entry(9, partition: true), order([3, 0, 7, 0x1A])])
        XCTAssertEqual(kept, [entry(3, partition: true), entry(0x1A, partition: true), order([3, 0x1A])]) // 9 isn't in the order
        XCTAssertEqual(EFIBootEntries.portable([entry(0, partition: false), order([0])]), [])
        XCTAssertEqual(EFIBootEntries.portable([entry(3, partition: true)]), [])
    }

    func testReadsBackAStoreAndSkipsReplacedVariables() throws {
        let variables = [entry(3, partition: true), order([3])]
        var store = try EFIBootEntries.armStore(variables)
        XCTAssertEqual(store.count, 0xC0000)
        XCTAssertEqual(EFIBootEntries.variables(in: store), variables)
        let words = stride(from: 0, to: 0x48, by: 2).reduce(0) { ($0 + Int(store[$1]) + Int(store[$1 + 1]) << 8) & 0xFFFF }
        XCTAssertEqual(words, 0) // the volume header's checksum
        store[0x64 + 2] = 0x3E // being replaced, but nothing took its place
        XCTAssertEqual(Set(EFIBootEntries.variables(in: store).map(\.name)), ["Boot0003", "BootOrder"])
        store[0x64 + 2] = 0x3C // deleted
        XCTAssertEqual(EFIBootEntries.variables(in: store).map(\.name), ["BootOrder"])
    }

    /// The file is the guest's to write.
    func testDamagedStoresGiveNoVariablesInsteadOfCrashing() throws {
        let good = try EFIBootEntries.armStore([entry(3, partition: true), order([3])])
        for count in [0, 40, 0x100, 0x101, 0x70, 0xA0] { _ = EFIBootEntries.variables(in: good.prefix(count)) }
        for at in [48, 49, 0x58, 0x5B, 0x64 + 36, 0x64 + 39, 0x64 + 40, 0x64 + 43] {
            var bad = good
            bad[at] = 0xFF
            _ = EFIBootEntries.portable(EFIBootEntries.variables(in: bad))
        }
        for length in 0..<60 {
            _ = EFIBootEntries.portable([.init(name: "Boot0003", attributes: 7, data: entry(3, partition: true).data.prefix(length)), order([3])])
        }
        _ = EFIBootEntries.portable([.init(name: "BootOrder", attributes: 7, data: Data([3]))])
    }

    // MARK: The VM

    func testMovesTheVMAndTheSnapshotMovesItBack() throws {
        let bundle = try vm { $0.features.rosetta = true; $0.features.nestedVirtualization = true }
        let before = try bundle.loadConfig()
        let result = try convert(bundle)
        XCTAssertEqual(result.notes, [.rosettaOff, .nestedVirtualizationOff, .noAddress, .macLoopback])
        let after = try bundle.loadConfig()
        XCTAssertEqual(after.effectiveBackend, .qemu)
        XCTAssertEqual(after.virtualizationHardware, true)
        XCTAssertFalse(after.features.rosetta || after.features.nestedVirtualization)
        XCTAssertEqual(after.network, before.network)
        XCTAssertEqual(after.id, before.id)
        XCTAssertNil(after.acceleration3DUnavailability)
        let store = try Data(contentsOf: bundle.efiVarsURL)
        XCTAssertEqual(store.count, 64 << 20)
        XCTAssertEqual(EFIBootEntries.variables(in: store), [entry(3, partition: true), order([3])])
        XCTAssertFalse(bundle.holdsRunLock)

        try SnapshotStore(bundle: bundle).restore(result.snapshot.id)
        XCTAssertEqual(try bundle.loadConfig(), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundle.efiVarsURL.path))
    }

    func testReplacesASparseDisk() throws {
        let bundle = try vm(format: .asif)
        let disk = bundle.resolve(try bundle.loadConfig().disks[0].path)
        guard DiskImage.format(of: disk) == .asif else { throw XCTSkip("needs macOS 26") }
        XCTAssertThrowsError(try convert(bundle, free: 1 << 20))
        XCTAssertEqual(SnapshotStore(bundle: bundle).list().count, 0)
        XCTAssertEqual(DiskImage.format(of: disk), .asif)

        let result = try convert(bundle)
        XCTAssertEqual(DiskImage.format(of: disk), .raw)
        XCTAssertEqual(DiskImage.virtualSize(of: disk), 32 << 20)
        try SnapshotStore(bundle: bundle).restore(result.snapshot.id)
        XCTAssertEqual(DiskImage.format(of: disk), .asif)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).contains { $0.contains("new") })
    }

    /// Ctrl-C, or quitting the app, while the disk is copied.
    func testCancellingLeavesTheVMAsItWas() throws {
        let bundle = try vm(format: .asif), before = try bundle.loadConfig()
        let disk = bundle.resolve(before.disks[0].path)
        guard DiskImage.format(of: disk) == .asif else { throw XCTSkip("needs macOS 26") }
        let files = Set(try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)).union(["snapshots", "run.lock"])
        XCTAssertThrowsError(try LinuxToQEMU.convert(bundle, freeSpace: { _ in 1 << 40 }) { if $0 > 0 { throw VitrineError.cancelled } }) {
            XCTAssertEqual($0 as? VitrineError, .cancelled)
        }
        XCTAssertEqual(DiskImage.format(of: disk), .asif)
        XCTAssertEqual(SnapshotStore(bundle: bundle).list().count, 0)
        XCTAssertEqual(try bundle.loadConfig(), before)
        XCTAssertTrue(Set(try FileManager.default.contentsOfDirectory(atPath: bundle.url.path)).isSubset(of: files))
        let attached = Process(), out = Pipe()
        attached.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        attached.arguments = ["info"]
        attached.standardOutput = out
        try attached.run()
        XCTAssertFalse(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).contains(folder.lastPathComponent))
    }

    /// Killed meanwhile: the next use of the VM removes what was left.
    func testLeftoversGoWithTheNextUse() throws {
        let bundle = try vm()
        let disk = bundle.resolve(try bundle.loadConfig().disks[0].path).path
        for suffix in ["qemu-new", "qemu-source"] { try Data([1]).write(to: URL(fileURLWithPath: disk + "." + suffix)) }
        try bundle.withExclusiveLock {}
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).contains { $0.contains("qemu-") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: disk))

        let theirs = try bundle.loadConfig().disks[0].path + ".qemu-new" // a disk that happens to be called so
        try Data([1]).write(to: bundle.resolve(theirs))
        try bundle.updateConfig { $0.disks.append(.init(path: theirs)) }
        try bundle.withExclusiveLock {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.resolve(theirs).path))
    }

    func testDisksOutsideTheVMAreNotReplaced() throws {
        let outside = folder.appendingPathComponent("theirs")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let image = outside.appendingPathComponent("data.asif")
        guard try DiskImage.create(at: image, sizeBytes: 32 << 20, format: .asif) == .asif else { throw XCTSkip("needs macOS 26") }
        for path in [image.path, "ext/data.asif", "link.asif"] {
            let bundle = try vm { $0.disks = [.init(path: path, readOnly: true)] }
            try FileManager.default.createSymbolicLink(at: bundle.resolve("ext"), withDestinationURL: outside)
            try FileManager.default.createSymbolicLink(at: bundle.resolve("link.asif"), withDestinationURL: image)
            XCTAssertThrowsError(try convert(bundle), path) { XCTAssertTrue($0.localizedDescription.contains("isn't in the VM's folder"), "\($0)") }
            XCTAssertEqual(DiskImage.format(of: image), .asif)
            XCTAssertEqual(SnapshotStore(bundle: bundle).list().count, 0)
            try FileManager.default.removeItem(at: bundle.url)
        }
    }

    func testReplacesSeveralSparseDisks() throws {
        let bundle = try vm(format: .asif) { $0.disks = [.init(path: "data.asif")] }
        guard try DiskImage.create(at: bundle.resolve("data.asif"), sizeBytes: 64 << 20, format: .asif) == .asif else { throw XCTSkip("needs macOS 26") }
        // Cancelled during the second one, the first isn't replaced either.
        XCTAssertThrowsError(try LinuxToQEMU.convert(bundle, freeSpace: { _ in 1 << 40 }) { if $0 > 0.5 { throw VitrineError.cancelled } })
        XCTAssertEqual(try bundle.loadConfig().disks.map { DiskImage.format(of: bundle.resolve($0.path)) }, [.asif, .asif])
        var last = -1.0
        let result = try LinuxToQEMU.convert(bundle, freeSpace: { _ in 1 << 40 }) { XCTAssertGreaterThanOrEqual($0, last); last = $0 }
        XCTAssertEqual(last, 1)
        let disks = try bundle.loadConfig().disks.map { bundle.resolve($0.path) }
        XCTAssertEqual(disks.map { DiskImage.format(of: $0) }, [.raw, .raw])
        XCTAssertEqual(disks.map { DiskImage.virtualSize(of: $0) }, [32 << 20, 64 << 20])
        try SnapshotStore(bundle: bundle).restore(result.snapshot.id)
        XCTAssertEqual(disks.map { DiskImage.format(of: $0) }, [.asif, .asif])
    }

    func testADiskWithTheNameOfAnUnfinishedCopyIsLeftAlone() throws {
        let bundle = try vm(format: .asif), disk = try bundle.loadConfig().disks[0].path
        guard DiskImage.format(of: bundle.resolve(disk)) == .asif else { throw XCTSkip("needs macOS 26") }
        for suffix in ["qemu-new", "qemu-source"] {
            let theirs = "\(disk).\(suffix)"
            try bundle.updateConfig { $0.disks = [$0.disks[0], .init(path: theirs)] }
            try Data([1]).write(to: bundle.resolve(theirs))
            XCTAssertThrowsError(try convert(bundle))
            XCTAssertEqual(try Data(contentsOf: bundle.resolve(theirs)), Data([1]))
            XCTAssertEqual(SnapshotStore(bundle: bundle).list().count, 0)
        }
    }

    /// An AI agent's way back keeps today's access, but not what the other backend can't start with.
    func testAnAgentsRestoreAcrossTheMove() throws {
        let bundle = try vm(), result = try convert(bundle)
        try bundle.updateConfig { $0.features.gdbPort = 5555 }
        try SnapshotStore(bundle: bundle).restore(result.snapshot.id, access: .asNow)
        let back = try bundle.loadConfig()
        XCTAssertEqual(back.effectiveBackend, .vz)
        XCTAssertNoThrow(try back.validate(bundle: bundle))

        let moved = try convert(bundle)
        let onQEMU = try SnapshotStore(bundle: bundle).create(name: "on QEMU")
        try SnapshotStore(bundle: bundle).restore(moved.snapshot.id)
        try bundle.updateConfig { $0.shares = [.init(hostPath: "/tmp/a,b", name: "a", readOnly: true)] }
        XCTAssertThrowsError(try SnapshotStore(bundle: bundle).restore(onQEMU.id, access: .asNow))
        XCTAssertEqual(try bundle.loadConfig().effectiveBackend, .vz)
    }

    func testRefusals() throws {
        let bundle = try vm()
        try Data().write(to: bundle.savedStateURL)
        XCTAssertThrowsError(try convert(bundle)) // suspended
        try FileManager.default.removeItem(at: bundle.savedStateURL)
        try bundle.acquireRunLock()
        XCTAssertThrowsError(try convert(bundle)) // running
        bundle.releaseRunLock()
        XCTAssertEqual(try bundle.loadConfig().effectiveBackend, .vz)
        XCTAssertEqual(SnapshotStore(bundle: bundle).list().count, 0)
        _ = try convert(bundle)
        XCTAssertThrowsError(try convert(bundle)) // already there
        XCTAssertEqual(SnapshotStore(bundle: bundle).list().count, 1)
        var mac = VMConfig(name: "m")
        XCTAssertThrowsError(try mac.convertToQEMU())
    }

    func testKernelBoot() throws {
        let kernel = folder.appendingPathComponent("vmlinuz")
        try Data([0x1F, 0x8B, 0, 0]).write(to: kernel)
        let bundle = try vm { $0.boot = .kernel(kernel: kernel.path, initrd: nil, commandLine: "console=hvc0 root=/dev/vda1  xconsole=hvc0") }
        XCTAssertThrowsError(try convert(bundle)) // compressed
        try Data("MZ\0\0".utf8).write(to: kernel)
        _ = try convert(bundle)
        XCTAssertEqual(try bundle.loadConfig().boot,
                       .kernel(kernel: kernel.path, initrd: nil, commandLine: "console=ttyAMA0 root=/dev/vda1  xconsole=hvc0"))
    }

    // MARK: QEMU's arguments

    func testKeepsTheHardwareNames() throws {
        var c = VMConfig(name: "box", guestOS: .linux, cpuCount: 1, memoryMiB: 2048)
        c.disks = [.init(path: "disk.img"), .init(path: "b", interface: .nvme), .init(path: "c", interface: .usb)]
        try c.convertToQEMU()
        func arguments(_ c: VMConfig, netdev: String? = nil) -> [String] {
            var options = QEMUArguments.Options(withTPM: false)
            options.netdev = netdev
            return QEMUArguments.build(config: c, bundle: VMBundle(url: folder), env: QEMUEnvironment(binDirectory: folder, shareDirectory: folder),
                                       sockets: QEMUSockets(directory: folder), options: options)
        }
        for netdev in [nil, "stream,addr.type=unix"] {
            let a = arguments(c, netdev: netdev)
            // The adapter first, or QEMU gives its slot to another device.
            let devices = a.indices.filter { a[$0] == "-device" }.map { a[$0 + 1] }
            XCTAssertTrue(devices[0].hasPrefix("virtio-net-pci,") && devices[0].hasSuffix(",addr=0x1"), devices[0])
            XCTAssertTrue(devices.contains("virtio-blk-pci,serial=vitrine0,drive=disk0,bootindex=1"))
            XCTAssertTrue(devices.contains("nvme,serial=vitrine1,drive=disk1"))
            let usb = try XCTUnwrap(devices.firstIndex(of: "usb-storage,bus=xhci.0,serial=vitrine2,drive=disk2"))
            XCTAssertGreaterThan(usb, try XCTUnwrap(devices.firstIndex { $0.hasPrefix("qemu-xhci") }))
        }
        c.installMedia = "/i.iso" // the guest was starting from its disk
        XCTAssertTrue(arguments(c).contains("usb-storage,bus=xhci.0,drive=cd0,removable=on,bootindex=2"))
        c.installMedia = nil
        c.virtualizationHardware = nil // a VM made on QEMU stays as it was
        let a = arguments(c)
        XCTAssertEqual(a.filter { $0.hasPrefix("nvme,") }.count, 3)
        XCTAssertFalse(a.contains { $0.contains("addr=0x1") || $0.contains("virtio-blk") })
    }
}
