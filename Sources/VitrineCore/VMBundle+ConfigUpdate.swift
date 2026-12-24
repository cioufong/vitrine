import Foundation

public extension VMBundle {
    /// Changes the saved configuration: loads it fresh, applies `change`, saves it if anything
    /// changed, and returns the result. Writers that go through here serialize on a short lock on
    /// the bundle directory (independent of the run lock, which a running VM's owner holds), so
    /// two of them changing different settings both keep their change. Not reentrant: don't call
    /// it from inside `change`.
    @discardableResult
    func updateConfig(_ change: (inout VMConfig) throws -> Void) throws -> VMConfig {
        try withConfigLock {
            var config = try loadConfig()
            let before = config
            try change(&config)
            if config != before { try saveConfig(config) }
            return config
        }
    }

    /// `discardSavedState`, then what a stop without a saved state does once the 3D driver was
    /// removed (`VMConfig.finishWindows3DDriverRemovalAtStop`): the next start boots from disk, so
    /// Basic display goes off for it. Returns whether the config changed. When a state file
    /// survives the delete, that throws and the config is left alone (`hasSavedState` is still true).
    @discardableResult
    func discardSavedStateFinishingWindows3DDriverRemoval() throws -> Bool {
        try discardSavedState()
        var changed = false
        try updateConfig { changed = $0.finishWindows3DDriverRemovalAtStop(hasSavedState: false) }
        return changed
    }

    /// For writers that need more than `updateConfig`: load the configuration in `body` and save it there with `saveConfig`.
    /// Not reentrant either.
    func withConfigLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return try body() } // loadConfig reports what is wrong with the bundle
        defer { close(fd) } // also drops the lock
        // A file system that can't lock a directory (some network volumes) gets the edit unlocked,
        // as before, rather than no edit at all.
        while flock(fd, LOCK_EX) != 0, errno == EINTR {}
        return try body()
    }
}
