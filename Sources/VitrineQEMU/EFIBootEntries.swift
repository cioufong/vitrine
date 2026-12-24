import Foundation
import VitrineCore

/// Takes the boot entries of a Virtualization.framework VM into a variable store for QEMU's aarch64
/// firmware. Both firmwares are EDK2 and store variables the same way (VariableFormat.h, UEFI 2.10 §3.1.3).
enum EFIBootEntries {
    struct Variable: Equatable { var name: String, attributes: UInt32, data: Data }

    /// The variables of `vendor` in an EDK2 store; none if it isn't one.
    static func variables(in image: Data, vendor: Data = SecureBootVars.globalVariableGuid) -> [Variable] {
        let image = Data(image) // indices from 0
        func u32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(image[at + $1]) << (8 * $1) } }
        guard image.count > 0x100, image[40..<44] == Data("_FVH".utf8) else { return [] }
        let header = Int(image[48]) | Int(image[49]) << 8
        guard header + 28 <= image.count, image[header..<header + 16] == SecureBootVars.authenticatedVariableGuid else { return [] }
        let end = min(header + u32(header + 16), image.count)
        // One that was being replaced when the VM ended counts unless its successor is there.
        var current: [Variable] = [], replaced: [Variable] = []
        var offset = (header + 28 + 3) & ~3
        while offset + SecureBootVars.variableHeaderSize <= end, image[offset] == 0xAA, image[offset + 1] == 0x55 {
            let nameSize = u32(offset + 36), dataSize = u32(offset + 40)
            let nameStart = offset + SecureBootVars.variableHeaderSize, dataStart = nameStart + nameSize
            guard nameSize >= 2, nameSize % 2 == 0, dataStart + dataSize <= end else { break }
            let state = image[offset + 2]
            if state == 0x3F || state == 0x3E, image[offset + 44..<offset + 60] == vendor {
                let units = stride(from: nameStart, to: dataStart - 2, by: 2).map { UInt16(image[$0]) | UInt16(image[$0 + 1]) << 8 }
                let variable = Variable(name: String(decoding: units, as: UTF16.self), attributes: UInt32(u32(offset + 4)),
                                        data: Data(image[dataStart..<dataStart + dataSize]))
                if state == 0x3F { current.append(variable) } else { replaced.append(variable) }
            }
            offset = (dataStart + dataSize + 3) & ~3
        }
        return current + replaced.filter { old in !current.contains { $0.name == old.name } }
    }

    /// The entries that name a partition by its ID, and their order. The others name devices of the
    /// old machine; the firmware makes its own of those.
    static func portable(_ variables: [Variable]) -> [Variable] {
        guard let order = variables.first(where: { $0.name == "BootOrder" })?.data else { return [] }
        let numbers = stride(from: 0, to: order.count - 1, by: 2).map { Int(order[$0]) | Int(order[$0 + 1]) << 8 }
        let entries = numbers.compactMap { number in
            variables.first { $0.name == String(format: "Boot%04X", number) && namesPartition($0.data) }.map { (number, $0) }
        }
        guard !entries.isEmpty else { return [] }
        let kept = entries.reduce(into: Data()) { $0 += SecureBootVars.le(UInt16($1.0)) }
        return entries.map(\.1) + [Variable(name: "BootOrder", attributes: 7, data: kept)]
    }

    /// Whether an EFI_LOAD_OPTION's path starts with a hard drive node (type 4, subtype 1) by GPT ID or MBR signature.
    private static func namesPartition(_ option: Data) -> Bool {
        var i = 6 // attributes, length of the path
        while i + 1 < option.count, option[i] != 0 || option[i + 1] != 0 { i += 2 }
        i += 2
        return i + 42 <= option.count && option[i] == 4 && option[i + 1] == 1 && option[i + 41] != 0
    }

    static let armSize = 64 << 20
    private static let volumeSize = 0xC0000, blockSize = 0x40000, headerLength = 0x48

    /// A store for the 64 MiB flash of the `virt` machine (ArmVirtPkg/VarStore.fdf.inc) with these
    /// variables. Its working area is left erased, which the firmware sets up on its first write.
    static func armStore(_ variables: [Variable], time: Date = Date()) throws -> Data {
        let le16 = { (v: Int) in SecureBootVars.le(UInt16(v)) }, le32 = { (v: Int) in SecureBootVars.le(UInt32(v)) }
        func volumeHeader(checksum: Int) -> Data {
            var h = Data(count: 16)
            h += SecureBootVars.guid("fff12b8d-7696-4c8b-a985-2747075b4f50") // gEfiSystemNvDataFvGuid
            h += SecureBootVars.le(UInt64(volumeSize)) + Data("_FVH".utf8) + le32(0x4FEFF)
            h += le16(headerLength) + le16(checksum) + le16(0) + Data([0, 2])
            return h + le32(volumeSize / blockSize) + le32(blockSize) + Data(count: 8)
        }
        let unsummed = volumeHeader(checksum: 0)
        let sum = stride(from: 0, to: unsummed.count, by: 2).reduce(0) { $0 + Int(unsummed[$1]) + Int(unsummed[$1 + 1]) << 8 }
        var start = volumeHeader(checksum: (0x10000 - sum & 0xFFFF) & 0xFFFF)
        start += SecureBootVars.authenticatedVariableGuid + le32(blockSize - headerLength) + Data([0x5A, 0xFE]) + Data(count: 6)
        for v in variables {
            start += SecureBootVars.variable(name: v.name, vendor: SecureBootVars.globalVariableGuid, attributes: v.attributes, data: v.data, time: time)
        }
        guard start.count <= blockSize / 2 else { throw VitrineError.io("the VM has too many UEFI boot entries") }
        return start + Data(repeating: 0xFF, count: volumeSize - start.count)
    }

    /// Writes `armStore` to a new file as large as the flash.
    static func writeArmStore(_ variables: [Variable], to url: URL) throws {
        try armStore(variables).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.truncate(atOffset: UInt64(armSize))
        try file.synchronize()
    }
}
