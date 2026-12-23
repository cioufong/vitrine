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

        init(_ clusters: [Cluster], size: UInt64? = nil, version: UInt32 = 3, clusterBits: UInt32 = 16) {
            self.version = version
            self.clusterBits = clusterBits
            self.size = size ?? UInt64(clusters.count) << UInt64(clusterBits)
            let perTable = clusterSize / 8
            let tables = max(1, (clusters.count + perTable - 1) / perTable)
            bytes = [UInt8](repeating: 0, count: (2 + tables) * clusterSize)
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
                put64(UInt64(l2Offset + table * clusterSize) | 1 << 63, at: l1Offset + table * 8)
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
            case .zeroOverData: return addData([UInt8](repeating: 0xEE, count: clusterSize)) | 1
            case .data(let data): return addData(data)
            case .compressed(let data): return addCompressed(Qcow2ImageTests.deflate(data))
            }
        }

        private mutating func addData(_ data: [UInt8]) -> UInt64 {
            pad(to: clusterSize)
            let offset = UInt64(bytes.count)
            bytes += data
            return offset | 1 << 63
        }

        /// At an odd byte and followed by bytes that aren't part of it, as in a real image.
        mutating func addCompressed(_ stream: [UInt8]) -> UInt64 {
            bytes += [0xA5, 0xA5, 0xA5]
            if bytes.count % 2 == 0 { bytes.append(0xA5) }
            let offset = bytes.count
            bytes += stream
            let sectors = (bytes.count - 1) / 512 - offset / 512
            bytes += [UInt8](repeating: 0x5A, count: 700)
            pad(to: 512)
            let shift = UInt64(62 - (clusterBits - 8))
            let length = UInt64(sectors) << shift
            return 0x4000_0000_0000_0000 | length | UInt64(offset)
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

    /// Text-like bytes that deflate makes smaller.
    private static func pattern(_ seed: Int, count: Int = 65536) -> [UInt8] {
        (0..<count).map { (i: Int) -> UInt8 in
            let value = (i / 7) * (seed + 3) + i % 5
            return UInt8(truncatingIfNeeded: value) | 1
        }
    }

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
        expected += Self.zeros(2 * 65536)
        expected += c
        expected += b
        XCTAssertTrue(try convert(image) == expected)
    }

    func testConvertsVersion2() throws {
        let a = Self.pattern(1), b = Self.pattern(2)
        var image = Image([.unallocated, .data(a), .compressed(b)], version: 2)
        // Version 2 ends at byte 72: what follows isn't a feature list.
        image.put64(.max, at: 72)
        XCTAssertTrue(try convert(image) == Self.zeros() + a + b)
    }

    func testSizeThatIsNoMultipleOfTheClusterSize() throws {
        let a = Self.pattern(1), b = Self.pattern(2)
        let size = 65536 + 1536
        for last in [Cluster.data(b), .compressed(b)] {
            try? FileManager.default.removeItem(at: raw)
            let out = try convert(Image([.data(a), last], size: UInt64(size)))
            XCTAssertEqual(out.count, size)
            XCTAssertTrue(out == a + b[..<1536])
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
        let a = Self.pattern(1, count: 2 << 20), b = Self.pattern(2, count: 2 << 20)
        XCTAssertTrue(try convert(Image([.compressed(a), .data(b)], clusterBits: 21)) == a + b)
    }

    func testMissingTableReadsAsZeros() throws {
        var image = Image([.data(Self.pattern(1))])
        image.put64(0, at: image.l1Offset)
        XCTAssertTrue(try convert(image) == Self.zeros())
    }

    func testDiskIsSparse() throws {
        // 512 MiB with one cluster in use, and one that is stored but holds only zeros.
        let image = Image([.data(Self.pattern(1)), .data(Self.zeros())], size: 512 << 20)
        try Data(image.bytes).write(to: source)
        try Qcow2Image.convert(source, toRaw: raw)
        XCTAssertEqual(DiskImage.virtualSize(of: raw), 512 << 20)
        XCTAssertLessThanOrEqual(DiskImage.allocatedSize(of: raw), 65536)
    }

    func testReportsProgress() throws {
        var seen: [Double] = []
        _ = try convert(Image([.data(Self.pattern(1)), .zero, .data(Self.pattern(2))])) { seen.append($0) }
        XCTAssertEqual(seen, seen.sorted())
        XCTAssertEqual(seen.last, 1)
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
        let features: [(Int, String)] = [(1, "marked as damaged"), (2, "external data file"), (4, "subclusters"),
                                         (5, "newer"), (63, "newer")]
        for (bit, reason) in features {
            var image = Image([.zero])
            image.put64(1 << UInt64(bit), at: 72)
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
        let largest: UInt64 = 64 << 40
        for size: UInt64 in [0, largest + 1, 0x8000_0000_0000_0000, .max] {
            var image = Image([.zero])
            image.put64(size, at: 24)
            try assertRefused(image, "size")
        }
    }

    func testRefusesAFirstLevelTableThatDoesNotFit() throws {
        // Shorter than the disk needs.
        var image = Image([.zero])
        image.put64(64 << 40, at: 24)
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
        small.put64(64 << 40, at: 24)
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
        image.put64(1 << 62 | UInt64(offset), at: image.l2Offset)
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
        let ends: [(String, [Int])] = [("qcow2", [0, 3]), ("header", [4, 71, 103, 111]),
                                       ("table", [65535, 65536, 65543, 131071, 131072, 196607]),
                                       ("cluster", [196608, 262143, 262144, 262244, image.bytes.count - 1])]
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
