import Foundation
import VitrineCore
import VitrineQEMU

/// The disc drive of an old Mac.
extension VirtualMachineController {
    /// Puts another disc in the drive, or takes the one in it out (nil), whether the VM runs or not. It stays that way.
    public func changeDisc(to disc: URL?) async throws {
        try config.requireDiscDrive()
        guard state == .running || state == .paused else {
            guard state == .stopped || state == .suspended || state == .error, !hasLiveBackend else {
                throw VitrineError.invalidConfig("\(bundle.name) is busy; try again in a moment")
            }
            try bundle.changeDisc(to: disc)
            reloadConfig()
            return
        }
        guard let qemu else { throw VitrineError.invalidConfig("\(bundle.name) isn't running") }
        if let disc {
            if config.features.isolated { throw VMConfig.isolated(bundle.name, "it gets no other disc while it runs") }
            try OldMacDisc.check(disc)
        }
        try await qemu.changeDisc(to: disc)
        try updateConfig { $0.installMedia = disc?.standardizedFileURL.path }
        log.write(disc.map { "disc inserted: \($0.path)" } ?? "disc ejected")
    }

    /// Before a start: refuses one from the disc that can't be, and notes a disc whose file is gone.
    func checkDisc(fromDisc: Bool) throws {
        if fromDisc {
            if hasSavedState { throw VitrineError.invalidConfig("\(bundle.name) is suspended; resume it and shut it down before starting from the disc") }
            guard let path = config.installMedia else { throw VitrineError.invalidConfig("there is no disc in \(bundle.name)'s drive") }
            try OldMacDisc.check(bundle.resolve(path))
        } else if config.guestOS == .oldMac, let path = config.installMedia, config.oldMacDisc(in: bundle) == nil {
            log.write("the drive is empty: \(bundle.resolve(path).path) is gone or can't be used")
        }
    }
}
