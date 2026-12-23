import Compression
import Foundation

/// Reads the qcow2 images Linux distributions publish, so installing one doesn't need QEMU.
/// Takes only what it knows (versions 2 and 3, deflate, nothing outside the file) and checks every
/// offset and length against the file before using it: a truncated or crafted image is an error.
public enum Qcow2Image {
    private static let magic: UInt32 = 0x5146_49FB // "QFI\xfb"

    public static func isQcow2(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        guard let start = try? h.read(upToCount: 4) else { return false }
        let magic: [UInt8] = [0x51, 0x46, 0x49, 0xFB]
        return Array(start) == magic
    }

    /// The size of the disk in the image, and so the most `convert` can write.
    public static func virtualSize(of url: URL) throws -> UInt64 {
        try Header(Input(url)).size
    }

    /// Writes the disk in `source` to a new sparse raw file of exactly the disk's size.
    /// `destination` must not exist; it is removed again on failure or when the task is cancelled.
    public static func convert(_ source: URL, toRaw destination: URL, progress: ((Double) -> Void)? = nil) throws {
        let input = try Input(source)
        let header = try Header(input)
        let used = try UsedClusters(input, clusterSize: header.clusterSize)
        let l1 = try header.firstLevelTable(input, used)

        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            if errno == EEXIST { throw VitrineError.io("disk image \(destination.path) already exists") }
            throw VitrineError.io("cannot create \(destination.path): \(String(cString: strerror(errno)))")
        }
        do {
            guard ftruncate(fd, off_t(header.size)) == 0 else { throw writeError(destination, errno) }
            try copy(input, header, l1, used, to: fd, destination, progress: progress)
            // The Mac may report a full or failing disk only now.
            guard fsync(fd) == 0 else { throw writeError(destination, errno) }
        } catch {
            let problem = remove(destination, fd)
            close(fd)
            throw problem.map { leftBehind(destination, $0, after: error) } ?? error
        }
        guard close(fd) == 0 else {
            let error = writeError(destination, errno)
            throw remove(destination, nil).map { leftBehind(destination, $0, after: error) } ?? error
        }
        progress?(1)
    }

    /// Removes an incomplete disk; nil when it is gone, else the reason it isn't.
    private static func remove(_ disk: URL, _ fd: Int32?) -> Int32? {
        if unlink(disk.path) == 0 || errno == ENOENT { return nil }
        // A full APFS volume can refuse to remove a file. Emptying it may work, and make room.
        if let fd { ftruncate(fd, 0) }
        if unlink(disk.path) == 0 { return nil }
        let code = errno
        return code == ENOENT ? nil : code
    }

    private static func leftBehind(_ disk: URL, _ code: Int32, after error: Error) -> VitrineError {
        let reason = String(cString: strerror(code))
        return .io("the incomplete disk \(disk.path) could not be removed (\(reason)); delete it yourself. It was given up because: \(error.localizedDescription)")
    }

    private static func copy(_ input: Input, _ header: Header, _ l1: [UInt64], _ used: UsedClusters,
                             to fd: Int32, _ destination: URL, progress: ((Double) -> Void)?) throws {
        let clusterSize = header.clusterSize
        var table = [UInt8](repeating: 0, count: clusterSize)
        var cluster = [UInt8](repeating: 0, count: clusterSize)
        let decoder = Decoder(header: header)
        // How much of the disk one second-level table describes.
        let span = UInt64(clusterSize / 8) * UInt64(clusterSize)
        var reported = 0.0
        // In steps of a percent: an image has tens of thousands of clusters. The end is for the caller.
        func report(_ position: UInt64) {
            let done = Double(position) / Double(header.size)
            guard done >= reported + 0.01, position < header.size else { return }
            reported = done
            progress?(done)
        }

        for (index, l1Entry) in l1.enumerated() {
            try Task.checkCancellation()
            let tableStart = UInt64(index) * span
            guard let tableOffset = try header.tableOffset(l1Entry, input) else {
                report(tableStart + span)
                continue // nothing stored here
            }
            try used.claim(tableOffset, "a cluster table")
            try input.read(&table, count: clusterSize, at: tableOffset, "a cluster table")
            for slot in 0..<clusterSize / 8 {
                let position = tableStart + UInt64(slot) * UInt64(clusterSize)
                guard position < header.size else { break }
                // The last cluster may reach past the end of the disk.
                let count = Int(min(UInt64(clusterSize), header.size - position))
                switch try header.cluster(bigEndian64(table, slot * 8), input) {
                case .zeros:
                    continue
                case .stored(let offset):
                    try used.claim(offset, "a data cluster")
                    try input.read(&cluster, count: count, at: offset, "a data cluster")
                case .compressed(let offset, let length):
                    try used.countCompressed()
                    try decoder.decode(input, at: offset, length: length, into: &cluster)
                }
                try Task.checkCancellation()
                // Stored zeros needn't take up space on the Mac either.
                if !isZero(cluster, count: count) {
                    try write(cluster, count: count, at: position, to: fd, destination)
                }
                report(position + UInt64(count))
            }
        }
        try Task.checkCancellation()
    }

    /// What of the file has been used. Every table and stored cluster has its own place; were one
    /// allowed twice, an image of a few kilobytes could fill any disk or be read for hours.
    private final class UsedClusters {
        /// 64 TB in clusters of 64 KB, or 512 GB in the smallest: a bitmap of 128 MB, of which only
        /// the parts that get used take up memory.
        private static let maximum: UInt64 = 1 << 30
        /// Deflate can't do better.
        private static let maximumRatio: UInt64 = 1032

        private let input: Input
        private let clusterSize: UInt64
        private let bits: UnsafeMutablePointer<UInt8>
        private var unpacked: UInt64 = 0

        init(_ input: Input, clusterSize: Int) throws {
            self.input = input
            self.clusterSize = UInt64(clusterSize)
            let clusters = input.size / self.clusterSize + 1
            guard clusters <= Self.maximum else { throw VitrineError.unsupported("\(input.name) is too large to be checked") }
            guard let bits = calloc(Int(clusters / 8) + 1, 1) else { throw VitrineError.io("not enough memory to read \(input.name)") }
            self.bits = bits.assumingMemoryBound(to: UInt8.self)
        }

        deinit { free(bits) }

        /// `offset` is the start of a cluster.
        func claim(_ offset: UInt64, _ what: String) throws {
            try input.check(offset, 1, what)
            let index = Int(offset / clusterSize)
            let bit: UInt8 = 1 << UInt8(index % 8)
            guard bits[index / 8] & bit == 0 else { throw input.damaged("a part of it is used twice") }
            bits[index / 8] |= bit
        }

        /// Compressed clusters do share a cluster of the file, so for them the total has a limit.
        func countCompressed() throws {
            unpacked += clusterSize
            guard unpacked / Self.maximumRatio <= input.size else {
                throw input.damaged("it lists more compressed data than it can hold")
            }
        }
    }

    // MARK: Header and tables

    private enum Cluster {
        case zeros
        case stored(UInt64)
        case compressed(offset: UInt64, length: Int)
    }

    private struct Header {
        let version: UInt32
        let clusterBits: UInt32
        let size: UInt64
        let l1Offset: UInt64
        let l1Entries: UInt32
        var clusterSize: Int { 1 << Int(clusterBits) }

        /// Table entries keep a cluster's place in the file in bits 9–55.
        private static let offsetMask: UInt64 = 0x00FF_FFFF_FFFF_FE00
        /// Bit 63 says the reference count is one, which doesn't matter for reading.
        private static let knownBits: UInt64 = 0x80FF_FFFF_FFFF_FE00
        private static let compressedBit: UInt64 = 1 << 62
        /// 64 TB.
        private static let maximumSize: UInt64 = 1 << 46
        /// QEMU's limit too; 64 TB in clusters of 64 KB need 1 MB.
        private static let maximumL1Bytes: UInt64 = 32 << 20

        init(_ input: Input) throws {
            let name = input.name
            var bytes = [UInt8](repeating: 0, count: 112)
            guard input.size >= 4 else { throw VitrineError.unsupported("\(name) isn't a qcow2 image") }
            try input.read(&bytes, count: 4, at: 0, "the header")
            guard bigEndian32(bytes, 0) == magic else { throw VitrineError.unsupported("\(name) isn't a qcow2 image") }
            try input.read(&bytes, count: 72, at: 0, "the header")
            version = bigEndian32(bytes, 4)
            guard version == 2 || version == 3 else {
                throw VitrineError.unsupported("\(name) is a qcow2 image of version \(version); only 2 and 3 can be read")
            }
            clusterBits = bigEndian32(bytes, 20)
            guard (9...21).contains(clusterBits) else { throw input.damaged("its cluster size is not possible") }
            let clusterSize: UInt64 = 1 << UInt64(clusterBits)
            if version == 3 { try Self.checkFeatures(input, &bytes, clusterSize: clusterSize) }

            guard bigEndian64(bytes, 8) == 0 else {
                throw VitrineError.unsupported("\(name) holds only the changes to another image")
            }
            guard bigEndian32(bytes, 32) == 0 else { throw VitrineError.unsupported("\(name) is encrypted") }
            size = bigEndian64(bytes, 24)
            guard size > 0, size <= Self.maximumSize else {
                throw VitrineError.unsupported("\(name) has a disk size of \(size) bytes; up to 64 TB can be read")
            }
            l1Entries = bigEndian32(bytes, 36)
            l1Offset = bigEndian64(bytes, 40)
        }

        /// What version 3 added: features a reader must know, or it would misread the disk.
        private static func checkFeatures(_ input: Input, _ bytes: inout [UInt8], clusterSize: UInt64) throws {
            let name = input.name
            try input.read(&bytes, count: 104, at: 0, "the header")
            let length = UInt64(bigEndian32(bytes, 100))
            guard length >= 104, length % 8 == 0, length <= clusterSize else {
                throw input.damaged("its header has an impossible length")
            }
            var compression: UInt8 = 0
            if length >= 112 {
                try input.read(&bytes, count: 112, at: 0, "the header")
                compression = bytes[104]
            }
            let features = bigEndian64(bytes, 72)
            func uses(_ bit: UInt64) -> Bool {
                let mask: UInt64 = 1 << bit
                return features & mask != 0
            }
            if uses(1) { throw input.damaged("it is marked as damaged") }
            if uses(2) { throw VitrineError.unsupported("\(name) keeps its data in an external data file") }
            if uses(4) { throw VitrineError.unsupported("\(name) uses subclusters") }
            // Bit 0 says the image wasn't closed: its reference counts may be wrong, the tables aren't.
            if features >> 5 != 0 { throw VitrineError.unsupported("\(name) uses features of a newer qcow2") }
            if compression == 1 { throw VitrineError.unsupported("\(name) is compressed with zstd") }
            guard compression == 0, !uses(3) else {
                throw VitrineError.unsupported("\(name) uses an unknown compression")
            }
        }

        /// The entries that cover the disk; the table may have more.
        func firstLevelTable(_ input: Input, _ used: UsedClusters) throws -> [UInt64] {
            let span = UInt64(clusterSize / 8) * UInt64(clusterSize)
            let needed = (size + span - 1) / span
            guard needed <= UInt64(l1Entries), needed * 8 <= Self.maximumL1Bytes else {
                throw input.damaged("its first table doesn't fit the disk's size")
            }
            guard l1Offset % UInt64(clusterSize) == 0 else { throw input.damaged("its first table is misplaced") }
            // Before the buffer is allocated: the size comes from the image.
            try input.check(l1Offset, needed * 8, "the first table")
            try used.claim(0, "the header")
            let l1End = l1Offset + needed * 8
            for offset in stride(from: l1Offset, to: l1End, by: clusterSize) { try used.claim(offset, "the first table") }
            var bytes = [UInt8](repeating: 0, count: Int(needed) * 8)
            try input.read(&bytes, count: bytes.count, at: l1Offset, "the first table")
            return (0..<Int(needed)).map { bigEndian64(bytes, $0 * 8) }
        }

        /// Where a second-level table is; nil when that part of the disk was never written.
        func tableOffset(_ entry: UInt64, _ input: Input) throws -> UInt64? {
            let offset = entry & Self.offsetMask
            guard entry & ~Self.knownBits == 0, offset % UInt64(clusterSize) == 0 else {
                throw input.damaged("a cluster table is misplaced")
            }
            return offset == 0 ? nil : offset
        }

        func cluster(_ entry: UInt64, _ input: Input) throws -> Cluster {
            if entry & Self.compressedBit != 0 { return try compressedCluster(entry, input) }
            let offset = entry & Self.offsetMask
            // Bit 0: reads as zeros, whatever is stored. New in version 3.
            let zero = entry & 1 != 0
            let otherBits = entry & ~Self.knownBits
            let aligned = offset % UInt64(clusterSize) == 0
            guard otherBits <= 1, aligned, version == 3 || !zero else {
                throw input.damaged("a data cluster has an entry that is not possible")
            }
            // Without a backing file, what was never written is zeros too.
            return zero || offset == 0 ? .zeros : .stored(offset)
        }

        /// The start is a byte, the length a number of further 512-byte sectors, so the range may take
        /// in bytes of the next cluster, or end in the file's last sector but past its last byte.
        private func compressedCluster(_ entry: UInt64, _ input: Input) throws -> Cluster {
            let shift = UInt64(70 - clusterBits) // bit 62 − (cluster bits − 8)
            let offsetBits: UInt64 = (1 << shift) - 1
            let offset = entry & offsetBits
            let furtherSectors = (entry & (Self.compressedBit - 1)) >> shift
            let firstSector = offset / 512
            let endSector = firstSector + furtherSectors + 1
            let end = endSector * 512
            let sectorsInFile = (input.size + 511) / 512
            let lastSectorEnd = sectorsInFile * 512
            guard offset < input.size, end <= lastSectorEnd else {
                throw input.damaged("a compressed cluster is outside the file")
            }
            return .compressed(offset: offset, length: Int(min(end, input.size) - offset))
        }
    }

    // MARK: Compressed clusters

    /// Raw deflate, one stream a cluster.
    private final class Decoder {
        /// The most a table entry can describe.
        private var packed: [UInt8]
        /// One byte more than a cluster, to notice a stream that yields too much.
        private var unpacked: [UInt8]
        private let clusterSize: Int

        init(header: Header) {
            clusterSize = header.clusterSize
            packed = [UInt8](repeating: 0, count: 2 * clusterSize)
            unpacked = [UInt8](repeating: 0, count: clusterSize + 1)
        }

        func decode(_ input: Input, at offset: UInt64, length: Int, into cluster: inout [UInt8]) throws {
            try input.read(&packed, count: length, at: offset, "a compressed cluster")
            // A stream rather than compression_decode_buffer, which can't tell a finished stream
            // from one that was cut off.
            let finished = packed.withUnsafeBufferPointer { source in
                unpacked.withUnsafeMutableBufferPointer { target -> Bool in
                    var stream = compression_stream(dst_ptr: target.baseAddress!, dst_size: 0,
                                                    src_ptr: source.baseAddress!, src_size: 0, state: nil)
                    guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return false }
                    defer { compression_stream_destroy(&stream) }
                    stream.dst_ptr = target.baseAddress!
                    stream.dst_size = target.count
                    stream.src_ptr = source.baseAddress!
                    stream.src_size = length
                    var status = COMPRESSION_STATUS_OK
                    var left = Int.max
                    // One call needn't do it all; when nothing changes any more, the stream was cut off.
                    while status == COMPRESSION_STATUS_OK, stream.src_size + stream.dst_size < left {
                        left = stream.src_size + stream.dst_size
                        status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    }
                    return status == COMPRESSION_STATUS_END && stream.dst_size == 1
                }
            }
            guard finished else { throw input.damaged("a compressed cluster doesn't hold what it should") }
            cluster.withUnsafeMutableBytes { target in
                unpacked.withUnsafeBytes { target.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[..<clusterSize])) }
            }
        }
    }

    // MARK: Files

    private final class Input {
        let name: String
        let size: UInt64
        private let fd: Int32

        init(_ url: URL) throws {
            name = url.lastPathComponent
            fd = open(url.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw VitrineError.io("cannot open \(url.path): \(String(cString: strerror(errno)))") }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                close(fd)
                throw VitrineError.io("\(url.path) isn't a file")
            }
            size = UInt64(info.st_size)
        }

        deinit { close(fd) }

        func damaged(_ reason: String) -> VitrineError { .io("\(name) can't be used: \(reason)") }

        func check(_ offset: UInt64, _ count: UInt64, _ what: String) throws {
            guard count <= size, offset <= size - count else {
                throw damaged("\(what) is outside the file, which may be incomplete")
            }
        }

        func read(_ buffer: inout [UInt8], count: Int, at offset: UInt64, _ what: String) throws {
            precondition(count <= buffer.count)
            try check(offset, UInt64(count), what)
            var done = 0
            while done < count {
                let position = off_t(offset) + off_t(done)
                let n = buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Int in
                    pread(fd, bytes.baseAddress! + done, count - done, position)
                }
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw VitrineError.io("cannot read \(name): \(String(cString: strerror(errno)))") }
                guard n > 0 else { throw damaged("\(what) is outside the file, which became shorter") }
                done += n
            }
        }
    }

    private static func write(_ buffer: [UInt8], count: Int, at offset: UInt64, to fd: Int32, _ destination: URL) throws {
        var done = 0
        while done < count {
            let position = off_t(offset) + off_t(done)
            let n = buffer.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
                pwrite(fd, bytes.baseAddress! + done, count - done, position)
            }
            if n < 0, errno == EINTR { continue }
            guard n >= 0 else { throw writeError(destination, errno) }
            guard n > 0 else { throw VitrineError.io("cannot write \(destination.path): the Mac took no more data") }
            done += n
        }
    }

    private static func writeError(_ destination: URL, _ code: Int32) -> VitrineError {
        .io("cannot write \(destination.path): \(String(cString: strerror(code)))")
    }

    private static func isZero(_ buffer: [UInt8], count: Int) -> Bool {
        // Comparing the bytes with themselves, one further on: all are equal to the first.
        guard count > 0, buffer[0] == 0 else { return false }
        return buffer.withUnsafeBytes { bytes -> Bool in
            let start = bytes.baseAddress!
            return memcmp(start, start + 1, count - 1) == 0
        }
    }

    private static func bigEndian32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func bigEndian64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
        bytes.withUnsafeBytes { UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
}
