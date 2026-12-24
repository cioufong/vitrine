import Foundation

public extension DiskImage {
    /// What the names of `copyASIFToRaw`'s files in a VM end with, until it is done with them.
    static let unfinishedCopySuffix = "qemu-new", attachedCloneSuffix = "qemu-source"

    /// Copies an ASIF image into a new raw one that takes no space for zeros. Blocks; may take minutes.
    /// What `progress` throws ends it.
    static func copyASIFToRaw(_ source: URL, to destination: URL, progress: (Double) throws -> Void = { _ in }) throws {
        guard let size = virtualSize(of: source), size > 0 else {
            throw VitrineError.unsupported("macOS can't read the disk image \(source.lastPathComponent) (Apple's sparse image format needs macOS 26 or later)")
        }
        // A clone is attached: macOS keeps an image attached if this is killed, and Virtualization.framework
        // can't start a VM from one that is.
        let clone = source.appendingPathExtension(attachedCloneSuffix)
        unlink(clone.path)
        let cloned = clonefile(source.path, clone.path, 0) == 0
        guard cloned || errno == ENOTSUP else { // only APFS can
            throw VitrineError.io("can't clone \(source.lastPathComponent): \(String(cString: strerror(errno)))")
        }
        defer { unlink(clone.path) }
        try progress(0)
        let device = try attachUnmounted(cloned ? clone : source)
        defer {
            // Ctrl-C reaches diskutil too.
            for _ in 0..<3 where (try? runTool("/usr/sbin/diskutil", ["eject", device])) != 0 {}
        }
        // The raw device: the other one goes through the buffer cache.
        try copySparse(from: device.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk"), size: size, to: destination, progress: progress)
    }

    /// Attaches an image read-only, with none of its file systems mounted, and returns its device.
    private static func attachUnmounted(_ image: URL) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        p.arguments = ["image", "attach", "--readOnly", "--noMount", image.path]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0, let device = wholeDisk(in: text) else {
            throw VitrineError.io("macOS couldn't open the disk image \(image.lastPathComponent)")
        }
        return device
    }

    /// The whole disk in the output of `diskutil image attach`, which also lists its partitions.
    internal static func wholeDisk(in output: String) -> String? {
        output.split(whereSeparator: \.isWhitespace).map(String.init).first {
            $0.hasPrefix("/dev/disk") && $0.count > 9 && $0.dropFirst(9).allSatisfy(\.isNumber)
        }
    }

    /// Copies `size` bytes and leaves holes for blocks of zeros.
    internal static func copySparse(from source: String, size: UInt64, to destination: URL, progress: (Double) throws -> Void = { _ in }) throws {
        func fail(_ what: String) -> VitrineError { .io("\(what): \(String(cString: strerror(errno)))") }
        let input = open(source, O_RDONLY | O_CLOEXEC)
        guard input >= 0 else { throw fail("can't read \(source)") }
        defer { close(input) }
        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard output >= 0 else { throw fail("can't create \(destination.lastPathComponent)") }
        defer { close(output) }
        guard ftruncate(output, off_t(size)) == 0 else { throw fail("can't size \(destination.lastPathComponent)") }

        let chunk = 4 << 20, block = 64 << 10
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16384)
        defer { buffer.deallocate() }
        // APFS fills the short gaps between writes, so they are given back once what follows is written.
        var zeros: UInt64?
        func punchZeros(upTo end: UInt64) {
            guard let from = zeros else { return }
            zeros = nil
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(from), fp_length: off_t((end - from) & ~4095))
            if hole.fp_length > 0 { _ = fcntl(output, F_PUNCHHOLE, &hole) } // other file systems can't
        }
        var offset: UInt64 = 0
        while offset < size {
            let want = Int(min(UInt64(chunk), size - offset))
            var got = 0
            while got < want {
                let n = pread(input, buffer + got, want - got, off_t(offset) + off_t(got))
                if n < 0, errno == EINTR { continue }
                guard n >= 0 else { throw fail("can't read the disk") }
                guard n > 0 else { throw VitrineError.io("the disk ended early, at \(offset + UInt64(got)) of \(size) bytes") }
                got += n
            }
            var start = 0
            while start < want {
                let length = min(block, want - start), bytes = buffer + start
                let isZero = bytes.load(as: UInt8.self) == 0 && memcmp(bytes, bytes + 1, length - 1) == 0
                var written = isZero ? length : 0
                while written < length {
                    let n = pwrite(output, bytes + written, length - written, off_t(offset) + off_t(start + written))
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw fail("can't write \(destination.lastPathComponent)") }
                    written += n
                }
                if !isZero { punchZeros(upTo: offset + UInt64(start)) } else if zeros == nil { zeros = offset + UInt64(start) }
                start += length
            }
            offset += UInt64(want)
            try progress(Double(offset) / Double(size))
        }
        punchZeros(upTo: size)
        guard fcntl(output, F_FULLFSYNC) == 0 || fsync(output) == 0 else { throw fail("can't write \(destination.lastPathComponent)") }
    }
}
