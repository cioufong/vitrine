import AppleArchive
import CryptoKit
import Foundation
import System
import os

/// What a backup contains. The first entry of the file; its strings may come from someone else.
public struct BackupManifest: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public struct File: Codable, Equatable, Sendable {
        /// Relative to the VM's package.
        public var path: String
        public var size: UInt64
        /// At most this much is stored for the file and written when it is restored.
        public var dataBytes: UInt64
        /// For a disk image of a format with a header: the size of the disk in it.
        public var virtualSize: UInt64?

        public init(path: String, size: UInt64, dataBytes: UInt64, virtualSize: UInt64? = nil) {
            self.path = path
            self.size = size
            self.dataBytes = dataBytes
            self.virtualSize = virtualSize
        }
    }

    public var version = Self.currentVersion
    /// Whole seconds, as stored.
    public let created: Date
    public var vitrineVersion: String
    public var vmID: UUID
    public var name: String
    public var guestOS: String
    public var architecture: String
    public var backend: String
    public var installedOS: String?
    /// For a VM on a named network: whether that one leads to the internet. Nil when it isn't known.
    public var networkGivesInternet: Bool?
    public var files: [File]

    public init(created: Date, vitrineVersion: String, vmID: UUID, name: String, guestOS: String,
                architecture: String, backend: String, installedOS: String?, networkGivesInternet: Bool? = nil, files: [File]) {
        self.created = Date(timeIntervalSince1970: created.timeIntervalSince1970.rounded(.down))
        self.vitrineVersion = vitrineVersion
        self.vmID = vmID
        self.name = name
        self.guestOS = guestOS
        self.architecture = architecture
        self.backend = backend
        self.installedOS = installedOS
        self.networkGivesInternet = networkGivesInternet
        self.files = files
    }
}

public enum BackupError: Error, LocalizedError, Equatable {
    case notABackup
    case needsPassword
    case wrongPasswordOrDamaged
    case damaged(String)
    case newerVersion(Int)
    case passwordTooShort
    case noSpace(needed: UInt64)
    case exists(String)
    /// The VM runs, or something else works on it. With the reason in words.
    case inUse(String)
    /// The VM's name.
    case suspended(String)
    /// The folder's disk has a format that can't hold files over 4 GB.
    case tooBigForDisk(String)
    /// The user may not save files in the folder.
    case noPermission(String)
    /// The folder is on a disk that can only be read.
    case readOnlyDisk(String)
    /// A file of the VM, or the disk in it, is larger than any that a backup may have.
    case diskTooLarge(String, size: UInt64)
    /// macOS can't read the size of the VM's disk in this image, which a backup has to name.
    case diskSizeUnknown(String)

    public var errorDescription: String? {
        switch self {
        case .notABackup: return "This file is not a Vitrine backup."
        case .needsPassword: return "This backup is protected with a password."
        case .wrongPasswordOrDamaged: return "The password is wrong, or the backup is damaged."
        case .damaged(let reason): return "The backup is damaged: \(reason)"
        case .newerVersion(let version): return "This backup was made by a newer version of Vitrine (format \(version)). Update Vitrine to restore it."
        case .passwordTooShort: return "The password must have at least \(BackupArchive.minimumPasswordLength) characters."
        case .noSpace(let needed): return "Not enough free disk space: \(formatBytes(needed)) needed."
        case .exists(let path): return "\(path) already exists."
        case .inUse(let reason): return reason
        case .suspended(let name): return "\(name) is suspended; shut it down (or discard its suspended state) before exporting it"
        case .tooBigForDisk(let folder): return "The format of the disk with \(folder) can't hold files over 4 GB; choose a disk formatted as APFS or ExFAT."
        case .noPermission(let folder): return "You have no permission to save files in \(folder)."
        case .readOnlyDisk(let folder): return "\(folder) is on a disk that can only be read."
        case .diskTooLarge(let name, let size): return "\(name) has a size of \(formatBytes(min(size, UInt64(Int64.max)))), but files and disks in a backup can have \(formatBytes(BackupArchive.maximumFileSize)) at most."
        case .diskSizeUnknown(let name): return "macOS can't read the size of the disk image \(name), so the VM can't be exported. Try again. If that doesn't help, start the VM to see whether its disk still works, and install the updates for macOS."
        }
    }
}

/// Stops an export or a restore from another thread.
public final class BackupCancellation: Sendable {
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    public init() {}
    public func cancel() { cancelled.withLock { $0 = true } }
    public var isCancelled: Bool { cancelled.withLock { $0 } }
    public func check() throws { if isCancelled { throw VitrineError.cancelled } }
}

/// The file format, version 1: an Apple Archive (LZFSE, or encrypted) with a manifest, the files' data in
/// pieces, and a checksum over all of it. See docs/superpowers/specs/2026-12-23-vm-backup-export-design.md.
///
/// A file may come from a stranger. Nothing in it is used before it was checked, and what is restored
/// must not be used before `read` has returned: the checksum comes last.
///
/// Failing system calls throw `POSIXError`, so that a full disk (`ENOSPC`) or a file that is too big for
/// the disk's format (`EFBIG`) can be told apart.
public enum BackupArchive {
    public static let minimumPasswordLength = 8
    /// 64 TB, the most that a Hyper-V disk (VHDX) can have. Vitrine itself has no limit for a disk, and QEMU's for
    /// raw ones is far beyond any Mac.
    public static let maximumFileSize: UInt64 = 64 << 40

    static let maximumPiece = 4 << 20
    /// Blocks of this size that hold only zeros are left out.
    static let zeroBlock = 64 << 10
    static let compressionBlock = 1 << 20
    static let maximumManifest = 1 << 20
    static let maximumPath = 1024

    static let manifestName = "manifest.json"
    static let endName = "end"
    static let filesPrefix = "files/"

    /// The manifest entry for a file of the package `root`.
    public static func file(_ path: String, in root: URL) throws -> BackupManifest.File {
        let (fd, size) = try openSource(path, in: root)
        defer { close(fd) }
        var dataBytes: UInt64 = 0
        try forEachDataRange(fd, size: size, path: path) { dataBytes += UInt64($0.count) }
        return .init(path: path, size: UInt64(size), dataBytes: dataBytes)
    }

    public static func checkPassword(_ password: String?) throws {
        if let password, normalized(password).count < minimumPasswordLength { throw BackupError.passwordTooShort }
    }

    /// Writes the files that `manifest` lists, from the package `root`, to an empty file. They must not
    /// change meanwhile. `beforePiece` runs before each piece of at most 4 MiB, and for every 4 MiB that
    /// hold only zeros and are left out. `progress` gets the bytes of data done so far, zeros included; at
    /// the end that is the sum of the manifest's `dataBytes`.
    /// After an error the file is incomplete and `read` refuses it.
    public static func write(manifest: BackupManifest, root: URL, to fd: Int32, password: String?,
                             cancellation: BackupCancellation = .init(), progress: (UInt64) -> Void = { _ in },
                             beforePiece: () throws -> Void = {}) throws {
        if let problem = problem(in: manifest) { throw VitrineError.invalidConfig(problem) }
        let json = try encoder.encode(manifest)
        guard json.count <= maximumManifest else { throw VitrineError.unsupported("a backup of so many files") }
        try checkPassword(password)
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw systemError(errno, "the backup") }
        // What is there would stay behind the end of a shorter backup.
        guard info.st_size == 0 else { throw VitrineError.io("the file for the backup is not empty") }
        try cancellation.check()

        let layers = try Layers(writingTo: fd, password: password)
        try layers.run {
            var checksum = Checksum(manifest: json)
            var done: UInt64 = 0
            try json.withUnsafeBytes { try layers.write(manifestName, offset: nil, $0) }
            var buffer = [UInt8](repeating: 0, count: maximumPiece)
            for file in manifest.files {
                let (source, size) = try openSource(file.path, in: root)
                defer { close(source) }
                let changed = VitrineError.io("\(file.path) changed while it was being exported")
                guard UInt64(size) == file.size else { throw changed }
                var left = file.dataBytes
                try forEachDataRange(source, size: size, path: file.path) { range in
                    var start = range.lowerBound
                    while start < range.upperBound {
                        try cancellation.check()
                        let count = Int(min(off_t(maximumPiece), range.upperBound - start))
                        try buffer.withUnsafeMutableBytes { buffer in
                            try readFully(source, UnsafeMutableRawBufferPointer(rebasing: buffer[..<count]), at: start, path: file.path)
                            let runs = dataRuns(UnsafeRawBufferPointer(rebasing: buffer[..<count]), at: start)
                            if runs.isEmpty { try beforePiece() }
                            for run in runs {
                                let piece = UnsafeRawBufferPointer(rebasing: buffer[run])
                                let offset = UInt64(start) + UInt64(run.lowerBound)
                                guard UInt64(piece.count) <= left else { throw changed }
                                left -= UInt64(piece.count)
                                try cancellation.check()
                                try beforePiece()
                                try layers.write(filesPrefix + file.path, offset: offset, piece)
                                checksum.add(path: file.path, offset: offset, piece)
                                if run.upperBound < count { progress(done + UInt64(run.upperBound)) }
                            }
                        }
                        done += UInt64(count)
                        progress(done)
                        start += off_t(count)
                    }
                }
                // A file that shrank to where it had only a hole left wasn't noticed while reading.
                var info = stat()
                guard fstat(source, &info) == 0 else { throw systemError(errno, file.path) }
                guard info.st_size == size else { throw changed }
            }
            try checksum.finish().withUnsafeBytes { try layers.write(endName, offset: nil, $0) }
        }
    }

    /// Whether the backup has a password. Throws `notABackup` for any other kind of file.
    public static func isEncrypted(_ url: URL) throws -> Bool {
        let fd = try openBackup(url)
        defer { close(fd) }
        return try isEncrypted(fd)
    }

    static func isEncrypted(_ fd: Int32) throws -> Bool { try Container(fd).isEncrypted }

    /// The description alone, without reading the rest: it isn't checked against the checksum.
    /// A password for a backup that has none is ignored, here and in `read`.
    public static func readManifest(_ url: URL, password: String?) throws -> BackupManifest {
        let fd = try openBackup(url)
        defer { close(fd) }
        return try readManifest(fd, password: password)
    }

    static func readManifest(_ fd: Int32, password: String?) throws -> BackupManifest {
        let layers = try Layers(readingFrom: fd, password: password)
        defer { layers.abandon() }
        return try layers.reading { try readManifest(layers).manifest }
    }

    /// Reads and checks the whole backup. With `root`, an existing folder, its files are created in there;
    /// without, it is only checked. After an error the folder may hold some of the files.
    /// `beforePiece` runs before each piece, `progress` gets the bytes of data read so far: at the end that
    /// is at most the sum of the manifest's `dataBytes`, which counts zeros that were left out.
    @discardableResult
    public static func read(_ url: URL, password: String?, into root: URL?, cancellation: BackupCancellation = .init(),
                            progress: (UInt64) -> Void = { _ in }, beforePiece: () throws -> Void = {}) throws -> BackupManifest {
        try cancellation.check()
        let fd = try openBackup(url)
        defer { close(fd) }
        return try read(fd, password: password, into: root, cancellation: cancellation, progress: progress, beforePiece: beforePiece)
    }

    /// The same for an open file, wherever its position is.
    @discardableResult
    static func read(_ fd: Int32, password: String?, into root: URL?, cancellation: BackupCancellation = .init(),
                     progress: (UInt64) -> Void = { _ in }, beforePiece: () throws -> Void = {}) throws -> BackupManifest {
        try cancellation.check()
        let layers = try Layers(readingFrom: fd, password: password)
        return try layers.run {
            let (manifest, json) = try readManifest(layers)
            let output = try Output(files: manifest.files, root: root)
            var checksum = Checksum(manifest: json)
            var done: UInt64 = 0
            var buffer = [UInt8](repeating: 0, count: maximumPiece)
            while true {
                try cancellation.check()
                guard let entry = try layers.next() else { throw BackupError.damaged("its end is missing") }
                if entry.name == endName { try checkEnd(entry, layers, checksum); break }
                let piece = try output.accept(entry)
                try beforePiece()
                try buffer.withUnsafeMutableBytes { buffer in
                    let bytes = UnsafeMutableRawBufferPointer(rebasing: buffer[..<piece.count])
                    try layers.read(into: bytes)
                    checksum.add(path: piece.path, offset: piece.offset, UnsafeRawBufferPointer(bytes))
                    try output.write(UnsafeRawBufferPointer(bytes), of: piece)
                }
                done += UInt64(piece.count)
                progress(done)
            }
            try output.finish()
            return manifest
        }
    }

    // MARK: Manifest

    private static func readManifest(_ layers: Layers) throws -> (manifest: BackupManifest, json: Data) {
        // Another Apple Archive starts with something else.
        guard let entry = try layers.next(), entry.name == manifestName else { throw BackupError.notABackup }
        guard entry.offset == nil, entry.size > 0, entry.size <= maximumManifest else {
            throw BackupError.damaged("its description has an invalid size")
        }
        var json = Data(count: Int(entry.size))
        try json.withUnsafeMutableBytes { try layers.read(into: $0) }
        struct Version: Decodable { var version: Int }
        let unreadable = BackupError.damaged("its description can't be read")
        // The version first: nothing else needs to look the same in a newer one.
        guard let version = try? decoder.decode(Version.self, from: json).version else { throw unreadable }
        guard version <= BackupManifest.currentVersion else { throw BackupError.newerVersion(version) }
        guard let manifest = try? decoder.decode(BackupManifest.self, from: json) else { throw unreadable }
        if let problem = problem(in: manifest) { throw BackupError.damaged(problem) }
        for file in manifest.files { try checkSize(max(file.size, file.virtualSize ?? 0), of: file.path) }
        return (manifest, json)
    }

    static func checkSize(_ size: UInt64, of path: String) throws {
        guard size <= maximumFileSize else { throw BackupError.diskTooLarge(VMBackup.printable(path, 100), size: size) }
    }

    /// Why a manifest is refused, for writing as for reading.
    private static func problem(in manifest: BackupManifest) -> String? {
        guard manifest.version == BackupManifest.currentVersion else { return "unknown version \(manifest.version)" }
        // As APFS compares names: without case, and Swift compares composed and decomposed as equal.
        func key(_ path: String) -> String { path.folding(options: .caseInsensitive, locale: nil) }
        var paths = Set<String>()
        var sizes: UInt64 = 0
        for file in manifest.files {
            guard file.path.utf8.count <= maximumPath, SnapshotStore.isRelativePath(file.path) else {
                return "unsafe path \(file.path.prefix(100).debugDescription)"
            }
            guard paths.insert(key(file.path)).inserted else { return "\(file.path) is listed twice" }
            let (sum, overflow) = sizes.addingReportingOverflow(file.size)
            guard file.size <= UInt64(off_t.max), file.dataBytes <= file.size, !overflow else { return "\(file.path) has an invalid size" }
            sizes = sum
        }
        for file in manifest.files {
            var parent = SnapshotStore.pathComponents(file.path).dropLast()
            while !parent.isEmpty {
                guard !paths.contains(key(parent.joined(separator: "/"))) else { return "\(file.path) is inside another file" }
                parent = parent.dropLast()
            }
        }
        return nil
    }

    private static func checkEnd(_ entry: Entry, _ layers: Layers, _ checksum: Checksum) throws {
        let expected = checksum.finish()
        guard entry.offset == nil, entry.size == expected.count else { throw BackupError.damaged("its end is invalid") }
        var stored = Data(count: expected.count)
        try stored.withUnsafeMutableBytes { try layers.read(into: $0) }
        // Looks at every byte, wherever the first difference is.
        guard zip(stored, expected).reduce(0, { $0 | ($1.0 ^ $1.1) }) == 0 else {
            throw BackupError.damaged("its contents don't match the checksum")
        }
        guard try layers.next() == nil, layers.isAtEnd else { throw BackupError.damaged("there is more after its end") }
    }

    /// What `end` holds: the number of pieces, then the SHA-256 of the manifest (length, bytes) and of each
    /// piece (length of its path, path, offset, length, data). Numbers are 64 bits, little-endian.
    private struct Checksum {
        private var hash = SHA256()
        private var pieces: UInt64 = 0

        init(manifest: Data) {
            add(UInt64(manifest.count))
            hash.update(data: manifest)
        }

        private mutating func add(_ number: UInt64) {
            withUnsafeBytes(of: number.littleEndian) { hash.update(bufferPointer: $0) }
        }

        mutating func add(path: String, offset: UInt64, _ data: UnsafeRawBufferPointer) {
            add(UInt64(path.utf8.count))
            hash.update(data: Data(path.utf8))
            add(offset)
            add(UInt64(data.count))
            hash.update(bufferPointer: data)
            pieces += 1
        }

        func finish() -> Data { withUnsafeBytes(of: pieces.littleEndian) { Data($0) } + Data(hash.finalize()) }
    }

    // MARK: Archive

    private struct Entry {
        var name: String
        var offset: UInt64?
        var size: UInt64
    }

    /// The start of the file, which says how much memory and time macOS takes to open it.
    private struct Container {
        let isEncrypted: Bool
        let blockSize: UInt64?

        init(_ fd: Int32) throws {
            var bytes = [UInt8](repeating: 0, count: 12)
            let count = pread(fd, &bytes, bytes.count, 0)
            guard count >= 0 else { throw systemError(errno, "the backup") }
            guard count == bytes.count else { throw BackupError.notABackup }
            switch Array(bytes[..<4]) {
            case Array("pbze".utf8): // LZFSE, then the block size
                isEncrypted = false
                blockSize = bytes[4...].reduce(0) { $0 << 8 | UInt64($1) }
            case Array("AEA1".utf8):
                // Profile 5; scrypt's cost, where 0 is what macOS writes and 3 takes over 1 GB and 7 s; the
                // size of the public data, which a backup doesn't have.
                guard bytes[4...6].elementsEqual([5, 0, 0]), bytes[7] <= 2, bytes[8...].allSatisfy({ $0 == 0 }) else { throw BackupError.notABackup }
                isEncrypted = true
                blockSize = nil // encrypted, see Layers
            default: throw BackupError.notABackup
            }
        }
    }

    /// AppleArchive's streams over a file: entries, over compression (and encryption), over bytes.
    /// Many of its calls say only that something failed; `reading` and `run` turn that into the reason.
    ///
    /// Entries are written with `ArchiveStream` but read without it: AppleArchive ends the process when an
    /// entry has a field name it can't represent, which a single damaged byte is enough for.
    private final class Layers {
        private typealias Key = ArchiveHeader.FieldKey
        private static let type = Key("TYP"), path = Key("PAT"), offset = Key("OFF"), data = Key("DAT")

        private let file: FileStream
        private let isWriting: Bool
        private let bytes: ArchiveByteStream
        private var coded: ArchiveByteStream?
        private var entries: ArchiveStream?

        private init(_ fd: Int32, isWriting: Bool, open: (Layers) throws -> Void) throws {
            file = try FileStream(fd)
            self.isWriting = isWriting
            guard let bytes = ArchiveByteStream.customStream(instance: file) else { throw VitrineError.io("can't open the backup") }
            self.bytes = bytes
            do { try open(self) } catch {
                abandon()
                throw reason(for: error)
            }
        }

        convenience init(writingTo fd: Int32, password: String?) throws {
            try self.init(fd, isWriting: true) { layers in
                if let password {
                    let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__scrypt__none,
                                                           compressionAlgorithm: .lzfse, compressionBlockSize: compressionBlock)
                    try context.setPassword(archivePassword(password))
                    layers.coded = ArchiveByteStream.encryptionStream(writingTo: layers.bytes, encryptionContext: context)
                } else {
                    layers.coded = ArchiveByteStream.compressionStream(using: .lzfse, writingTo: layers.bytes, blockSize: compressionBlock)
                }
                guard let coded = layers.coded, let entries = ArchiveStream.encodeStream(writingTo: coded) else { throw ArchiveError.ioError }
                layers.entries = entries
            }
        }

        convenience init(readingFrom fd: Int32, password: String?) throws {
            let container = try Container(fd)
            if container.isEncrypted, password == nil { throw BackupError.needsPassword }
            let wrongBlocks = BackupError.damaged("its blocks have an invalid size")
            try self.init(fd, isWriting: false) { layers in
                if container.isEncrypted, let password {
                    guard let context = ArchiveEncryptionContext(from: layers.bytes) else { throw ArchiveError.ioError }
                    try context.setPassword(archivePassword(password))
                    guard context.decryptAttributes() else { throw layers.file.failure ?? BackupError.wrongPasswordOrDamaged }
                    guard context.compressionBlockSize == compressionBlock else { throw wrongBlocks }
                    layers.coded = ArchiveByteStream.decryptionStream(readingFrom: layers.bytes, encryptionContext: context)
                    if layers.coded == nil { throw layers.file.failure ?? BackupError.wrongPasswordOrDamaged }
                } else {
                    guard container.blockSize == UInt64(compressionBlock) else { throw wrongBlocks }
                    layers.coded = ArchiveByteStream.decompressionStream(readingFrom: layers.bytes)
                    if layers.coded == nil { throw ArchiveError.ioError }
                }
            }
        }

        /// Everything in the file was read.
        var isAtEnd: Bool { file.isAtEnd }

        func write(_ name: String, offset: UInt64?, _ bytes: UnsafeRawBufferPointer) throws {
            guard let entries else { throw ArchiveError.ioError }
            let header = ArchiveHeader()
            header.append(.uint(key: Self.type, value: UInt64(UInt8(ascii: "F"))))
            header.append(.string(key: Self.path, value: name))
            if let offset { header.append(.uint(key: Self.offset, value: offset)) }
            header.append(.blob(key: Self.data, size: UInt64(bytes.count)))
            try entries.writeHeader(header)
            try entries.writeBlob(key: Self.data, from: bytes)
        }

        /// The next entry; nil at the end. Its header is "AA01", the header's size in 16 bits, and the fields
        /// that `write` gives it, in that order: a name, a letter for the type, and the value (little-endian).
        func next() throws -> Entry? {
            var start = [UInt8](repeating: 0, count: 6)
            let count = try start.withUnsafeMutableBytes { try readUpTo($0) }
            if count == 0 { return nil }
            let invalid = BackupError.damaged("it has an invalid entry")
            let size = Int(start[4]) | Int(start[5]) << 8
            guard count == start.count, start.starts(with: Array("AA01".utf8)), size > start.count else { throw invalid }
            var header = [UInt8](repeating: 0, count: size - start.count)
            try header.withUnsafeMutableBytes { try read(into: $0) }

            var rest = header[...]
            func take(_ count: Int) throws -> ArraySlice<UInt8> {
                guard rest.count >= count else { throw invalid }
                defer { rest = rest.dropFirst(count) }
                return rest.prefix(count)
            }
            func number(_ count: Int) throws -> UInt64 { try take(count).reversed().reduce(0) { $0 << 8 | UInt64($1) } }
            /// The size of the number after the field's name, by its type's letter.
            func field(_ name: String, _ types: [Character: Int]) throws -> Int {
                guard try take(3).elementsEqual(name.utf8), let type = try take(1).first,
                      let count = types[Character(Unicode.Scalar(type))] else { throw invalid }
                return count
            }
            guard try number(field("TYP", ["1": 1])) == UInt64(UInt8(ascii: "F")) else { throw invalid }
            let length = Int(try number(field("PAT", ["P": 2])))
            guard let name = String(bytes: try take(length), encoding: .utf8) else { throw invalid }
            var offset: UInt64?
            if rest.starts(with: "OFF".utf8) { offset = try number(field("OFF", ["1": 1, "2": 2, "4": 4, "8": 8])) }
            let dataSize = try number(field("DAT", ["A": 2, "B": 4, "C": 8]))
            guard rest.isEmpty else { throw invalid }
            return Entry(name: name, offset: offset, size: dataSize)
        }

        /// The next bytes: the data of the entry that `next` returned, all of it.
        func read(into buffer: UnsafeMutableRawBufferPointer) throws {
            guard try readUpTo(buffer) == buffer.count else { throw BackupError.damaged("its end is missing") }
        }

        private func readUpTo(_ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            guard let coded else { throw ArchiveError.ioError }
            var done = 0
            while done < buffer.count {
                let count = try coded.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[done...]))
                if count == 0 { break }
                done += count
            }
            return done
        }

        func reading<T>(_ body: () throws -> T) throws -> T {
            do { return try body() } catch { throw reason(for: error) }
        }

        /// Runs `body`, then closes the streams: when writing, the last data is written only then.
        func run<T>(_ body: () throws -> T) throws -> T {
            do {
                let result = try body()
                if let entries { self.entries = nil; try entries.close() }
                if let coded { self.coded = nil; try coded.close() }
                try bytes.close()
                if let failure = file.failure { throw failure }
                return result
            } catch {
                abandon()
                throw reason(for: error)
            }
        }

        func abandon() {
            entries?.cancel()
            coded?.cancel()
            try? entries?.close()
            try? coded?.close()
            (entries, coded) = (nil, nil)
        }

        private func reason(for error: Error) -> Error {
            guard error is ArchiveError else { return error }
            return file.failure ?? (isWriting ? VitrineError.io("can't write the backup") : BackupError.damaged("its data can't be read"))
        }
    }

    /// The backup's file, for AppleArchive, which calls it from its own threads. Keeps the reason of a
    /// failure, which AppleArchive doesn't pass on.
    private final class FileStream: ArchiveByteStreamProtocol, @unchecked Sendable {
        private let size: Int64
        private let fd: Int32
        private let lock = NSLock()
        private var position: Int64 = 0
        private var firstFailure: Error?

        init(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw systemError(errno, "the backup") }
            self.fd = fd
            size = info.st_size
        }

        var failure: Error? { lock.withLock { firstFailure } }
        var isAtEnd: Bool { lock.withLock { position == size } }

        /// Calls `body` until `count` bytes are done or the end is reached.
        private func transfer(_ count: Int, _ body: (_ done: Int) -> Int) throws -> Int {
            var done = 0
            while done < count {
                let result = body(done)
                if result == 0 { break }
                if result < 0 {
                    if errno == EINTR { continue }
                    let error = systemError(errno, "the backup")
                    lock.withLock { firstFailure = firstFailure ?? error }
                    throw error
                }
                done += result
            }
            return done
        }

        /// Reserves the next `count` bytes.
        private func advance(_ count: Int) -> Int64 {
            lock.withLock { defer { position += Int64(count) }; return position }
        }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            let start = advance(buffer.count)
            let count = try read(into: buffer, atOffset: start)
            _ = advance(count - buffer.count)
            return count
        }

        func read(into buffer: UnsafeMutableRawBufferPointer, atOffset offset: Int64) throws -> Int {
            try transfer(buffer.count) { pread(fd, buffer.baseAddress! + $0, buffer.count - $0, offset + Int64($0)) }
        }

        func write(from buffer: UnsafeRawBufferPointer) throws -> Int {
            try write(from: buffer, atOffset: advance(buffer.count))
        }

        func write(from buffer: UnsafeRawBufferPointer, atOffset offset: Int64) throws -> Int {
            try transfer(buffer.count) { pwrite(fd, buffer.baseAddress! + $0, buffer.count - $0, offset + Int64($0)) }
        }

        func seek(toOffset offset: Int64, relativeTo origin: FileDescriptor.SeekOrigin) throws -> Int64 {
            try lock.withLock {
                switch origin {
                case .start: position = offset
                case .current: position += offset
                default: throw POSIXError(.EINVAL)
                }
                return position
            }
        }

        func cancel() {}
        func close() throws {}
    }

    /// macOS refuses passwords under 20 bytes, so the archive gets a hash instead.
    private static func archivePassword(_ password: String) -> String {
        SHA256.hash(data: Data(("vitrine-backup-1\n" + normalized(password)).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func normalized(_ password: String) -> String { password.precomposedStringWithCanonicalMapping }

    // MARK: Files

    private struct Piece {
        var path: String
        var offset: UInt64
        var count: Int
        /// Between the piece before it in the same file and this one: a hole.
        var gap: Range<UInt64>
    }

    /// Checks each piece against the manifest and, with a folder, writes it there. Pieces come in the order
    /// of the manifest's files, so one file is open at a time.
    private final class Output {
        private let files: [BackupManifest.File]
        private let indexes: [String: Int]
        private let root: Int32?
        /// Files before this one are created; the last of them is the current one.
        private var created = 0
        private var current: Int32?
        private var end: UInt64 = 0
        private var stored: UInt64 = 0
        /// Of the disk that holds `root`; holes start and end at its multiples.
        private var blockSize: UInt64 = 0

        init(files: [BackupManifest.File], root: URL?) throws {
            self.files = files
            indexes = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1.path, $0) })
            self.root = try root.map { try openFolder($0) }
            var info = statfs()
            if let root = self.root, fstatfs(root, &info) == 0 { blockSize = UInt64(info.f_bsize) }
        }

        deinit {
            if let current { close(current) }
            if let root { close(root) }
        }

        func accept(_ entry: Entry) throws -> Piece {
            // By bytes: Swift compares composed and decomposed as equal, and joins "/" with a combining mark.
            let path = String(decoding: entry.name.utf8.dropFirst(filesPrefix.utf8.count), as: UTF8.self)
            guard entry.name.utf8.starts(with: filesPrefix.utf8), let index = indexes[path], files[index].path.utf8.elementsEqual(path.utf8) else {
                throw BackupError.damaged("it has data for a file that isn't listed")
            }
            let file = files[index]
            guard let offset = entry.offset, entry.size > 0, entry.size <= maximumPiece,
                  entry.size <= file.size, offset <= file.size - entry.size else {
                throw BackupError.damaged("\(path) has data in an invalid place")
            }
            guard index >= created - 1 else { throw BackupError.damaged("its files are out of order") }
            while created <= index { try createNext() }
            guard offset >= end, entry.size <= file.dataBytes - stored else {
                throw BackupError.damaged("\(path) has overlapping or too much data")
            }
            let gap = end..<offset
            end = offset + entry.size
            stored += entry.size
            return Piece(path: path, offset: offset, count: Int(entry.size), gap: gap)
        }

        func write(_ bytes: UnsafeRawBufferPointer, of piece: Piece) throws {
            guard let current else { return }
            var done = 0
            while done < bytes.count {
                let count = pwrite(current, bytes.baseAddress! + done, bytes.count - done, off_t(piece.offset) + off_t(done))
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw systemError(count < 0 ? errno : EIO, piece.path) }
                done += count
            }
            makeHole(piece.gap)
        }

        /// APFS fills a gap of up to 16 MB with real zeros when data is written after it, or before the end
        /// of the file. This gives them back. Where holes don't exist the zeros stay, which is as correct.
        private func makeHole(_ gap: Range<UInt64>) {
            guard let current, blockSize > 0 else { return }
            let start = (gap.lowerBound + blockSize - 1) / blockSize * blockSize
            let end = gap.upperBound / blockSize * blockSize
            guard start < end else { return }
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(start), fp_length: off_t(end - start))
            _ = fcntl(current, F_PUNCHHOLE, &hole)
        }

        /// Creates the files that have no data and closes the last one.
        func finish() throws {
            while created < files.count { try createNext() }
            try closeCurrent()
        }

        private func createNext() throws {
            try closeCurrent()
            let file = files[created]
            if let root {
                let fd = try openInside(root, file.path, flags: O_RDWR | O_CREAT | O_EXCL, creatingFolders: true)
                current = fd
                // The holes come from the size: only the pieces are written.
                guard file.size == 0 || ftruncate(fd, off_t(file.size)) == 0 else { throw systemError(errno, file.path) }
            }
            created += 1
            end = 0
            stored = 0
        }

        private func closeCurrent() throws {
            guard let fd = current else { return }
            if end > 0 { makeHole(end..<files[created - 1].size) }
            current = nil
            guard close(fd) == 0 else { throw systemError(errno, files[created - 1].path) }
        }
    }

    /// The caller closes it.
    static func openBackup(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? VitrineError.fileNotFound(url.path) : systemError(errno, url.path) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw BackupError.notABackup
        }
        // It is read once, from start to end; keep what is in memory for others.
        _ = fcntl(fd, F_NOCACHE, 1)
        return fd
    }

    private static func openFolder(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw systemError(errno, url.path) }
        return fd
    }

    /// Opens a file below `root` one folder at a time, so that no symbolic link is followed on the way.
    private static func openInside(_ root: Int32, _ path: String, flags: Int32, creatingFolders: Bool) throws -> Int32 {
        var components = SnapshotStore.pathComponents(path)
        let name = components.removeLast()
        var folder = root
        defer { if folder != root { close(folder) } }
        for component in components {
            if creatingFolders, mkdirat(folder, component, 0o700) != 0, errno != EEXIST { throw systemError(errno, path) }
            let next = openat(folder, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw systemError(errno, path) }
            if folder != root { close(folder) }
            folder = next
        }
        let fd = openat(folder, name, flags | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw errno == EEXIST ? BackupError.exists(path) : systemError(errno, path) }
        return fd
    }

    private static func openSource(_ path: String, in root: URL) throws -> (fd: Int32, size: off_t) {
        guard SnapshotStore.isRelativePath(path) else { throw VitrineError.invalidConfig("unsafe path \(path)") }
        let folder = try openFolder(root)
        defer { close(folder) }
        let fd = try openInside(folder, path, flags: O_RDONLY | O_NONBLOCK, creatingFolders: false)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw VitrineError.invalidConfig("\(path) is not a regular file")
        }
        return (fd, info.st_size)
    }

    /// The parts of a file that aren't holes, in order; all of it where the disk's format can't tell.
    private static func forEachDataRange(_ fd: Int32, size: off_t, path: String, _ body: (Range<off_t>) throws -> Void) throws {
        var position: off_t = 0
        while position < size {
            let start = lseek(fd, position, SEEK_DATA)
            if start < 0 {
                switch errno {
                case ENXIO: return // only a hole is left
                case ENOTTY, EINVAL, ENOTSUP, EOPNOTSUPP: return try body(position..<size)
                default: throw systemError(errno, path)
                }
            }
            guard start < size else { return }
            let hole = lseek(fd, start, SEEK_HOLE)
            guard hole > start else { return try body(start..<size) }
            position = min(hole, size)
            try body(start..<position)
        }
    }

    private static func readFully(_ fd: Int32, _ buffer: UnsafeMutableRawBufferPointer, at offset: off_t, path: String) throws {
        var done = 0
        while done < buffer.count {
            let count = pread(fd, buffer.baseAddress! + done, buffer.count - done, offset + off_t(done))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw systemError(errno, path) }
            guard count > 0 else { throw VitrineError.io("\(path) became shorter while it was being exported") }
            done += count
        }
    }

    /// The ranges of `bytes`, read at `offset` of a file, without the blocks that are all zeros.
    private static func dataRuns(_ bytes: UnsafeRawBufferPointer, at offset: off_t) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start = 0
        while start < bytes.count {
            let end = min(bytes.count, start + zeroBlock - Int(offset + off_t(start)) % zeroBlock)
            let block = bytes.baseAddress! + start
            // Zero when the first byte is and each equals the next.
            if bytes[start] != 0 || memcmp(block, block + 1, end - start - 1) != 0 {
                if let last = runs.last, last.upperBound == start { runs[runs.count - 1] = last.lowerBound..<end } else { runs.append(start..<end) }
            }
            start = end
        }
        return runs
    }

    private static func systemError(_ code: Int32, _ subject: String) -> Error {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO, userInfo: [NSLocalizedDescriptionKey: "\(subject): \(String(cString: strerror(code)))"])
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
