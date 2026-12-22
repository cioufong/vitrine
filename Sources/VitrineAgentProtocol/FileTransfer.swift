import Foundation

/// File copy over the agent protocol, shared by the host and the macOS agent: a `FileSender`
/// turns a file (as-is) or folder (tar stream) into `FileChunk`s, a `FileReceiver` writes them to
/// a hidden partial item and moves it into place after the last chunk.
public enum FileTransferError: Error, LocalizedError, Equatable {
    case badName(String)
    case noFolder(String)
    case exists(String)
    case outOfOrder(expected: UInt32, got: UInt32)
    case sizeMismatch(expected: Int64, got: Int64)
    case unsafeArchive(String)
    case notFileOrFolder(String)
    case tarFailed(String)
    case finished

    public var errorDescription: String? {
        switch self {
        case .badName(let n): return "bad file name \"\(n)\""
        case .noFolder(let p): return "\(p): no such folder"
        case .exists(let p): return "\(p) already exists"
        case .outOfOrder(let e, let g): return "chunk \(g) arrived, expected \(e)"
        case .sizeMismatch(let e, let g): return "received \(g) bytes of \(e)"
        case .unsafeArchive(let m): return m
        case .notFileOrFolder(let p): return "\(p) is not a file or folder"
        case .tarFailed(let m): return "tar failed: \(m)"
        case .finished: return "transfer already finished"
        }
    }
}

public enum FileDestination {
    /// Where an item called `name` lands when sent to `path`: inside it when it is an existing
    /// folder, else `path` itself (whose parent must exist).
    public static func resolve(_ path: URL, name: String) throws -> URL {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw FileTransferError.badName(name) }
        var isDir: ObjCBool = false
        let fm = FileManager.default
        if fm.fileExists(atPath: path.path, isDirectory: &isDir), isDir.boolValue {
            return path.appendingPathComponent(name)
        }
        let parent = path.deletingLastPathComponent()
        guard fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
            throw FileTransferError.noFolder(parent.path)
        }
        return path
    }
}

// MARK: - Sending

public final class FileSender: @unchecked Sendable {
    public struct Header: Equatable, Sendable {
        public var name: String
        public var kind: FileKind
        public var size: Int64
        public var mode: UInt32?
    }
    public let header: Header
    private let id: UInt32
    private let source: FileHandle
    private let tar: Process?
    private var seq: UInt32 = 0
    private var finished = false

    /// Opens `item`: a file is sent as-is; a folder as a tar stream from /usr/bin/tar (symlinks
    /// kept as links, no AppleDouble files).
    public init(item: URL, id: UInt32) throws {
        self.id = id
        let path = item.standardizedFileURL.path
        let attrs = try FileManager.default.attributesOfItem(atPath: (path as NSString).resolvingSymlinksInPath)
        let name = item.standardizedFileURL.lastPathComponent
        switch attrs[.type] as? FileAttributeType {
        case .typeRegular:
            source = try FileHandle(forReadingFrom: item)
            tar = nil
            let mode = (attrs[.posixPermissions] as? NSNumber).map { $0.uint32Value & 0o777 }
            header = Header(name: name, kind: .file, size: (attrs[.size] as? NSNumber)?.int64Value ?? -1, mode: mode)
        case .typeDirectory:
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            p.arguments = ["-c", "-f", "-", "--no-mac-metadata", "--no-xattrs", "--no-acls", "-C",
                           item.standardizedFileURL.deletingLastPathComponent().path, "--", name]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            try p.run()
            source = pipe.fileHandleForReading
            tar = p
            header = Header(name: name, kind: .tar, size: -1, mode: nil)
        default:
            throw FileTransferError.notFileOrFolder(path)
        }
    }

    /// The next chunk (the last one has `last` set), nil once the last was returned.
    public func nextChunk() throws -> FileChunk? {
        guard !finished else { return nil }
        var data = Data()
        while data.count < FileChunk.maxData {
            guard let more = try source.read(upToCount: FileChunk.maxData - data.count), !more.isEmpty else { break }
            data.append(more)
        }
        let last = data.count < FileChunk.maxData
        if last, let tar {
            tar.waitUntilExit()
            guard tar.terminationStatus == 0 else { throw FileTransferError.tarFailed("exit status \(tar.terminationStatus)") }
        }
        defer { seq += 1 }
        finished = last
        return FileChunk(id: id, seq: seq, last: last, data: data)
    }

    public func close() {
        try? source.close()
        if let tar, tar.isRunning { tar.terminate() }
    }
}

// MARK: - Receiving

public final class FileReceiver: @unchecked Sendable {
    private let kind: FileKind
    private let size: Int64
    private let mode: UInt32?
    private let final: URL
    private var partial: URL?   // the partial file, or the tar spooled before extraction
    private var handle: FileHandle?
    private var next: UInt32 = 0
    private var written: Int64 = 0
    private var done = false
    /// Links in a received folder that pointed outside it and were left out (paths in the archive).
    public private(set) var skipped: [String] = []

    /// Prepares to write an item of `kind` at `destination` (the final path, see
    /// `FileDestination`). An existing file there is replaced at the end; a folder received onto
    /// an existing folder merges into it (see `FileMerge`); a file never replaces a folder.
    public init(id: UInt32, kind: FileKind, size: Int64, mode: UInt32?, destination: URL) throws {
        self.kind = kind; self.size = size; self.mode = mode; final = destination
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: destination.path, isDirectory: &isDir)
            || (try? fm.destinationOfSymbolicLink(atPath: destination.path)) != nil
        if exists && (kind == .tar) != isDir.boolValue { throw FileTransferError.exists(destination.path) }
        let dir = destination.deletingLastPathComponent()
        let url = dir.appendingPathComponent(".vitrine-partial-\(id)-\(UUID().uuidString)\(kind == .tar ? ".tar" : "")")
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path]) }
        partial = url
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Writes the next chunk; true once the item is in place.
    public func write(_ chunk: FileChunk) throws -> Bool {
        guard !done, let handle else { throw FileTransferError.finished }
        guard chunk.seq == next else { throw FileTransferError.outOfOrder(expected: next, got: chunk.seq) }
        next += 1
        try handle.write(contentsOf: chunk.data)
        written += Int64(chunk.data.count)
        guard chunk.last else { return false }
        try handle.close()
        self.handle = nil
        try finish()
        done = true
        return true
    }

    private func finish() throws {
        guard let partial else { throw FileTransferError.finished }
        let fm = FileManager.default
        switch kind {
        case .file:
            if size >= 0, written != size { throw FileTransferError.sizeMismatch(expected: size, got: written) }
            try fm.setAttributes([.posixPermissions: Int(mode ?? 0o644) & 0o777], ofItemAtPath: partial.path)
            guard rename(partial.path, final.path) == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: final.path]) }
            self.partial = nil
        case .tar:
            let dir = final.deletingLastPathComponent().appendingPathComponent(".vitrine-partial-\(UUID().uuidString)")
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: dir) }
            skipped = try TarExtractor.extract(partial, into: dir)
            let items = try fm.contentsOfDirectory(atPath: dir.path)
            guard items.count == 1 else { throw FileTransferError.unsafeArchive("archive has \(items.count) top-level items, expected 1") }
            try FileMerge.merge(dir.appendingPathComponent(items[0]), into: final)
            try? fm.removeItem(at: partial)
            self.partial = nil
        }
    }

    /// Stops and deletes what was partly written.
    public func abort() {
        try? handle?.close()
        handle = nil
        if let partial { try? FileManager.default.removeItem(at: partial) }
        partial = nil
    }

    deinit { if !done { abort() } }
}

// MARK: - Merging

/// Moves an item into place; a folder onto an existing real folder merges into it.
public enum FileMerge {
    /// Same-named files are replaced (each with one rename); a folder never replaces a file or
    /// link, a file never replaces a folder, and nothing is written through a link at `dst`.
    public static func merge(_ src: URL, into dst: URL) throws {
        var s = stat(), d = stat()
        guard lstat(src.path, &s) == 0 else { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: src.path]) }
        let srcDir = s.st_mode & S_IFMT == S_IFDIR
        if lstat(dst.path, &d) != 0 {
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: dst.path]) }
            return try move(src, dst)
        }
        let dstDir = d.st_mode & S_IFMT == S_IFDIR
        switch (srcDir, dstDir) {
        case (true, true):
            for name in try FileManager.default.contentsOfDirectory(atPath: src.path) {
                try merge(src.appendingPathComponent(name), into: dst.appendingPathComponent(name))
            }
        case (false, false):
            try move(src, dst)
        default:
            throw FileTransferError.exists("\(dst.path) (a folder and a file or link have the same name)")
        }
    }

    private static func move(_ src: URL, _ dst: URL) throws {
        guard rename(src.path, dst.path) == 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: dst.path,
                                                           NSUnderlyingErrorKey: POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)])
        }
    }
}

// MARK: - Tar extraction

/// A minimal tar reader (ustar, pax `path`/`linkpath`/`size`, GNU long names) that unpacks only
/// regular files, folders and symlinks, and refuses anything that could land outside `dir`:
/// absolute paths, "..", writing through a link, duplicates. Links pointing outside `dir` are
/// left out and returned.
public enum TarExtractor {
    @discardableResult
    public static func extract(_ tarFile: URL, into dir: URL) throws -> [String] {
        var skipped: [String] = []
        let data = try Data(contentsOf: tarFile, options: .mappedIfSafe)
        var offset = 0
        var paxPath: String?, paxLink: String?, paxSize: Int?
        var longName: String?, longLink: String?
        func fail(_ m: String) -> FileTransferError { .unsafeArchive(m) }

        while offset + 512 <= data.count {
            let block = data.subdata(in: offset..<(offset + 512))
            if block.allSatisfy({ $0 == 0 }) { return skipped }
            offset += 512
            let type = block[156]
            var size = paxSize ?? number(block.subdata(in: 124..<136))
            guard size >= 0, size <= data.count - offset else { throw fail("truncated archive") }
            let body = data.subdata(in: offset..<(offset + size))
            offset += (size + 511) / 512 * 512
            switch type {
            case UInt8(ascii: "x"):
                let records = pax(body)
                paxPath = records["path"]; paxLink = records["linkpath"]; paxSize = records["size"].map { Int($0) ?? -1 }
                continue
            case UInt8(ascii: "g"): continue
            case UInt8(ascii: "L"): longName = cString(body); continue
            case UInt8(ascii: "K"): longLink = cString(body); continue
            default: break
            }
            var name = paxPath ?? longName ?? ustarName(block)
            let link = paxLink ?? longLink ?? cString(block.subdata(in: 157..<257))
            paxPath = nil; paxLink = nil; paxSize = nil; longName = nil; longLink = nil
            size = body.count

            if name.hasPrefix("./") { name.removeFirst(2) }
            guard !name.isEmpty, !name.hasPrefix("/"), !name.split(separator: "/").contains("..") else {
                throw fail("unsafe path \"\(name)\" in archive")
            }
            let rel = name.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
            guard !rel.isEmpty else { throw fail("unsafe path \"\(name)\" in archive") }
            try realParents(dir, rel)
            let target = dir.appendingPathComponent(rel)
            let perm = mode_t(number(block.subdata(in: 100..<108)) & 0o777)
            switch type {
            case UInt8(ascii: "5"):
                var st = stat()
                if lstat(target.path, &st) == 0 {
                    guard st.st_mode & S_IFMT == S_IFDIR else { throw fail("\(rel): already exists") }
                    continue
                }
                guard mkdir(target.path, 0o755) == 0 else { throw fail("\(rel): \(String(cString: strerror(errno)))") }
            case UInt8(ascii: "0"), 0:
                let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, perm | 0o600)
                guard fd >= 0 else { throw fail("\(rel): \(String(cString: strerror(errno)))") }
                let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try h.write(contentsOf: body)
                try h.close()
            case UInt8(ascii: "2"):
                guard !link.isEmpty else { throw fail("\(rel): empty link") }
                guard !link.hasPrefix("/"), staysInside(rel, link) else { skipped.append(rel); continue }
                guard symlink(link, target.path) == 0 else { throw fail("\(rel): \(String(cString: strerror(errno)))") }
            default:
                throw fail("\(rel): unsupported entry type in archive")
            }
        }
        throw fail("truncated archive")
    }

    /// Every folder between `dir` and `rel` must exist as a real folder (not a link).
    static func realParents(_ dir: URL, _ rel: String) throws {
        var cur = dir
        for part in rel.split(separator: "/").dropLast() {
            cur = cur.appendingPathComponent(String(part))
            var st = stat()
            guard lstat(cur.path, &st) == 0 else { throw FileTransferError.unsafeArchive("\(rel): parent folder missing from archive") }
            guard st.st_mode & S_IFMT == S_IFDIR else { throw FileTransferError.unsafeArchive("\(rel): goes through a link or file") }
        }
    }

    /// Whether `link`, read relative to the folder holding `rel`, resolves inside the archive root.
    static func staysInside(_ rel: String, _ link: String) -> Bool {
        var depth = rel.split(separator: "/").count - 1
        for part in link.split(separator: "/") {
            switch part {
            case ".": continue
            case "..": depth -= 1; if depth < 0 { return false }
            default: depth += 1
            }
        }
        return true
    }

    static func cString(_ d: Data) -> String {
        String(decoding: d.prefix { $0 != 0 }, as: UTF8.self)
    }

    static func ustarName(_ block: Data) -> String {
        let name = cString(block.subdata(in: 0..<100))
        let isUstar = block.subdata(in: 257..<262) == Data("ustar".utf8)
        let prefix = isUstar ? cString(block.subdata(in: 345..<500)) : ""
        return prefix.isEmpty ? name : prefix + "/" + name
    }

    /// Octal (space/NUL padded) or base-256 (high bit set) numeric field; -1 when invalid or too large.
    static func number(_ d: Data) -> Int {
        if let first = d.first, first & 0x80 != 0 {
            var n = Int(first & 0x7F)
            for byte in d.dropFirst() {
                guard n <= (Int.max >> 8) else { return -1 }
                n = n << 8 | Int(byte)
            }
            return n
        }
        let s = String(decoding: d.prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return Int(s, radix: 8) ?? -1
    }

    /// pax extended header records: "<len> <key>=<value>\n".
    static func pax(_ body: Data) -> [String: String] {
        var out: [String: String] = [:]
        var i = body.startIndex
        while i < body.endIndex {
            guard let space = body[i...].firstIndex(of: 0x20),
                  let len = Int(String(decoding: body[i..<space], as: UTF8.self)), len > 0,
                  len <= body.endIndex - i, space + 1 < i + len else { break } // the guest wrote these lengths
            let record = body[(space + 1)..<(i + len - 1)]
            if let eq = record.firstIndex(of: UInt8(ascii: "=")) {
                out[String(decoding: record[record.startIndex..<eq], as: UTF8.self)] =
                    String(decoding: record[(eq + 1)...], as: UTF8.self)
            }
            i += len
        }
        return out
    }
}
