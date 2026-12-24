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

    mutating func suggest(name newName: String, memoryGB newMemory: Int, diskGB newDisk: Int) {
        // An emptied field is no name.
        if name.value.isEmpty { name = Suggested(newName) } else { name.suggest(newName) }
        memoryGB.suggest(newMemory)
        diskGB.suggest(newDisk)
    }

    mutating func suggestMacOS() { suggest(name: "macOS", memoryGB: 8, diskGB: 80) }
}
