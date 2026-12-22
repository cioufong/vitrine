import Foundation
import VitrineCore

/// `vitrinectl exec <name> [--] <command…>`. Everything after the name goes to the guest as typed,
/// options included, joined with spaces like ssh does.
struct ExecRequest: Equatable {
    var vm: String
    var command: String

    init(_ words: ArraySlice<String>) throws {
        let usage = VitrineError.invalidConfig("usage: vitrinectl exec <name> [--] <command…>")
        guard let vm = words.first, !vm.hasPrefix("-") else { throw usage }
        var rest = words.dropFirst()
        if rest.first == "--" { rest = rest.dropFirst() }
        command = rest.joined(separator: " ")
        self.vm = vm
        guard !command.isEmpty else { throw usage }
    }
}

/// Throws unless `bundle`, which may have been given as any path, is a VM: `delete` removes the whole
/// folder for good. A VM with a damaged config.json, or one in the library left half created without
/// a config, can still be deleted.
func checkDeletable(_ bundle: VMBundle) throws {
    let fm = FileManager.default
    let url = bundle.url // as `deleteSafely` uses it: collapsing `..` here could check another folder
    let type = (try? fm.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType // not following a symlink
    guard url.pathExtension == VMBundle.pathExtension, type == .typeDirectory,
          fm.fileExists(atPath: bundle.configURL.path)
            || MCPPathPolicy.resolve(url.deletingLastPathComponent().path) == MCPPathPolicy.resolve(VMLibrary.root.path) else {
        throw VitrineError.invalidConfig("\(url.path) is not a VM (a .\(VMBundle.pathExtension) folder with a config.json); nothing was deleted")
    }
}
