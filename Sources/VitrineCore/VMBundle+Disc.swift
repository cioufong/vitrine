import Foundation

public extension VMBundle {
    /// Changes the disc in the drive of an old Mac that isn't running (nil: takes it out). Returns the one it had.
    @discardableResult
    func changeDisc(to disc: URL?) throws -> String? {
        if let disc { try OldMacDisc.check(disc) }
        return try withExclusiveLock {
            guard !hasSavedState else { throw VitrineError.invalidConfig("\(name) is suspended; resume it before changing its disc") }
            var before: String?
            try updateConfig {
                try $0.requireDiscDrive()
                before = $0.installMedia
                $0.installMedia = disc?.standardizedFileURL.path
                try $0.validate(bundle: self)
            }
            return before
        }
    }
}

public extension VMConfig {
    func requireDiscDrive() throws {
        guard guestOS == .oldMac else { throw VitrineError.unsupported("only old Mac VMs have a disc drive to change discs in") }
    }
}
