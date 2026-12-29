import VitrineCore

/// A setting that follows the choice of the system until the user changes it.
struct Suggested<Value: Equatable>: Equatable {
    var value: Value
    private var suggested: Value

    init(_ value: Value) { self.value = value; suggested = value }

    mutating func suggest(_ new: Value) {
        guard value == suggested else { return }
        value = new
        suggested = new
    }
}

/// What the Installation Assistant proposes for a new VM. It starts with macOS.
struct NewVMSettings: Equatable {
    var name = Suggested("macOS")
    var memoryGB = Suggested(8)
    var diskGB = Suggested(80)
    /// An old Mac's own: far smaller than any other guest's, and not in whole GB.
    var oldMacMemoryMiB = Suggested(VMConfig.OldMacSystem.osx.defaultMemoryMiB)
    var oldMacDiskGB = Suggested(Int(VMConfig.OldMacSystem.osx.defaultDiskBytes >> 30))

    mutating func suggest(name newName: String, memoryGB newMemory: Int, diskGB newDisk: Int) {
        suggest(name: newName)
        memoryGB.suggest(newMemory)
        diskGB.suggest(newDisk)
    }

    private mutating func suggest(name newName: String) {
        // An emptied field is no name.
        if name.value.isEmpty { name = Suggested(newName) } else { name.suggest(newName) }
    }

    mutating func suggestOldMac(_ system: VMConfig.OldMacSystem) {
        suggest(name: system == .os9 ? "Mac OS 9" : "Mac OS X")
        oldMacMemoryMiB.suggest(system.defaultMemoryMiB)
        oldMacMemoryMiB.value = min(max(oldMacMemoryMiB.value, system.memoryLimits.lowerBound), system.memoryLimits.upperBound)
        oldMacDiskGB.suggest(Int(system.defaultDiskBytes >> 30))
    }

    mutating func suggestMacOS() { suggest(name: "macOS", memoryGB: 8, diskGB: 80) }
}
