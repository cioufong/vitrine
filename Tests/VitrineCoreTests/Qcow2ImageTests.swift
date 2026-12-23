import Compression
import XCTest
@testable import VitrineCore

final class Qcow2ImageTests: XCTestCase {
    private var dir: URL!
    private var source: URL { dir.appendingPathComponent("disk.qcow2") }
    private var raw: URL { dir.appendingPathComponent("disk.raw") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-qcow2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    // MARK: Images

    private enum Cluster {
        case unallocated, zero
        /// A zero cluster that keeps its place in the file, with old data still in it.
        case zeroOverData
        case data([UInt8])
        case compressed([UInt8])
        /// A second-level entry as it is.
        case entry(UInt64)
    }

    /// Writes qcow2 the way QEMU lays it out: header, first-level table, second-level tables, data.
    /// Refcounts are left out; the converter doesn't read them.
    private struct Image {
        var version: UInt32 = 3
        var clusterBits: UInt32 = 16
        var size: UInt64
        var bytes: [UInt8] = []
        var clusterSize: Int { 1 << Int(clusterBits) }
        var l1Offset: Int { clusterSize }
        var l2Offset: Int { 2 * clusterSize }

        /// Bit 63 of a table entry, which QEMU sets on all that no snapshot shares.
        private static let copied: UInt64 = 0x8000_0000_0000_0000

        init(_ clusters: [Cluster], size: UInt64? = nil, version: UInt32 = 3, clusterBits: UInt32 = 16) {
            self.version = version
            self.clusterBits = clusterBits
            let clusterSize = 1 << Int(clusterBits)
            self.size = size ?? UInt64(clusters.count * clusterSize)
            let perTable = clusterSize / 8
            var tables = clusters.count / perTable
            if clusters.count % perTable != 0 { tables += 1 }
            let metadata = 2 + tables
            bytes = [UInt8](repeating: 0, count: metadata * clusterSize)
            put32(0x5146_49FB, at: 0)
            put32(version, at: 4)
            put32(clusterBits, at: 20)
            put64(self.size, at: 24)
            put32(UInt32(tables), at: 36)
            put64(UInt64(l1Offset), at: 40)
            if version >= 3 {
                put32(4, at: 96)
                put32(112, at: 100)
            }
            for table in 0..<tables {
                let place = l2Offset + table * clusterSize
                let entry = UInt64(place) | Self.copied
                put64(entry, at: l1Offset + table * 8)
            }
            for (index, cluster) in clusters.enumerated() {
                let entry = add(cluster)
                put64(entry, at: l2Offset + index * 8)
            }
        }

        mutating func put32(_ value: UInt32, at offset: Int) {
            withUnsafeBytes(of: value.bigEndian) { bytes.replaceSubrange(offset..<offset + 4, with: $0) }
        }

        mutating func put64(_ value: UInt64, at offset: Int) {
            withUnsafeBytes(of: value.bigEndian) { bytes.replaceSubrange(offset..<offset + 8, with: $0) }
        }

        private mutating func add(_ cluster: Cluster) -> UInt64 {
            switch cluster {
            case .unallocated: return 0
            case .zero: return 1
            case .entry(let entry): return entry
            case .zeroOverData:
                let old = [UInt8](repeating: 0xEE, count: clusterSize)
                let entry = addData(old)
                return entry | 1
            case .data(let data): return addData(data)
            case .compressed(let data): return addCompressed(Qcow2ImageTests.deflate(data))
            }
        }

        private mutating func addData(_ data: [UInt8]) -> UInt64 {
            pad(to: clusterSize)
            let offset = UInt64(bytes.count)
            bytes += data
            return offset | Self.copied
        }

        /// At an odd byte and followed by bytes that aren't part of it, as in a real image.
        mutating func addCompressed(_ stream: [UInt8]) -> UInt64 {
            bytes += [0xA5, 0xA5, 0xA5]
            if bytes.count % 2 == 0 { bytes.append(0xA5) }
            let offset = bytes.count
            bytes += stream
            let firstSector = offset / 512
            let lastSector = (bytes.count - 1) / 512
            bytes += [UInt8](repeating: 0x5A, count: 700)
            pad(to: 512)
            let shift = UInt64(70 - clusterBits)
            let length = UInt64(lastSector - firstSector) << shift
            var entry: UInt64 = 0x4000_0000_0000_0000
            entry |= length
            entry |= UInt64(offset)
            return entry
        }

        private mutating func pad(to alignment: Int) {
            while bytes.count % alignment != 0 { bytes.append(0) }
        }
    }

    private static func deflate(_ data: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: data.count + 4096)
        let count = compression_encode_buffer(&out, out.count, data, data.count, nil, COMPRESSION_ZLIB)
        precondition(count > 0)
        return Array(out[..<count])
    }

    /// Deflate without compression: blocks of up to 65535 bytes behind five bytes each.
    private static func stored(_ data: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var rest = data[...]
        while !rest.isEmpty {
            let block = rest.prefix(65535)
            rest = rest.dropFirst(65535)
            let length = UInt16(block.count)
            out.append(rest.isEmpty ? 1 : 0)
            out.append(UInt8(truncatingIfNeeded: length))
            out.append(UInt8(length >> 8))
            out.append(UInt8(truncatingIfNeeded: ~length))
            out.append(UInt8(~length >> 8))
            out += block
        }
        return out
    }

    /// Text-like bytes that deflate makes smaller.
    private static func pattern(_ seed: Int, count: Int = 65536) -> [UInt8] {
        (0..<count).map { (i: Int) -> UInt8 in
            var value: Int = (i / 7) * (seed + 3)
            value += i % 5
            let byte = UInt8(truncatingIfNeeded: value)
            return byte | 1
        }
    }

    /// 64 TB.
    private static let largestDisk: UInt64 = 0x4000_0000_0000

    private static func zeros(_ count: Int = 65536) -> [UInt8] { [UInt8](repeating: 0, count: count) }

    private func convert(_ image: Image, progress: ((Double) -> Void)? = nil) throws -> [UInt8] {
        try Data(image.bytes).write(to: source)
        try Qcow2Image.convert(source, toRaw: raw, progress: progress)
        return [UInt8](try Data(contentsOf: raw))
    }

    /// Conversion fails, says why, and leaves nothing behind.
    private func assertRefused(_ image: Image, _ reason: String, file: StaticString = #filePath, line: UInt = #line) throws {
        try Data(image.bytes).write(to: source)
        XCTAssertThrowsError(try Qcow2Image.convert(source, toRaw: raw), file: file, line: line) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains(reason), "“\(text)” doesn't mention “\(reason)”", file: file, line: line)
            XCTAssertTrue(text.contains("disk.qcow2"), "“\(text)” doesn't name the file", file: file, line: line)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path), "left a disk behind", file: file, line: line)
    }

    // MARK: Conversion

    func testRecognisesQcow2() throws {
        try Data(Image([.zero]).bytes).write(to: source)
        XCTAssertTrue(Qcow2Image.isQcow2(source))
        try Data("QFI".utf8).write(to: raw)
        XCTAssertFalse(Qcow2Image.isQcow2(raw))
        XCTAssertFalse(Qcow2Image.isQcow2(dir.appendingPathComponent("missing")))
    }

    func testConvertsEveryKindOfCluster() throws {
        let a = Self.pattern(1), b = Self.pattern(2), c = Self.pattern(3)
        let image = Image([.data(a), .unallocated, .compressed(b), .zero, .zeroOverData, .compressed(c), .data(b)])
        var expected = a
        expected += Self.zeros()
        expected += b
        expected += Self.zeros(131072)
        expected += c
        expected += b
        XCTAssertTrue(try convert(image) == expected)
    }

    func testConvertsVersion2() throws {
        let a = Self.pattern(1), b = Self.pattern(2)
        var image = Image([.unallocated, .data(a), .compressed(b)], version: 2)
        // Version 2 ends at byte 72: what follows isn't a feature list.
        image.put64(.max, at: 72)
        var expected = Self.zeros()
        expected += a
        expected += b
        XCTAssertTrue(try convert(image) == expected)
    }

    func testSizeThatIsNoMultipleOfTheClusterSize() throws {
        let a = Self.pattern(1), b = Self.pattern(2)
        let size = 67072
        var expected = a
        expected += b[..<1536]
        for last in [Cluster.data(b), .compressed(b)] {
            try? FileManager.default.removeItem(at: raw)
            let out = try convert(Image([.data(a), last], size: UInt64(size)))
            XCTAssertEqual(out.count, size)
            XCTAssertTrue(out == expected)
        }
    }

    func testFileMayEndWithTheDisk() throws {
        // The last cluster's bytes past the end of the disk needn't be in the file.
        var image = Image([.data(Self.pattern(1))], size: 1536)
        image.bytes.removeLast(65536 - 1536)
        XCTAssertTrue(try convert(image) == Array(Self.pattern(1)[..<1536]))
    }

    func testSmallClustersAndSeveralTables() throws {
        // 512-byte clusters: 64 entries a table.
        var clusters: [Cluster] = []
        var expected: [UInt8] = []
        for i in 0..<200 {
            let data = Self.pattern(i, count: 512)
            switch i % 3 {
            case 0: clusters.append(.unallocated)
            case 1: clusters.append(.data(data))
            default: clusters.append(.compressed(data))
            }
            expected += i % 3 == 0 ? Self.zeros(512) : data
        }
        XCTAssertTrue(try convert(Image(clusters, clusterBits: 9)) == expected)
    }

    func testLargestClusters() throws {
        let a = Self.pattern(1, count: 2_097_152)
        let b = Self.pattern(2, count: 2_097_152)
        var expected = a
        expected += b
        XCTAssertTrue(try convert(Image([.compressed(a), .data(b)], clusterBits: 21)) == expected)
    }

    func testMissingTableReadsAsZeros() throws {
        var image = Image([.data(Self.pattern(1))])
        image.put64(0, at: image.l1Offset)
        XCTAssertTrue(try convert(image) == Self.zeros())
    }

    func testDiskIsSparse() throws {
        // 512 MiB with one cluster in use, and one that is stored but holds only zeros.
        let size: UInt64 = 536_870_912
        let image = Image([.data(Self.pattern(1)), .data(Self.zeros())], size: size)
        try Data(image.bytes).write(to: source)
        try Qcow2Image.convert(source, toRaw: raw)
        XCTAssertEqual(DiskImage.virtualSize(of: raw), size)
        XCTAssertLessThanOrEqual(DiskImage.allocatedSize(of: raw), 65536)
    }

    func testReportsProgress() throws {
        var seen: [Double] = []
        _ = try convert(Image([.data(Self.pattern(1)), .zero, .data(Self.pattern(2))])) { seen.append($0) }
        XCTAssertEqual(seen, seen.sorted())
        XCTAssertEqual(seen.last, 1)
    }

    func testReportsProgressInSteps() throws {
        // An app would otherwise be told tens of thousands of times.
        var seen: [Double] = []
        var image = Image([.data(Self.pattern(1, count: 512))], size: 2_048_000, clusterBits: 9)
        for index in 1..<64 {
            let entry = image.addCompressed(Self.deflate(Self.pattern(index, count: 512)))
            image.put64(entry, at: image.l2Offset + index * 8)
        }
        // The other 62 first-level entries are empty.
        image.put32(64, at: 36)
        _ = try convert(image) { seen.append($0) }
        XCTAssertLessThanOrEqual(seen.count, 101)
        XCTAssertGreaterThan(seen.count, 40)
        XCTAssertEqual(seen, seen.sorted())
        XCTAssertEqual(seen.filter { $0 == 1 }.count, 1)
        XCTAssertEqual(seen.last, 1)
    }

    /// Entries worked out by hand from the format's description, not by the builder above: the start
    /// is in the low bits, the number of further sectors in the bits below 62.
    func testReadsCompressedEntriesWorkedOutByHand() throws {
        struct Sample { var bits: UInt32, offset: Int, entry: UInt64 }
        let samples = [
            Sample(bits: 9, offset: 0x605, entry: 0x6000_0000_0000_0605),        // 1 further sector, from bit 61
            Sample(bits: 12, offset: 0x31FF, entry: 0x6400_0000_0000_31FF),      // 9, from bit 58
            Sample(bits: 16, offset: 0x3_0005, entry: 0x6000_0000_0003_0005),    // 128, from bit 54
            Sample(bits: 21, offset: 0x60_0005, entry: 0x6000_0000_0060_0005),   // 4096, from bit 49
        ]
        for sample in samples {
            try? FileManager.default.removeItem(at: raw)
            let data = Self.pattern(5, count: 1 << Int(sample.bits))
            var image = Image([.entry(sample.entry)], clusterBits: sample.bits)
            image.bytes += [UInt8](repeating: 0xA5, count: sample.offset - image.bytes.count)
            image.bytes += Self.stored(data)
            XCTAssertTrue(try convert(image) == data, "cluster bits \(sample.bits)")
        }
    }

    /// `qemu-img convert -c -O qcow2 -o cluster_size=512` of five clusters: text, a ramp, nothing,
    /// text, one repeated byte. Three of the four streams share a cluster of the file.
    func testReadsAnImageMadeByQEMU() throws {
        var bytes = [UInt8](repeating: 0, count: 3072)
        func put(_ hex: String, at offset: Int) {
            let digits = Array(hex.utf8)
            for index in stride(from: 0, to: digits.count, by: 2) {
                let pair = String(decoding: digits[index...index + 1], as: UTF8.self)
                bytes[offset + index / 2] = UInt8(pair, radix: 16)!
            }
        }
        put("514649fb000000030000000000000000", at: 0x0)
        put("00000000000000090000000000000a00", at: 0x10)
        put("00000000000000010000000000000600", at: 0x20)
        put("00000000000002000000000100000000", at: 0x30)
        put("00000004000000700000000000000000", at: 0x60)
        put("0000000000000400", at: 0x200)
        put("000100010001000100010004", at: 0x400)
        put("8000000000000800", at: 0x600)
        put("4000000000000a004000000000000a0f", at: 0x800)
        put("00000000000000004000000000000b23", at: 0x810)
        put("4000000000000b3a", at: 0x820)
        put("2bcb2c29cacc4b55281ba547240d006360e7139551d632b4b077f30d894eca2c", at: 0xa00)
        put("28af6bed993c6be18af5dbf61e397de9e683e7efbefe61e612949057d335b176", at: 0xa20)
        put("f20c088f4bcd29ae6aece89f3677c9ea4d3b0f1c3f77f5cee3571f7ffc67e315", at: 0xa40)
        put("9156d23430b773f5098e4accc82fab6de99e3473c1f2755bf71c3e75f1c6fd67", at: 0xa60)
        put("6fbffc66e214109753d531b672f4f00f8b4dc92eaa6c68ef9b3a67f1aa8d3bf6", at: 0xa80)
        put("1f3b7be5f6a3971fbeff63e5119652d4d037b375f10e8a4c48cf2bad69ee9a38", at: 0xaa0)
        put("63feb2b55b761f3a79e1fabda76f3eff62e4e0179355d136b27470f70b8d49ce", at: 0xac0)
        put("2aaca86feb9d327bd1ca0ddbf71d3d73f9d6c317efbffd65e116925450d733b5", at: 0xae0)
        put("71f60a8c884fcb2da96eea9c307dded2359b771d3c71fedadd27af3ffd6418e1", at: 0xb00)
        put("fe07002b4cce2f375248ce292d2e492dd2d3d32b1ce58f283e0013141c052319", at: 0xb20)
        try Data(bytes).write(to: source)
        try Qcow2Image.convert(source, toRaw: raw)

        let text = "vitrine ", other = "qcow2 cluster..."
        var expected = [UInt8](String(repeating: text, count: 64).utf8)
        expected += (0..<512).map { UInt8(truncatingIfNeeded: $0 * 7) }
        expected += Self.zeros(512)
        expected += [UInt8](String(repeating: other, count: 32).utf8)
        expected += [UInt8](repeating: 0x11, count: 512)
        XCTAssertTrue([UInt8](try Data(contentsOf: raw)) == expected)
    }

    func testReadsClustersPast4GiB() throws {
        let a = Self.pattern(1), b = Self.pattern(2)
        // Stored at 5 GiB, compressed at 6 GiB and 5 bytes, with 128 further sectors.
        let image = Image([.entry(0x8000_0001_4000_0000), .entry(0x6000_0001_8000_0005)])
        try Data(image.bytes).write(to: source)
        let file = try FileHandle(forWritingTo: source)
        try file.seek(toOffset: 0x1_4000_0000)
        try file.write(contentsOf: Data(a))
        try file.seek(toOffset: 0x1_8000_0005)
        try file.write(contentsOf: Data(Self.stored(b)))
        try file.close()
        try Qcow2Image.convert(source, toRaw: raw)
        var expected = a
        expected += b
        XCTAssertTrue([UInt8](try Data(contentsOf: raw)) == expected)
    }

    func testManyStreamsInOneClusterOfTheFile() throws {
        let clusters = (0..<40).map { Cluster.compressed(Self.pattern($0)) }
        let expected = (0..<40).flatMap { Self.pattern($0) }
        XCTAssertTrue(try convert(Image(clusters)) == expected)
        // Zeros are what deflate shrinks the most.
        try FileManager.default.removeItem(at: raw)
        let zeros = [Cluster](repeating: .compressed(Self.zeros()), count: 300)
        XCTAssertTrue(try convert(Image(zeros)) == Self.zeros(19_660_800))
    }

    func testSaysWhichDiskCouldNotBeRemoved() throws {
        try Data(Image([.data(Self.pattern(1)), .entry(2)]).bytes).write(to: source)
        let folder = dir!
        defer { chmod(folder.path, 0o755) }
        XCTAssertThrowsError(try Qcow2Image.convert(source, toRaw: raw) { _ in chmod(folder.path, 0o555) }) { error in
            let text = error.localizedDescription
            XCTAssertTrue(text.contains(self.raw.path), text)
            XCTAssertTrue(text.contains("Permission denied"), text)
            XCTAssertTrue(text.contains("not possible"), "the first reason is missing: \(text)")
        }
        // At least it takes up no space.
        XCTAssertEqual(DiskImage.allocatedSize(of: raw), 0)
    }

    func testNeverReplacesAFile() throws {
        try Data(Image([.data(Self.pattern(1))]).bytes).write(to: source)
        try Data("mine".utf8).write(to: raw)
        XCTAssertThrowsError(try Qcow2Image.convert(source, toRaw: raw)) {
            XCTAssertTrue($0.localizedDescription.contains("already exists"), $0.localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: raw), Data("mine".utf8))
    }

    func testCancellingRemovesTheDisk() async throws {
        try Data(Image([.data(Self.pattern(1)), .data(Self.pattern(2))]).bytes).write(to: source)
        let (source, raw) = (self.source, self.raw)
        let run = Task.detached { () -> (existed: Bool, clusters: Int) in
            var existed = false
            var clusters = 0
            do {
                try Qcow2Image.convert(source, toRaw: raw) { _ in
                    clusters += 1
                    existed = FileManager.default.fileExists(atPath: raw.path)
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                XCTFail("wasn't cancelled")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            return (existed, clusters)
        }
        let seen = await run.value
        XCTAssertTrue(seen.existed)
        XCTAssertEqual(seen.clusters, 1, "went on after being cancelled")
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
    }

    // MARK: Refused features

    func testRefusesABackingFile() throws {
        var image = Image([.zero])
        image.put64(512, at: 8)
        image.put32(10, at: 16)
        try assertRefused(image, "another image")
    }

    func testRefusesEncryption() throws {
        for method: UInt32 in [1, 2] {
            var image = Image([.zero])
            image.put32(method, at: 32)
            try assertRefused(image, "encrypted")
        }
    }

    func testRefusesIncompatibleFeatures() throws {
        let features: [Int: String] = [1: "marked as damaged", 2: "external data file", 4: "subclusters",
                                       5: "newer", 63: "newer"]
        for (bit, reason) in features {
            var image = Image([.zero])
            let mask: UInt64 = 1 << UInt64(bit)
            image.put64(mask, at: 72)
            try assertRefused(image, reason)
        }
    }

    func testReadsAnImageThatWasNotClosed() throws {
        // The dirty bit is about the reference counts, which aren't used here.
        var image = Image([.data(Self.pattern(1))])
        image.put64(1, at: 72)
        XCTAssertTrue(try convert(image) == Self.pattern(1))
    }

    func testRefusesOtherCompression() throws {
        // The feature bit and the type have to agree.
        let cases: [(UInt64, UInt8, String)] = [(8, 1, "zstd"), (0, 1, "zstd"), (8, 2, "compression"), (8, 0, "compression")]
        for (features, type, reason) in cases {
            var image = Image([.zero])
            image.put64(features, at: 72)
            image.bytes[104] = type
            try assertRefused(image, reason)
        }
        // A header without the field can't have a type other than deflate.
        var image = Image([.compressed(Self.pattern(1))])
        image.put32(104, at: 100)
        image.bytes[104] = 1
        XCTAssertTrue(try convert(image) == Self.pattern(1))
    }

    func testRefusesOtherVersionsAndFormats() throws {
        for version: UInt32 in [0, 1, 4] {
            var image = Image([.zero])
            image.put32(version, at: 4)
            try assertRefused(image, "version \(version)")
        }
        var image = Image([.zero])
        image.bytes[0] = 0
        try assertRefused(image, "isn't a qcow2 image")
    }

    // MARK: Damaged and crafted images

    func testRefusesBadHeaders() throws {
        for bits: UInt32 in [0, 8, 22, 64, .max] {
            var image = Image([.zero])
            image.put32(bits, at: 20)
            try assertRefused(image, "cluster size")
        }
        for length: UInt32 in [0, 72, 103, 107, 65544, .max] {
            var image = Image([.zero])
            image.put32(length, at: 100)
            try assertRefused(image, "header")
        }
    }

    func testRefusesImpossibleSizes() throws {
        for size: UInt64 in [0, Self.largestDisk + 1, 0x8000_0000_0000_0000, .max] {
            var image = Image([.zero])
            image.put64(size, at: 24)
            try assertRefused(image, "size")
        }
    }

    func testRefusesAFirstLevelTableThatDoesNotFit() throws {
        // Shorter than the disk needs.
        var image = Image([.zero])
        image.put64(Self.largestDisk, at: 24)
        try assertRefused(image, "table")
        image.put32(0, at: 36)
        try assertRefused(image, "table")
        // Even when what follows in the file would do.
        var one = Image([.zero])
        one.put32(0, at: 36)
        try assertRefused(one, "table")
        // Claims all the entries, but they aren't in the file.
        image.put32(.max, at: 36)
        try assertRefused(image, "table")
        // The largest disk with the smallest clusters would need a table of 16 GB.
        var small = Image([.zero], clusterBits: 9)
        small.put64(Self.largestDisk, at: 24)
        small.put32(.max, at: 36)
        try assertRefused(small, "table")

        // Between two clusters, past the end, and where adding the length overflows.
        for offset: UInt64 in [0x1_0008, 0x100_0000_0000, .max, 0xFFFF_FFFF_FFFF_0000] {
            var image = Image([.zero])
            image.put64(offset, at: 40)
            try assertRefused(image, "table")
        }
    }

    func testRefusesBadSecondLevelTables() throws {
        // Between two clusters, past the end (twice), and with bits that have no meaning (twice).
        for entry: UInt64 in [0x8000_0000_0002_0200, 0x8000_0100_0000_0000, 0x80FF_FFFF_FFFF_0000,
                              0x0000_0000_0002_0001, 0x0100_0000_0002_0000] {
            var image = Image([.zero])
            image.put64(entry, at: image.l1Offset)
            try assertRefused(image, "table")
        }
    }

    func testRefusesBadDataClusters() throws {
        // As above.
        for entry: UInt64 in [0x8000_0000_0002_0200, 0x8000_0100_0000_0000, 0x80FF_FFFF_FFFF_0000,
                              0x0000_0000_0002_0002, 0x0100_0000_0002_0000] {
            // After a good cluster, so the disk has already been started.
            try assertRefused(Image([.data(Self.pattern(1)), .entry(entry)]), "cluster")
        }
        // Version 2 has no zero clusters.
        try assertRefused(Image([.entry(1)], version: 2), "cluster")
    }

    // A few kilobytes could otherwise fill any disk, or be read for hours.

    func testRefusesATableUsedTwice() throws {
        var image = Image([Cluster](repeating: .zero, count: 128), clusterBits: 9)
        image.put64(UInt64(image.l2Offset), at: image.l1Offset + 8)
        try assertRefused(image, "used twice")
    }

    func testRefusesADataClusterUsedTwice() throws {
        for data in [Self.pattern(1), Self.zeros()] {
            try assertRefused(Image([.data(data), .zero, .entry(0x8000_0000_0003_0000)]), "used twice")
        }
    }

    func testRefusesATableUsedAsData() throws {
        // The first- and the second-level table.
        for entry: UInt64 in [0x8000_0000_0001_0000, 0x8000_0000_0002_0000] {
            try assertRefused(Image([.data(Self.pattern(1)), .entry(entry)]), "used twice")
        }
        // The first table as a second-level table, and the header as the first table.
        var image = Image([.zero])
        image.put64(0x1_0000, at: image.l1Offset)
        try assertRefused(image, "used twice")
        image.put64(0, at: 40)
        try assertRefused(image, "used twice")
        // Data that a later first-level entry takes for a table.
        var late = Image([Cluster](repeating: .zero, count: 128), clusterBits: 9)
        late.bytes += Self.zeros(512)
        late.put64(0x800, at: late.l2Offset)
        late.put64(0x800, at: late.l1Offset + 8)
        try assertRefused(late, "used twice")
    }

    func testRefusesACompressedClusterUsedOverAndOver() throws {
        var image = Image([.compressed(Self.zeros())], size: 536_870_912)
        let entry = image.addCompressed(Self.deflate(Self.zeros()))
        for index in 1..<8192 { image.put64(entry, at: image.l2Offset + index * 8) }
        try assertRefused(image, "more compressed data")
    }

    func testRefusesCompressedClustersOutsideTheFile() throws {
        // Far past the end, the largest offset there is, and a good offset with the largest length.
        for entry: UInt64 in [0x4000_0100_0000_0000, 0x403F_FFFF_FFFF_FFFF, 0x7FC0_0000_0002_0000] {
            try assertRefused(Image([.data(Self.pattern(1)), .entry(entry)]), "cluster")
        }
    }

    func testRefusesACompressedClusterThatReachesPastTheFile() throws {
        // The data is all there, but the entry claims the largest length.
        var image = Image([.compressed(Self.pattern(1))])
        image.bytes[image.l2Offset] |= 0x3F
        image.bytes[image.l2Offset + 1] |= 0xC0
        try assertRefused(image, "outside the file")
    }

    func testRefusesACompressedClusterWithoutAnEnd() throws {
        // A whole cluster in a stored block that isn't the last, and there the file ends.
        var image = Image([.zero], clusterBits: 9)
        let offset = UInt64(image.bytes.count)
        image.bytes += [0x00, 0x00, 0x02, 0xFF, 0xFD]
        image.bytes += Self.pattern(1, count: 512)
        let oneMoreSector: UInt64 = 0x6000_0000_0000_0000
        image.put64(oneMoreSector | offset, at: image.l2Offset)
        try assertRefused(image, "compressed cluster doesn't hold")
    }

    func testRefusesCompressedClustersOfTheWrongLength() throws {
        for count in [65535, 65537, 1, 200_000] {
            try assertRefused(Image([.data(Self.pattern(1)), .compressed(Self.pattern(2, count: count))]), "compressed cluster")
        }
    }

    func testRefusesCompressedClustersThatDoNotDecode() throws {
        var image = Image([.compressed(Self.pattern(1))])
        // The descriptor covers one byte of the stream, up to the end of its sector.
        let stream = Self.deflate(Self.pattern(1))
        while image.bytes.count % 512 != 511 { image.bytes.append(0) }
        let offset = image.bytes.count
        image.bytes += stream
        let cutOff: UInt64 = 0x4000_0000_0000_0000 | UInt64(offset)
        image.put64(cutOff, at: image.l2Offset)
        try assertRefused(image, "compressed cluster")
        // Not deflate at all: 0xFF starts a block of a type that doesn't exist.
        var garbage = Image([.zero])
        let entry = garbage.addCompressed([UInt8](repeating: 0xFF, count: 600))
        garbage.put64(entry, at: garbage.l2Offset)
        try assertRefused(garbage, "compressed cluster")
    }

    func testRefusesATruncatedFile() throws {
        let image = Image([.data(Self.pattern(1)), .compressed(Self.pattern(2)), .data(Self.pattern(3))])
        // In the magic, both headers, the first- and the second-level table, and each kind of data.
        let allButOne: Int = image.bytes.count - 1
        var ends: [String: [Int]] = [:]
        ends["qcow2"] = [0, 3]
        ends["header"] = [4, 71, 103, 111]
        ends["table"] = [65535, 65536, 65543, 131071, 131072, 196607]
        ends["cluster"] = [196608, 262143, 262144, 262244, allButOne]
        for (reason, lengths) in ends {
            for length in lengths {
                var short = image
                short.bytes.removeLast(image.bytes.count - length)
                try assertRefused(short, reason)
            }
        }
    }

    func testRefusesAFolder() throws {
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        XCTAssertThrowsError(try Qcow2Image.convert(source, toRaw: raw))
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
    }
}
