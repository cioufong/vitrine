import Foundation
import VitrineCore

/// Locates the QEMU installation (Homebrew or bundled with the app) and its firmware.
/// QEMU is GPL-licensed and always runs as a separate process; Vitrine never links it.
public struct QEMUEnvironment: Sendable, Equatable {
    public var binDirectory: URL
    public var shareDirectory: URL

    public init(binDirectory: URL, shareDirectory: URL) {
        self.binDirectory = binDirectory
        self.shareDirectory = shareDirectory
    }

    public static func detect() throws -> QEMUEnvironment {
        var prefixes: [URL] = []
        if let env = ProcessInfo.processInfo.environment["VITRINE_QEMU_PREFIX"] { prefixes.append(URL(fileURLWithPath: env)) }
        if let res = Bundle.main.resourceURL { prefixes.append(res.appendingPathComponent("qemu")) }
        prefixes += ["/opt/homebrew", "/usr/local"].map { URL(fileURLWithPath: $0) }
        for p in prefixes {
            let bin = p.appendingPathComponent("bin"), share = p.appendingPathComponent("share/qemu")
            if FileManager.default.isExecutableFile(atPath: bin.appendingPathComponent("qemu-system-aarch64").path),
               FileManager.default.fileExists(atPath: share.appendingPathComponent("edk2-aarch64-code.fd").path) {
                return QEMUEnvironment(binDirectory: bin, shareDirectory: share)
            }
        }
        throw VitrineError.unsupported("QEMU not found — install it with `brew install qemu` (and `brew install swtpm` for Windows 11)")
    }

    public func system(_ arch: VMConfig.Architecture) -> URL {
        switch arch {
        case .aarch64: binDirectory.appendingPathComponent("qemu-system-aarch64")
        case .x86_64: binDirectory.appendingPathComponent("qemu-system-x86_64")
        case .ppc: binDirectory.appendingPathComponent("qemu-system-ppc")
        }
    }

    /// `detect` looks for what most VMs need; the PowerPC emulator is only checked for a VM that runs on it.
    func requireSystem(_ arch: VMConfig.Architecture) throws -> URL {
        let url = system(arch)
        if arch == .ppc, !FileManager.default.isExecutableFile(atPath: url.path) {
            throw VitrineError.unsupported("this QEMU has no PowerPC emulator (\(url.path)); run `brew upgrade qemu`")
        }
        return url
    }

    /// UEFI firmware; old Macs have none (QEMU brings their OpenBIOS itself).
    public func firmwareCode(_ arch: VMConfig.Architecture) -> URL {
        shareDirectory.appendingPathComponent(arch == .aarch64 ? "edk2-aarch64-code.fd" : "edk2-x86_64-secure-code.fd")
    }

    /// Writes the empty UEFI variable store a new VM starts with.
    func writeEmptyVariableStore(_ arch: VMConfig.Architecture, to url: URL) throws {
        guard arch == .aarch64 else { return try EFIVariableStore.emptyX86.write(to: url) }
        // QEMU 11.2 renamed its template.
        let names = ["edk2-aarch64-vars.fd", "edk2-arm-vars.fd"]
        guard let template = names.map(shareDirectory.appendingPathComponent).first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw VitrineError.unsupported("QEMU's UEFI firmware is incomplete (no \(names[0]) in \(shareDirectory.path)); run `brew reinstall qemu`")
        }
        // Copying a symlink copies the link, and QEMU would then write into the template itself.
        try FileManager.default.copyItem(at: template.resolvingSymlinksInPath(), to: url)
    }

    /// Whether a UEFI variable store of `size` bytes fits the firmware Vitrine starts `arch` guests
    /// with. QEMU refuses to start with one of another size: the aarch64 `virt` machine's flash
    /// banks are 64 MiB, and the x86_64 store must fill the 4 MiB flash its code leaves. Other tools
    /// ship firmware builds with other layouts (UTM's aarch64 store is 640 KiB).
    public static func variableStoreFits(size: UInt64, _ arch: VMConfig.Architecture) -> Bool {
        arch != .ppc && size == (arch == .aarch64 ? 64 << 20 : UInt64(EFIVariableStore.x86Size))
    }

    /// swtpm (TPM 2.0 emulator) for Windows 11, if installed.
    public var swtpm: URL? {
        let candidates = [binDirectory.appendingPathComponent("swtpm"), URL(fileURLWithPath: "/opt/homebrew/bin/swtpm")]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}
