import Foundation

public extension VMConfig {
    /// What is different for the user once a Linux VM runs on QEMU. `message` is English, for the CLI; the app
    /// shows a translated sentence per case.
    enum QEMUConversionNote: Equatable, Sendable, CaseIterable {
        case rosettaOff, nestedVirtualizationOff, sharedFolders, noAddress

        public var message: String {
            switch self {
            case .rosettaOff: "Rosetta is off: QEMU doesn't have it, so x86_64 programs no longer run"
            case .nestedVirtualizationOff: "nested virtualization is off: QEMU doesn't have it"
            case .sharedFolders: "shared folders no longer appear in /mnt/vitrine; mount each one in the guest (`vitrinectl share list` shows how)"
            case .noAddress: "the Mac can't reach the VM by an address of its own any more; forwarded ports and `vitrinectl exec` work"
            }
        }
    }

    /// Why this VM can't be moved to QEMU whatever its state, or nil.
    var qemuConversionRefusal: String? {
        if guestOS != .linux { return "only Linux VMs can be moved to QEMU" }
        if effectiveBackend == .qemu { return "\(name) already runs on QEMU" }
        return nil
    }

    /// What `convertToQEMU` would report.
    var qemuConversionNotes: [QEMUConversionNote] {
        var notes: [QEMUConversionNote] = []
        if features.rosetta { notes.append(.rosettaOff) }
        if features.nestedVirtualization { notes.append(.nestedVirtualizationOff) }
        if !shares.isEmpty { notes.append(.sharedFolders) }
        if network.usesQEMUUserNetwork { notes.append(.noAddress) }
        return notes
    }

    /// The settings of a Virtualization.framework Linux VM for QEMU. The files in the bundle are `LinuxToQEMU`'s.
    mutating func convertToQEMU() throws {
        if let refusal = qemuConversionRefusal { throw VitrineError.invalidConfig(refusal) }
        backend = .qemu
        architecture = .aarch64
        virtualizationHardware = true
        features.rosetta = false
        features.nestedVirtualization = false
        if case .kernel(let kernel, let initrd, let commandLine)? = boot {
            // The console of QEMU's machine is a PL011 UART, not a virtio one.
            let words = commandLine.split(separator: " ", omittingEmptySubsequences: false)
                .map { $0 == "console=hvc0" ? "console=ttyAMA0" : $0 }
            boot = .kernel(kernel: kernel, initrd: initrd, commandLine: words.joined(separator: " "))
        }
    }
}
