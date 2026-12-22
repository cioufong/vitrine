import Foundation

/// An empty EDK2 variable store for x86_64 guests. QEMU stopped shipping one (edk2-i386-vars.fd) in
/// 11.2, along with edk2's 32-bit builds, though its x86_64 firmware still needs it. The layout is
/// that of edk2's OvmfPkg/VarStore.fdf.inc for a 4 MiB flash: the variables, an event log, the
/// fault-tolerant write's working block and its spare space.
enum EFIVariableStore {
    static let x86Size = 0x84000
    private static let blockSize = 0x1000, variablesSize = 0x40000, workingOffset = 0x41000
    private static let headerLength = 0x48

    static let emptyX86: Data = {
        let le16 = { (v: Int) in SecureBootVars.le(UInt16(v)) }, le32 = { (v: Int) in SecureBootVars.le(UInt32(v)) }
        // EFI_FIRMWARE_VOLUME_HEADER (PiFirmwareVolume.h) with one run of blocks.
        func volumeHeader(checksum: Int) -> Data {
            var h = Data(count: 16)
            h += SecureBootVars.guid("fff12b8d-7696-4c8b-a985-2747075b4f50") // gEfiSystemNvDataFvGuid
            h += SecureBootVars.le(UInt64(x86Size)) + Data("_FVH".utf8) + le32(0x4FEFF)
            h += le16(headerLength) + le16(checksum) + le16(0) + Data([0, 2])
            return h + le32(x86Size / blockSize) + le32(blockSize) + Data(count: 8)
        }
        let unsummed = volumeHeader(checksum: 0)
        let sum = stride(from: 0, to: unsummed.count, by: 2).reduce(0) { $0 + Int(unsummed[$1]) + Int(unsummed[$1 + 1]) << 8 }
        var start = volumeHeader(checksum: (0x10000 - sum & 0xFFFF) & 0xFFFF)
        // VARIABLE_STORE_HEADER: formatted (0x5A) and healthy (0xFE).
        start += SecureBootVars.authenticatedVariableGuid + le32(variablesSize - headerLength) + Data([0x5A, 0xFE]) + Data(count: 6)

        // EFI_FAULT_TOLERANT_WORKING_BLOCK_HEADER; its CRC is taken with the CRC and state erased.
        let signature = SecureBootVars.guid("9e58292b-7c68-497d-a0ce-6500fd9f1b95")
        let queueSize = SecureBootVars.le(UInt64(blockSize - 32)), erased = Data(repeating: 0xFF, count: 4)
        let working = signature + SecureBootVars.le(crc32(signature + erased + erased + queueSize)) + Data([0xFE, 0xFF, 0xFF, 0xFF]) + queueSize

        var store = Data(repeating: 0xFF, count: x86Size)
        store.replaceSubrange(0..<start.count, with: start)
        store.replaceSubrange(workingOffset..<workingOffset + working.count, with: working)
        return store
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { c, _ in c & 1 == 1 ? c >> 1 ^ 0xEDB8_8320 : c >> 1 }
        }
    }
}
