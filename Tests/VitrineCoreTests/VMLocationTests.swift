import XCTest
@testable import VitrineCore

/// VMs that were moved out of the library: what finds them, and what must not.
final class VMLocationTests: XCTestCase {
    private var root: URL!, library: URL!, elsewhere: URL!
    private var savedHome: String?
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("location-\(UUID().uuidString)")
        library = root.appendingPathComponent("library")
        elsewhere = root.appendingPathComponent("elsewhere")
        for folder in [library!, elsewhere!] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        savedHome = ProcessInfo.processInfo.environment["VITRINE_HOME"]
        setenv("VITRINE_HOME", library.path, 1)
    }

    override func tearDownWithError() throws {
        if let savedHome { setenv("VITRINE_HOME", savedHome, 1) } else { unsetenv("VITRINE_HOME") }
        try? fm.removeItem(at: root)
    }

    /// A VM in `elsewhere` and its pointer.
    @discardableResult
    private func moved(_ name: String, change: (inout VMLocation) -> Void = { _ in }) throws -> VMBundle {
        var config = VMConfig(name: name)
        config.network.mode = .network
        config.network.networkName = "lab"
        let bundle = try VMBundle.create(at: elsewhere.appendingPathComponent("\(name).vitrinevm"), config: config)
        var location = try XCTUnwrap(VMLocation(of: bundle.url, vmID: config.id, network: config.network))
        change(&location)
        let pointer = VMLibrary.bundleURL(named: name)
        try fm.createDirectory(at: pointer, withIntermediateDirectories: false)
        try location.write(to: pointer)
        return bundle
    }

    private func same(_ a: VMBundle?, _ b: VMBundle) -> Bool {
        a.map { MCPPathPolicy.resolve($0.url.path) == MCPPathPolicy.resolve(b.url.path) } ?? false
    }

    func testAMovedVMIsFoundWhereItIs() throws {
        let vm = try moved("dev")
        try VMBundle.create(at: VMLibrary.bundleURL(named: "here"), config: VMConfig(name: "here"))
        XCTAssertEqual(VMLibrary.list().map(\.name), ["dev", "here"])
        XCTAssertTrue(same(VMLibrary.list().first, vm))
        XCTAssertTrue(same(try VMLibrary.find("dev"), vm))
        XCTAssertTrue(same(try VMLibrary.findByName("dev"), vm))
        XCTAssertTrue(same(try VMLibrary.find(VMLibrary.bundleURL(named: "dev").path), vm))
        XCTAssertEqual(VMLibrary.unavailable(), [])
        XCTAssertTrue(VMLibrary.hasVM(withID: try vm.loadConfig().id))
    }

    func testTheNameStaysTaken() throws {
        try moved("dev")
        XCTAssertThrowsError(try VMBundle.create(at: VMLibrary.bundleURL(named: "dev"), config: VMConfig(name: "dev")))
    }

    func testWithoutItsDiskTheVMIsKnownButNotUsable() throws {
        let vm = try moved("dev") { $0.volumeUUID = UUID().uuidString; $0.volumeName = "T7"; $0.path = "VMs/dev.vitrinevm" }
        let id = try vm.loadConfig().id
        XCTAssertEqual(VMLibrary.list(), [])
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem), [.notConnected(volume: "T7")])
        for find in [{ try VMLibrary.find("dev") }, { try VMLibrary.findByName("dev") }] {
            XCTAssertThrowsError(try find()) { XCTAssertEqual($0.localizedDescription, "dev is on the disk “T7”, which isn't connected") }
        }
        XCTAssertTrue(VMLibrary.hasVM(withID: id))
        XCTAssertEqual(VMLibrary.users(ofNetwork: "lab").map(\.name), ["dev"])
    }

    func testAnotherVMAtThePathIsNotTaken() throws {
        let vm = try moved("dev")
        try fm.removeItem(at: vm.url)
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["missing"])
        try VMBundle.create(at: vm.url, config: VMConfig(name: "dev"))
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["otherVM"])
        XCTAssertThrowsError(try VMLibrary.find("dev"))
        XCTAssertThrowsError(try VMLibrary.findByName("dev"))
    }

    func testALinkInItsPlaceIsNotFollowed() throws {
        let vm = try moved("dev"), real = root.appendingPathComponent("dev.vitrinevm")
        try fm.moveItem(at: vm.url, to: real)
        try fm.createSymbolicLink(at: vm.url, withDestinationURL: real)
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["missing"])
    }

    func testDamagedSettingsAreShownToTheUserAndRefusedToAnAgent() throws {
        let vm = try moved("dev")
        try Data("{".utf8).write(to: vm.configURL)
        XCTAssertTrue(same(try VMLibrary.find("dev"), vm))
        XCTAssertThrowsError(try VMLibrary.findByName("dev"))
    }

    func testARenamedOrUnreadablePointerSaysSo() throws {
        try moved("dev")
        try fm.moveItem(at: VMLibrary.bundleURL(named: "dev"), to: VMLibrary.bundleURL(named: "other"))
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem), [.renamed(name: "dev")])
        try Data("no".utf8).write(to: VMLibrary.bundleURL(named: "other").appendingPathComponent(VMLocation.fileName))
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["unreadable"])
        try VMLibrary.remove(try XCTUnwrap(VMLibrary.unavailable().first))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: library.path), [])
        XCTAssertTrue(fm.fileExists(atPath: elsewhere.appendingPathComponent("dev.vitrinevm/config.json").path))
    }

    func testTwoDisksWithTheSameUUIDAreRefused() throws {
        let vm = try moved("dev")
        let location = try XCTUnwrap(VMLocation.read(from: VMLibrary.bundleURL(named: "dev")))
        let volume = VMLocation.Volume(uuid: location.volumeUUID, name: "T7", root: "/")
        let copy = VMLocation.Volume(uuid: location.volumeUUID, name: "T7", root: "/Volumes/T7 1")
        let other = VMLocation.Volume(uuid: UUID().uuidString, name: "T7", root: "/Volumes/T7")
        guard case .success(let found) = location.resolve(name: "dev", strict: true, among: [other, volume, volume]) else { return XCTFail() }
        XCTAssertTrue(same(found, vm))
        guard case .failure(let error) = location.resolve(name: "dev", strict: true, among: [volume, copy]) else { return XCTFail() }
        XCTAssertEqual(error.problem.kind, "twoVolumes")
    }

    func testAPathThatLeavesTheVolumeIsRefused() throws {
        try moved("dev") { $0.path += "/../dev.vitrinevm" }
        XCTAssertEqual(VMLibrary.list(), [])
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["unreadable"])
    }

    func testAPointerOutsideTheLibraryIsNotFollowed() throws {
        try moved("dev")
        let foreign = elsewhere.appendingPathComponent("foreign.vitrinevm")
        try fm.moveItem(at: VMLibrary.bundleURL(named: "dev"), to: foreign)
        XCTAssertThrowsError(try VMLibrary.find(foreign.path).loadConfig())
    }

    /// The startup disk has another UUID after everything was brought over to another Mac.
    func testTheStartupDiskGotAnotherUUID() throws {
        let vm = try moved("dev") { $0.volumeUUID = UUID().uuidString }, pointer = VMLibrary.bundleURL(named: "dev")
        let old = try XCTUnwrap(VMLocation.read(from: pointer))
        XCTAssertTrue(same(try VMLibrary.findByName("dev"), vm))
        // Not while a move goes by what the pointer says.
        let move = library.appendingPathComponent(VMMove.prefix + UUID().uuidString)
        try fm.createDirectory(at: move, withIntermediateDirectories: false)
        VMLibrary.refreshPointers(to: vm)
        XCTAssertEqual(VMLocation.read(from: pointer), old)
        try fm.removeItem(at: move)
        // Using it is enough to have it known for good.
        try vm.withExclusiveLock {}
        XCTAssertEqual(VMLocation.read(from: pointer), VMLocation(of: vm.url, vmID: old.vmID, network: old.network))
        // Another VM there isn't it.
        var wrong = old
        wrong.vmID = UUID()
        try wrong.write(to: pointer)
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["notConnected"])
    }

    func testWhatIsSavedInAPointerDoesNotMakeItAVM() throws {
        let vm = try moved("dev"), pointer = VMLibrary.bundleURL(named: "dev")
        try fm.copyItem(at: vm.configURL, to: VMBundle(url: pointer).configURL)
        XCTAssertTrue(same(try VMLibrary.find("dev"), vm))
        try fm.removeItem(at: vm.url)
        // Nothing of the user's goes with a pointer.
        let own = pointer.appendingPathComponent("notes.txt")
        try Data("mine".utf8).write(to: own)
        let gone = try XCTUnwrap(VMLibrary.unavailable().first)
        XCTAssertThrowsError(try VMLibrary.remove(gone)) { XCTAssertTrue($0.localizedDescription.contains("notes.txt")) }
        XCTAssertTrue(fm.fileExists(atPath: own.path))
        try fm.removeItem(at: own)
        try VMLibrary.remove(gone)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: library.path), [])
    }

    func testANetworkOfANewerVitrineDoesNotHideTheVM() throws {
        let vm = try moved("dev"), file = VMLibrary.bundleURL(named: "dev").appendingPathComponent(VMLocation.fileName)
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["network"] = ["mode": "teleport"]
        try JSONSerialization.data(withJSONObject: json).write(to: file)
        XCTAssertTrue(same(try VMLibrary.find("dev"), vm))
    }

    /// Another VM at the pointer's place is deleted: the one that was there stays known.
    func testDeletingAnotherVMInItsPlaceKeepsThePointer() throws {
        let vm = try moved("dev")
        try fm.removeItem(at: vm.url)
        try VMBundle.create(at: vm.url, config: VMConfig(name: "dev")).deleteSafely()
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem.kind), ["missing"])
    }

    func testSettingsOfASnapshotReachThePointer() throws {
        let vm = try moved("dev"), store = SnapshotStore(bundle: vm)
        let snapshot = try store.create(name: "before")
        try vm.updateConfig { $0.network.networkName = "other" }
        try store.restore(snapshot.id)
        XCTAssertEqual(VMLocation.read(from: VMLibrary.bundleURL(named: "dev"))?.network.networkName, "lab")
    }

    func testSavedNetworkSettingsReachThePointer() throws {
        let vm = try moved("dev")
        try vm.updateConfig { $0.network.networkName = "other" }
        XCTAssertEqual(VMLocation.read(from: VMLibrary.bundleURL(named: "dev"))?.network.networkName, "other")
        XCTAssertEqual(VMLibrary.users(ofNetwork: "lab").count, 0)
    }

    func testDeletingRemovesTheVMAndItsPointer() throws {
        let vm = try moved("dev"), other = try moved("other")
        try VMLibrary.find("dev").deleteSafely()
        XCTAssertFalse(fm.fileExists(atPath: vm.url.path))
        XCTAssertTrue(fm.fileExists(atPath: other.url.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: library.path), ["other.vitrinevm"])
    }

    func testSettingsAreNotWrittenWhereAVMWas() throws {
        let vm = try moved("dev"), config = try vm.loadConfig()
        try fm.removeItem(at: vm.url)
        XCTAssertThrowsError(try vm.saveConfig(config))
        XCTAssertFalse(fm.fileExists(atPath: vm.url.path))
    }

    func testARestoredCopyOfAMovedVMGetsItsOwnID() throws {
        let vm = try moved("dev")
        try Data(repeating: 1, count: 4096).write(to: vm.url.appendingPathComponent("disk.img"))
        try vm.updateConfig { $0.disks = [.init(path: "disk.img")] }
        let file = root.appendingPathComponent("dev.vitrinebackup")
        try VMBackup.export(VMLibrary.find("dev"), to: file, password: nil, vitrineVersion: "test")
        XCTAssertTrue(fm.fileExists(atPath: file.path))
        // The original is known, also without its disk: the restored one gets an id of its own.
        let pointer = VMLibrary.bundleURL(named: "dev")
        var location = try XCTUnwrap(VMLocation.read(from: pointer))
        location.volumeUUID = UUID().uuidString
        location.path = "VMs/dev.vitrinevm"
        try location.write(to: pointer)
        let restored = try VMBackup.restore(file, name: "copy", password: nil)
        XCTAssertNotEqual(try restored.bundle.loadConfig().id, location.vmID)
    }

    /// On a disk of its own: found again under another mount point, unknown without it.
    func testADiskThatIsConnectedAgainElsewhere() throws {
        let image = root.appendingPathComponent("disk.sparseimage"), mount = root.appendingPathComponent("mount")
        try hdiutil(["create", "-size", "900m", "-fs", "APFS", "-volname", "T7", "-type", "SPARSE", "-quiet", image.path])
        func attach(_ at: URL) throws { try hdiutil(["attach", image.path, "-nobrowse", "-quiet", "-mountpoint", at.path]) }
        func detach(_ at: URL) throws { try hdiutil(["detach", at.path, "-force", "-quiet"]) }
        try attach(mount)
        var mounted: URL? = mount
        defer { if let mounted { try? detach(mounted) } }
        let config = VMConfig(name: "dev")
        let vm = try VMBundle.create(at: mount.appendingPathComponent("VMs/dev.vitrinevm"), config: config)
        let location = try XCTUnwrap(VMLocation(of: vm.url, vmID: config.id, network: config.network))
        XCTAssertEqual(location.path, "VMs/dev.vitrinevm")
        XCTAssertEqual(location.volumeName, "T7")
        let pointer = VMLibrary.bundleURL(named: "dev")
        try fm.createDirectory(at: pointer, withIntermediateDirectories: false)
        try location.write(to: pointer)
        XCTAssertTrue(same(try VMLibrary.find("dev"), vm))

        // An export clones next to the VM, on its disk; a clone in the library is a full copy without the holes.
        let disk = vm.url.appendingPathComponent("disk.img")
        XCTAssertTrue(fm.createFile(atPath: disk.path, contents: Data(repeating: 7, count: 1 << 20)))
        let handle = try FileHandle(forWritingTo: disk)
        try handle.truncate(atOffset: 1 << 30)
        try handle.close()
        try vm.updateConfig { $0.disks = [.init(path: "disk.img")] }
        var seen = Set<String>()
        try VMBackup.export(vm, to: root.appendingPathComponent("dev.vitrinebackup"), password: nil, vitrineVersion: "test") { _ in
            for name in (try? FileManager.default.contentsOfDirectory(atPath: mount.appendingPathComponent("VMs").path)) ?? [] { seen.insert(name) }
        }
        XCTAssertTrue(seen.contains { $0.hasPrefix(".vitrine-export-") }, "\(seen)")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: mount.appendingPathComponent("VMs").path), ["dev.vitrinevm"])
        let size = try XCTUnwrap(VMCloner.fullCopySize(of: vm))
        XCTAssertTrue((1 << 20 ..< 2 << 20).contains(size), "\(size)")
        let clone = try VMCloner.clone(vm, to: VMLibrary.bundleURL(named: "copy"), newName: "copy")
        XCTAssertNil(VMCloner.fullCopySize(of: clone))
        XCTAssertLessThan(DiskImage.allocatedSize(of: clone.url.appendingPathComponent("disk.img")), 2 << 20)
        XCTAssertTrue(fm.contentsEqual(atPath: disk.path, andPath: clone.url.appendingPathComponent("disk.img").path))
        try clone.deleteSafely()

        try detach(mount)
        mounted = nil
        XCTAssertEqual(VMLibrary.unavailable().map(\.error.problem), [.notConnected(volume: "T7")])
        let other = root.appendingPathComponent("mount 1")
        try attach(other)
        mounted = other
        XCTAssertTrue(same(try VMLibrary.find("dev"), VMBundle(url: other.appendingPathComponent("VMs/dev.vitrinevm"))))
    }

    private func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw VitrineError.io("hdiutil \(arguments.first ?? "") failed") }
    }

    // MARK: AI agents

    func testAllowingAFolderDoesNotOpenTheVMsInIt() throws {
        let vm = try moved("dev")
        let home = root.appendingPathComponent("home")
        let policy = MCPPathPolicy(home: home, libraryRoot: library, allowListURL: home.appendingPathComponent("allowed"))
        try policy.setAllowed(elsewhere.path, true)
        let config = vm.configURL.path
        for path in [config, vm.url.path, elsewhere.path] {
            XCTAssertNotNil(policy.protectedRoot(for: path), path)
        }
        XCTAssertNotNil(policy.protectedRoot(forDestination: config))
        for work in [".vitrine-move-1/disk.img", ".vitrine-new-move-1/move.json", ".vitrine-delete-1/config.json", ".vitrine-export-1/files/x", ".Trashes/501/DEV.VITRINEVM/x"] {
            XCTAssertNotNil(policy.protectedRoot(forDestination: elsewhere.appendingPathComponent(work).path), work)
        }
        XCTAssertNil(policy.protectedRoot(forDestination: elsewhere.appendingPathComponent("notes.txt").path))
        // Missing: nobody may put another one there.
        try fm.removeItem(at: vm.url)
        XCTAssertNotNil(policy.protectedRoot(forDestination: config))
        // Naming the VM itself is what the user means.
        try policy.setAllowed(vm.url.path, true)
        XCTAssertNil(policy.protectedRoot(for: config))
    }
}

private extension VMLocation.Problem {
    /// The case without its details.
    var kind: String { String("\(self)".prefix { $0 != "(" }) }
}
