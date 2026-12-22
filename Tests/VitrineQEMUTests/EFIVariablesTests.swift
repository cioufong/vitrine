import XCTest
@testable import VitrineQEMU
import VitrineCore

/// The per-VM UEFI variable store, with what the different QEMU versions install.
final class EFIVariablesTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var share: URL { root.appendingPathComponent("qemu/share/qemu") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-efivars-\(UUID())")
        try fm.createDirectory(at: root.appendingPathComponent("qemu/bin"), withIntermediateDirectories: true)
        try fm.createDirectory(at: share, withIntermediateDirectories: true)
        let exe = root.appendingPathComponent("qemu/bin/qemu-system-aarch64")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try Data().write(to: share.appendingPathComponent("edk2-aarch64-code.fd"))
        setenv("VITRINE_QEMU_PREFIX", root.appendingPathComponent("qemu").path, 1)
    }

    override func tearDownWithError() throws {
        unsetenv("VITRINE_QEMU_PREFIX")
        try? fm.removeItem(at: root)
    }

    private func machine(_ arch: VMConfig.Architecture, secureBoot: Bool = false) throws -> QEMUMachine {
        var config = VMConfig(name: "q", guestOS: .linux, cpuCount: 2, memoryMiB: 2048)
        config.backend = .qemu
        config.architecture = arch
        config.features.secureBoot = secureBoot
        let bundle = try VMBundle.create(at: root.appendingPathComponent("q-\(UUID().uuidString.prefix(6)).vitrinevm"), config: config)
        return try QEMUMachine(bundle: bundle, config: config)
    }

    /// A template as large as the real one (sparse), recognisable by its first bytes.
    private func writeTemplate(_ url: URL) throws {
        try Data("template".utf8).write(to: url)
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: 64 << 20)
        try h.close()
    }

    private func start(of url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        return String(decoding: try h.read(upToCount: 8) ?? Data(), as: UTF8.self)
    }

    private func isRegular(_ url: URL) throws -> Bool {
        try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular
    }

    /// QEMU 11.2 renamed the template.
    func testArmTemplateUnderEitherName() throws {
        for name in ["edk2-aarch64-vars.fd", "edk2-arm-vars.fd"] {
            let template = share.appendingPathComponent(name)
            try writeTemplate(template)
            let m = try machine(.aarch64)
            try m.prepareEFIVariables()
            XCTAssertEqual(try start(of: m.bundle.efiVarsURL), "template", name)
            try fm.removeItem(at: template)
        }
    }

    /// Homebrew may install the template as a link: the VM needs a copy of the file, or QEMU writes
    /// the guest's variables into the one every VM starts from.
    func testALinkedTemplateIsCopiedNotLinked() throws {
        let real = root.appendingPathComponent("vars.fd")
        try writeTemplate(real)
        try fm.createSymbolicLink(at: share.appendingPathComponent("edk2-arm-vars.fd"), withDestinationURL: real)
        let m = try machine(.aarch64)
        try m.prepareEFIVariables()
        XCTAssertTrue(try isRegular(m.bundle.efiVarsURL))
        XCTAssertEqual(try start(of: m.bundle.efiVarsURL), "template")
    }

    /// A store an earlier version left as a link is replaced by a file of the VM's own.
    func testALinkedStoreIsReplaced() throws {
        let real = root.appendingPathComponent("vars.fd")
        try writeTemplate(real)
        try writeTemplate(share.appendingPathComponent("edk2-aarch64-vars.fd"))
        for arch in [VMConfig.Architecture.aarch64, .x86_64] {
            let m = try machine(arch)
            try fm.createSymbolicLink(at: m.bundle.efiVarsURL, withDestinationURL: real)
            try m.prepareEFIVariables()
            XCTAssertTrue(try isRegular(m.bundle.efiVarsURL), "\(arch)")
        }
        XCTAssertEqual(try start(of: real), "template")
    }

    func testAMissingArmTemplateSaysWhatToDo() throws {
        XCTAssertThrowsError(try machine(.aarch64).prepareEFIVariables()) {
            XCTAssertTrue($0.localizedDescription.contains("brew reinstall qemu"), $0.localizedDescription)
        }
    }

    /// QEMU 11.2 has no x86_64 template at all.
    func testX86StoreNeedsNoTemplate() throws {
        let m = try machine(.x86_64)
        try m.prepareEFIVariables()
        XCTAssertEqual(try Data(contentsOf: m.bundle.efiVarsURL), EFIVariableStore.emptyX86)
        // An existing store is the VM's own.
        try Data("kept".utf8).write(to: m.bundle.efiVarsURL)
        try m.prepareEFIVariables()
        XCTAssertEqual(try Data(contentsOf: m.bundle.efiVarsURL), Data("kept".utf8))

        let secure = try machine(.x86_64, secureBoot: true)
        try secure.prepareEFIVariables()
        let enrolled = try Data(contentsOf: secure.bundle.efiVarsURL)
        XCTAssertEqual(Array(enrolled[0x64..<0x67]), [0xAA, 0x55, 0x3F])
    }

    /// The layout of edk2's OvmfPkg/VarStore.fdf.inc for a 4 MiB flash.
    func testEmptyX86Store() {
        let d = EFIVariableStore.emptyX86
        XCTAssertEqual(d.count, (4 << 20) - 3_653_632, "with the code image it fills the flash")
        func hex(_ r: Range<Int>) -> String { d[r].map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual(hex(0..<0x64), "00000000000000000000000000000000" + "8d2bf1ff96768b4ca9852747075b4f50"
            + "0040080000000000" + "5f465648" + "fffe0400" + "4800" + "afb8" + "0000" + "00" + "02"
            + "8400000000100000" + "0000000000000000"
            + "782cf3aa7b949a43a1802e144ec37792" + "b8ff0300" + "5afe0000" + "00000000")
        XCTAssertEqual(hex(0x41000..<0x41020), "2b29589e687c7d49a0ce6500fd9f1b95" + "2caf2c64" + "feffffff" + "e00f000000000000")
        XCTAssertTrue(d[0x64..<0x41000].allSatisfy { $0 == 0xFF } && d[0x41020...].allSatisfy { $0 == 0xFF })
    }
}
