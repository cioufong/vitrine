import AppleArchive
import CryptoKit
import Foundation
import System
import XCTest
@testable import VitrineCore

final class BackupArchiveTests: XCTestCase {
    private var root: URL!
    private var source: URL!
    private let fm = FileManager.default
    private let password = "correct horse"
    /// The file of the last `write`, also when it threw.
    private var lastWritten: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vitrine-backup-archive-\(UUID())")
        source = root.appendingPathComponent("source")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? fm.removeItem(at: root) }

    // MARK: Helpers

    private func random(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, count) }
        return data
    }

    private func put(_ path: String, _ data: Data) throws {
        let url = source.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    /// A file of `size` bytes with data only at the given offsets.
    private func putSparse(_ path: String, size: UInt64, _ pieces: [UInt64: Data]) throws {
        try put(path, Data())
        let handle = try FileHandle(forWritingTo: source.appendingPathComponent(path))
        try handle.truncate(atOffset: size)
        for (offset, data) in pieces {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
        }
        try handle.close()
    }

    private func manifest(_ files: [BackupManifest.File]) -> BackupManifest {
        BackupManifest(created: Date(), vitrineVersion: "0.5.0", vmID: UUID(), name: "Täst", guestOS: "linux",
                       architecture: "aarch64", backend: "vz", installedOS: nil, files: files)
    }

    private func manifest(_ paths: String...) throws -> BackupManifest {
        manifest(try paths.map { try BackupArchive.file($0, in: source) })
    }

    private func write(_ manifest: BackupManifest, password: String? = nil, flags: Int32 = O_RDWR,
                       cancellation: BackupCancellation = .init(), progress: (UInt64) -> Void = { _ in },
                       beforePiece: () throws -> Void = {}) throws -> URL {
        let url = root.appendingPathComponent("\(UUID()).vitrinebackup")
        lastWritten = url
        XCTAssertTrue(fm.createFile(atPath: url.path, contents: nil))
        let fd = open(url.path, flags)
        defer { close(fd) }
        try BackupArchive.write(manifest: manifest, root: source, to: fd, password: password,
                                cancellation: cancellation, progress: progress, beforePiece: beforePiece)
        return url
    }

    private func newTarget() throws -> URL {
        let url = root.appendingPathComponent("target-\(UUID())")
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func allocated(_ url: URL) -> UInt64 { DiskImage.allocatedSize(of: url) }

    private func assertDamaged(_ url: URL, password: String? = nil, reason: String = "", _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try BackupArchive.read(url, password: password, into: nil), message, file: file, line: line) {
            guard case BackupError.damaged(let actual) = $0, reason.isEmpty || actual.contains(reason) else {
                return XCTFail("\(message): \($0)", file: file, line: line)
            }
        }
    }

    /// What a failed or cancelled `write` left can't be taken for a backup.
    private func assertUnfinishedIsRefused(password: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try BackupArchive.read(lastWritten, password: password, into: nil), file: file, line: line) {
            switch $0 {
            case BackupError.damaged, BackupError.notABackup, BackupError.wrongPasswordOrDamaged: break
            default: XCTFail("\($0)", file: file, line: line)
            }
        }
    }

    /// A small VM: incompressible, compressible, empty and nested files.
    private func smallVM() throws -> BackupManifest {
        try put("config.json", Data((0..<400).flatMap { "\"key\($0)\": \($0 * $0),\n".utf8 }))
        try put("disk.img", random(150_001))
        try put("empty.img", Data())
        try put("tpm/state/tpm2", random(3000))
        return try manifest("config.json", "disk.img", "empty.img", "tpm/state/tpm2")
    }

    private func assertSameFiles(_ manifest: BackupManifest, _ target: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        for entry in manifest.files {
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent(entry.path)),
                           try Data(contentsOf: source.appendingPathComponent(entry.path)), entry.path, file: file, line: line)
        }
    }

    // MARK: Round trips

    func testRoundTrip() throws {
        let gigabyte: UInt64 = 1 << 30, piece = 4 << 20
        let pieces = Dictionary(uniqueKeysWithValues: [0, gigabyte + 4096, 3 * gigabyte, 5 * gigabyte + 65536,
                                                       8 * gigabyte - UInt64(piece)].map { ($0, random(piece)) })
        try putSparse("disk.img", size: 8 * gigabyte, pieces)
        try put("dense.img", random(9_000_001))
        try put("empty.bin", Data())
        try put("tpm/a/state", Data("nested".utf8))
        try put("\u{301}b", Data("beside".utf8))
        let written = try manifest("disk.img", "dense.img", "empty.bin", "tpm/a/state", "\u{301}b")
        XCTAssertEqual(written.files[0].size, 8 * gigabyte)
        XCTAssertLessThan(written.files[0].dataBytes, 21 << 20)

        for password in [nil, password] {
            var progress: [UInt64] = [], hooks = 0
            let url = try write(written, password: password, progress: { progress.append($0) }, beforePiece: { hooks += 1 })
            XCTAssertEqual(try BackupArchive.isEncrypted(url), password != nil)
            XCTAssertEqual(try BackupArchive.readManifest(url, password: password), written)
            XCTAssertEqual(try BackupArchive.read(url, password: password, into: nil), written)

            let target = try newTarget()
            var restored: [UInt64] = [], restoreHooks = 0
            XCTAssertEqual(try BackupArchive.read(url, password: password, into: target, progress: { restored.append($0) },
                                                  beforePiece: { restoreHooks += 1 }), written)
            // Whole blocks around the data at an odd offset.
            let total = UInt64(5 * piece + 9_000_001 + 12)
            XCTAssertTrue((total...total + 65536).contains(try XCTUnwrap(progress.last)))
            XCTAssertEqual(progress, progress.sorted())
            XCTAssertEqual(restored, progress)
            XCTAssertEqual(hooks, progress.count)
            XCTAssertEqual(restoreHooks, hooks)

            try assertSameFiles(manifest(Array(written.files.dropFirst())), target)
            // All of the 20 MB is where it belongs, and nothing else takes space: the rest is holes.
            let disk = target.appendingPathComponent("disk.img")
            let handle = try FileHandle(forReadingFrom: disk)
            XCTAssertEqual(try handle.seekToEnd(), 8 * gigabyte)
            for (offset, data) in pieces {
                try handle.seek(toOffset: offset)
                XCTAssertEqual(try handle.read(upToCount: piece), data)
            }
            try handle.close()
            XCTAssertLessThanOrEqual(allocated(disk), allocated(source.appendingPathComponent("disk.img")) + 65536)
            for entry in written.files {
                let attributes = try fm.attributesOfItem(atPath: target.appendingPathComponent(entry.path).path)
                XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
            }
        }
    }

    func testZeroBlocksStayHoles() throws {
        var data = Data(count: 12 << 20)
        data.replaceSubrange((5 << 20)..<(5 << 20) + 10, with: Data("some bytes".utf8))
        data[data.count - 1] = 1
        try put("disk.img", data)
        XCTAssertGreaterThanOrEqual(allocated(source.appendingPathComponent("disk.img")), 12 << 20)
        var progress: [UInt64] = [], hooks = 0, stored: UInt64 = 0
        let written = try manifest("disk.img")
        let url = try write(written, progress: { progress.append($0) }, beforePiece: { hooks += 1 })
        // The zeros take time to read too.
        XCTAssertEqual(progress, [4 << 20, (5 << 20) + 65536, 8 << 20, 12 << 20])
        XCTAssertEqual(hooks, 3)
        let target = try newTarget()
        try BackupArchive.read(url, password: nil, into: target, progress: { stored = $0 })
        XCTAssertEqual(stored, 2 * 65536)
        try assertSameFiles(written, target)
        XCTAssertLessThanOrEqual(allocated(target.appendingPathComponent("disk.img")), 4 * 65536)
    }

    /// APFS makes real zeros of small gaps unless told otherwise.
    func testSmallGapsStayHoles() throws {
        let step: UInt64 = 1 << 20
        let pieces = Dictionary(uniqueKeysWithValues: (0..<60).map { ($0 * step + 65536, random(65536)) })
        try putSparse("disk.img", size: 64 * step + 1000, pieces)
        let written = try manifest("disk.img")
        let target = try newTarget()
        try BackupArchive.read(try write(written), password: nil, into: target)
        try assertSameFiles(written, target)
        XCTAssertLessThanOrEqual(allocated(target.appendingPathComponent("disk.img")), 61 * 65536)
    }

    /// Holes are made in whole blocks: never over the data on either side of a gap.
    func testGapsWithUnalignedEdges() throws {
        let first = random(1000), second = random(1000)
        let url = try craft(files: [.init(path: "a", size: 20000, dataBytes: 2000)], [.piece("a", 1000, first), .piece("a", 10000, second)])
        let target = try newTarget()
        try BackupArchive.read(url, password: nil, into: target)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a")),
                       Data(count: 1000) + first + Data(count: 8000) + second + Data(count: 9000))
    }

    /// HFS+ can't tell where a file has holes; its size also makes the disk fill up.
    func testDiskWithoutHolesAndFullDisk() throws {
        let image = root.appendingPathComponent("hfs.dmg"), mount = root.appendingPathComponent("hfs")
        guard try runTool("/usr/bin/hdiutil", ["create", "-quiet", "-size", "20m", "-fs", "HFS+", "-volname", "VitrineTest", image.path]) == 0,
              try runTool("/usr/bin/hdiutil", ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path]) == 0
        else { throw XCTSkip("can't make a disk image here") }
        defer { _ = try? runTool("/usr/bin/hdiutil", ["detach", "-quiet", "-force", mount.path]) }

        let outside = source!
        source = mount
        var data = Data(count: 1 << 20)
        data.replaceSubrange(700_000..<700_004, with: Data("data".utf8))
        try put("disk.img", data)
        let written = try manifest("disk.img")
        XCTAssertEqual(written.files[0].dataBytes, 1 << 20)
        let target = try newTarget()
        try BackupArchive.read(try write(written), password: nil, into: target)
        try assertSameFiles(written, target)

        source = outside
        try put("big.img", random(40 << 20))
        let big = try manifest("big.img")
        let full = open(mount.appendingPathComponent("full").path, O_RDWR | O_CREAT, 0o600)
        defer { close(full) }
        for password in [nil, password] {
            XCTAssertThrowsError(try BackupArchive.write(manifest: big, root: source, to: full, password: password)) {
                XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC, "\($0)")
            }
            ftruncate(full, 0)
        }
        XCTAssertThrowsError(try BackupArchive.read(try write(big), password: nil, into: mount)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .ENOSPC, "\($0)")
        }
    }

    // MARK: Damage

    /// A changed bit that LZFSE itself ignores (padding) can't be told from an undamaged file, so
    /// without a password a file may still be accepted, but only with exactly the same contents.
    func testAnyFlippedByteIsRefused() throws {
        let written = try smallVM()
        for password in [nil, password] {
            let good = try Data(contentsOf: try write(written, password: password))
            let positions = Array(0..<40) + Array((good.count - 40)..<good.count)
                + (0..<200).map { _ in Int.random(in: 0..<good.count) }
            let flips = positions.map { ($0, UInt8(1) << UInt8.random(in: 0..<8)) }
            let accepted = NSLock()
            var harmless = 0
            DispatchQueue.concurrentPerform(iterations: flips.count) { index in
                let (position, bit) = flips[index]
                var bad = good
                bad[position] ^= bit
                let url = root.appendingPathComponent("flip-\(index)")
                let target = root.appendingPathComponent("flipped-\(index)")
                do {
                    try bad.write(to: url)
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    let read = try? BackupArchive.read(url, password: password, into: target)
                    if let read {
                        XCTAssertNil(password, "byte \(position), bit \(bit)")
                        XCTAssertEqual(read, written, "byte \(position), bit \(bit)")
                        try assertSameFiles(written, target)
                        accepted.withLock { harmless += 1 }
                    }
                    try fm.removeItem(at: url)
                    try fm.removeItem(at: target)
                } catch { XCTFail("\(error)") }
            }
            XCTAssertLessThan(harmless, 20)
        }
    }

    func testAnyCutIsRefused() throws {
        let written = try smallVM()
        for password in [nil, password] {
            let good = try Data(contentsOf: try write(written, password: password))
            let lengths = Array(0..<40) + Array((good.count - 40)..<good.count)
                + (0..<40).map { _ in Int.random(in: 0..<good.count) }
            DispatchQueue.concurrentPerform(iterations: lengths.count) { index in
                let url = root.appendingPathComponent("cut-\(index)")
                do {
                    try good.prefix(lengths[index]).write(to: url)
                    XCTAssertThrowsError(try BackupArchive.read(url, password: password, into: nil), "\(lengths[index]) of \(good.count) bytes")
                } catch { XCTFail("\(error)") }
            }
            let longer = root.appendingPathComponent("longer")
            try (good + Data("more".utf8)).write(to: longer)
            assertDamaged(longer, password: password)
        }
    }

    func testNotABackup() throws {
        for (name, data) in [("empty", Data()), ("text", Data("hello, this is no backup at all".utf8)), ("zip", Data("PK\u{3}\u{4}".utf8) + random(500))] {
            let url = root.appendingPathComponent(name)
            try data.write(to: url)
            XCTAssertThrowsError(try BackupArchive.isEncrypted(url)) { XCTAssertEqual($0 as? BackupError, .notABackup) }
            XCTAssertThrowsError(try BackupArchive.readManifest(url, password: nil)) { XCTAssertEqual($0 as? BackupError, .notABackup) }
        }
        XCTAssertThrowsError(try BackupArchive.isEncrypted(root)) { XCTAssertEqual($0 as? BackupError, .notABackup) }
        XCTAssertThrowsError(try BackupArchive.isEncrypted(root.appendingPathComponent("missing"))) {
            guard case VitrineError.fileNotFound = $0 else { return XCTFail("\($0)") }
        }
        // Another Apple Archive.
        let other = try craft([Entry("holiday.jpg", random(100))])
        XCTAssertThrowsError(try BackupArchive.readManifest(other, password: nil)) { XCTAssertEqual($0 as? BackupError, .notABackup) }
    }

    // MARK: Passwords

    func testWrongPassword() throws {
        let url = try write(try smallVM(), password: password)
        for wrong in ["correct horsf", "Correct horse", "", "short"] {
            XCTAssertThrowsError(try BackupArchive.readManifest(url, password: wrong)) { XCTAssertEqual($0 as? BackupError, .wrongPasswordOrDamaged) }
            XCTAssertThrowsError(try BackupArchive.read(url, password: wrong, into: nil)) { XCTAssertEqual($0 as? BackupError, .wrongPasswordOrDamaged) }
        }
        XCTAssertThrowsError(try BackupArchive.readManifest(url, password: nil)) { XCTAssertEqual($0 as? BackupError, .needsPassword) }
        XCTAssertThrowsError(try BackupArchive.read(url, password: nil, into: nil)) { XCTAssertEqual($0 as? BackupError, .needsPassword) }
    }

    func testShortAndUnicodePassword() throws {
        let written = try smallVM()
        for short in ["", "1234567", "e\u{301}e\u{301}e\u{301}e\u{301}"] {
            XCTAssertThrowsError(try write(written, password: short)) { XCTAssertEqual($0 as? BackupError, .passwordTooShort) }
        }
        let composed = "pässwörd", decomposed = composed.decomposedStringWithCanonicalMapping
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        XCTAssertEqual(try BackupArchive.read(try write(written, password: composed), password: decomposed, into: nil), written)
        XCTAssertEqual(try BackupArchive.read(try write(written, password: decomposed), password: composed, into: nil), written)
    }

    // MARK: Crafted files

    private struct Entry {
        var name: String
        var offset: UInt64?
        var data: Data
        /// What the header says, when that isn't the truth.
        var size: UInt64?
        var type = UInt8(ascii: "F")
        var extra: ArchiveHeader.Field?
        /// Changes the header's bytes.
        var damage: ((inout Data) -> Void)?

        init(_ name: String, _ data: Data, offset: UInt64? = nil, size: UInt64? = nil) {
            (self.name, self.data, self.offset, self.size) = (name, data, offset, size)
        }
        static func piece(_ path: String, _ offset: UInt64, _ data: Data) -> Entry { Entry("files/" + path, data, offset: offset) }
    }

    /// Writes the entries with AppleArchive alone, so that anything can be put in.
    private func craft(_ entries: [Entry], password: String? = nil, blockSize: Int = 1 << 20) throws -> URL {
        typealias Key = ArchiveHeader.FieldKey
        let url = root.appendingPathComponent("\(UUID()).crafted")
        let file = try XCTUnwrap(ArchiveByteStream.fileStream(path: FilePath(url.path), mode: .writeOnly, options: [.create], permissions: [.ownerReadWrite]))
        let coded: ArchiveByteStream
        if let password {
            let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__scrypt__none, compressionAlgorithm: .lzfse, compressionBlockSize: blockSize)
            try context.setPassword(SHA256.hash(data: Data("vitrine-backup-1\n\(password)".utf8)).map { String(format: "%02x", $0) }.joined())
            coded = try XCTUnwrap(ArchiveByteStream.encryptionStream(writingTo: file, encryptionContext: context))
        } else {
            coded = try XCTUnwrap(ArchiveByteStream.compressionStream(using: .lzfse, writingTo: file, blockSize: blockSize))
        }
        for entry in entries {
            let header = ArchiveHeader()
            header.append(.uint(key: Key("TYP"), value: UInt64(entry.type)))
            header.append(.string(key: Key("PAT"), value: entry.name))
            if let offset = entry.offset { header.append(.uint(key: Key("OFF"), value: offset)) }
            if let extra = entry.extra { header.append(extra) }
            header.append(.blob(key: Key("DAT"), size: entry.size ?? UInt64(entry.data.count)))
            var encoded = header.withAAEncodedData { Data(buffer: $0) }
            entry.damage?(&encoded)
            for bytes in [encoded, entry.data] where !bytes.isEmpty {
                _ = try bytes.withUnsafeBytes { try coded.write(from: $0) }
            }
        }
        try coded.close()
        try file.close()
        return url
    }

    private func json(_ manifest: BackupManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(manifest)
    }

    /// The last entry, computed from the format's description and not with the code under test.
    private func end(_ manifest: Data, _ pieces: [Entry]) -> Entry {
        func number(_ value: UInt64) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var hashed = number(UInt64(manifest.count)) + manifest
        for piece in pieces {
            let path = Data(piece.name.utf8.dropFirst("files/".utf8.count))
            hashed += number(UInt64(path.count)) + path + number(piece.offset ?? 0) + number(UInt64(piece.data.count)) + piece.data
        }
        return Entry("end", number(UInt64(pieces.count)) + Data(SHA256.hash(data: hashed)))
    }

    /// Correct in everything except what the test puts in.
    private func craft(files: [BackupManifest.File], _ pieces: [Entry], password: String? = nil) throws -> URL {
        let data = try json(manifest(files))
        return try craft([Entry("manifest.json", data)] + pieces + [end(data, pieces)], password: password)
    }

    private func assertRefused(_ url: URL, _ message: String, reason: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        assertDamaged(url, reason: reason, message, file: file, line: line)
        // In a folder of its own, so that anything written beside the target is seen.
        let area = try newTarget(), target = area.appendingPathComponent("vm")
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        XCTAssertThrowsError(try BackupArchive.read(url, password: nil, into: target), message, file: file, line: line)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: area.path), ["vm"], message, file: file, line: line)
    }

    func testCraftedFiles() throws {
        let data = random(1000)
        func file(_ path: String, _ size: UInt64 = 5000, _ dataBytes: UInt64? = nil) -> BackupManifest.File {
            .init(path: path, size: size, dataBytes: dataBytes ?? size)
        }
        // The helper itself makes files that are accepted, with and without a password.
        let good = [Entry.piece("a", 0, data), .piece("a", 1000, data), .piece("b", 4000, data)]
        for password in [nil, password] {
            let target = try newTarget()
            try BackupArchive.read(try craft(files: [file("a"), file("b")], good, password: password), password: password, into: target)
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("a")), data + data + Data(count: 3000))
            XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("b")), Data(count: 4000) + data)
        }

        // Paths. "/" and a combining mark are one Character in Swift, but still a separator to the kernel.
        for path in ["../x", "/tmp/vitrine-backup-x", "a/../../x", "..", ".", "", "a//b", "a/", "./a", "~/x", "a\0b",
                     "../\u{301}x", "a/..\u{2F}\u{301}x", "/\u{301}x", String(repeating: "a/", count: 600) + "a"] {
            try assertRefused(try craft(files: [file(path)], [.piece(path, 0, data)]), "path \(path.debugDescription)", reason: "unsafe path")
        }
        for (first, second) in [("a", "a"), ("Disk.img", "disk.img"), ("\u{E9}", "e\u{301}"), ("a", "a/b"), ("A/b", "a")] {
            try assertRefused(try craft(files: [file(first), file(second)], [.piece(first, 0, data)]), "\(first) and \(second)")
        }

        // Pieces.
        let two = [file("a"), file("b")]
        let huge = file("a", 1 << 40)
        for (name, reason, files, pieces) in [
            ("past the end", "invalid place", two, [Entry.piece("a", 4001, data)]),
            ("offset past the end", "invalid place", two, [.piece("a", 5000, data)]),
            ("offset overflow", "invalid place", two, [.piece("a", UInt64.max - 10, data)]),
            ("not listed", "isn't listed", two, [.piece("c", 0, data)]),
            ("other case", "isn't listed", two, [.piece("A", 0, data)]),
            ("other Unicode form", "isn't listed", [file("\u{E9}")], [.piece("e\u{301}", 0, data)]),
            ("traversal not listed", "isn't listed", two, [.piece("../a", 0, data)]),
            ("no files/", "isn't listed", two, [Entry("a", data, offset: 0)]),
            ("no offset", "invalid place", two, [Entry("files/a", data)]),
            ("overlap", "overlapping", two, [.piece("a", 0, data), .piece("a", 999, data)]),
            ("backwards", "overlapping", two, [.piece("a", 2000, data), .piece("a", 0, data)]),
            ("file again", "out of order", two, [.piece("a", 0, data), .piece("b", 0, data), .piece("a", 1000, data)]),
            ("empty piece", "invalid place", two, [.piece("a", 0, Data())]),
            ("over 4 MiB", "invalid place", [huge], [.piece("a", 0, Data(repeating: 7, count: 4 << 20 + 1))]),
            ("more data than listed", "too much data", [file("a", 5000, 1500)], [.piece("a", 0, data), .piece("a", 1000, data)]),
            ("in an empty file", "invalid place", [file("a", 0)], [.piece("a", 0, data)]),
        ] { try assertRefused(try craft(files: files, pieces), name, reason: reason) }

        // Sizes.
        try assertRefused(try craft(files: [file("a", UInt64.max)], []), "size over Int64", reason: "invalid size")
        try assertRefused(try craft(files: (0..<4).map { file("\($0)", UInt64(Int64.max)) }, []), "sum of sizes overflows", reason: "invalid size")
        try assertRefused(try craft(files: [file("a", 5000, 5001)], []), "more data than size", reason: "invalid size")
        try assertRefused(try craft(files: [huge], [Entry("files/a", data, offset: 0, size: 1 << 39)]), "huge piece", reason: "invalid place")

        XCTAssertThrowsError(try BackupArchive.readManifest(try craft(files: [file("a", 64 << 40 + 1)], []), password: nil)) {
            XCTAssertEqual($0 as? BackupError, .diskTooLarge("a", size: 64 << 40 + 1))
        }

        // Entries.
        let json = try json(manifest(two)), last = end(json, good)
        let first = Entry("manifest.json", json)
        var directory = good[0]; directory.type = UInt8(ascii: "D")
        var link = good[0]; link.extra = .string(key: ArchiveHeader.FieldKey("LNK"), value: "/etc/passwd")
        let padded = json + Data(repeating: 0x20, count: 1 << 20)
        var wrongCount = last; wrongCount.data[0] ^= 1
        var wrongDigest = last; wrongDigest.data[39] ^= 1
        func damaged(_ index: Int, _ value: UInt8) -> Entry {
            var entry = good[0]
            entry.damage = { $0[index] = value }
            return entry
        }
        // One statement for each: Swift 6.2 can't type-check them as one list.
        let rest = Array(good.dropFirst())
        func refused(_ name: String, _ entries: [Entry]) throws { try assertRefused(try craft(entries), name) }
        try refused("no end", [first] + good)
        try refused("piece missing", [first] + Array(good.dropLast()) + [last])
        try refused("nothing but a manifest", [first])
        try refused("count", [first] + good + [wrongCount])
        try refused("digest", [first] + good + [wrongDigest])
        try refused("short digest", [first] + good + [Entry("end", last.data.prefix(20))])
        try refused("empty digest", [first] + good + [Entry("end", Data())])
        try refused("end twice", [first] + good + [last, last])
        try refused("piece after end", [first] + good + [last, good[0]])
        try refused("manifest twice", [first, first] + good + [last])
        try refused("not a file", [first, directory] + rest + [last])
        try refused("unknown field", [first, link] + rest + [last])
        // AppleArchive's own reader ends the process at the first of these.
        try refused("field name", [first, damaged(6, 0xD4)] + rest + [last])
        try refused("field type", [first, damaged(9, UInt8(ascii: "8"))] + rest + [last])
        try refused("header size", [first, damaged(5, 0xFF)] + rest + [last])
        try refused("header size 0", [first, damaged(4, 0)] + rest + [last])
        try refused("magic", [first, damaged(0, 0)] + rest + [last])
        try refused("name size", [first, damaged(16, 0xFF)] + rest + [last])
        try refused("name not UTF-8", [first, damaged(17, 0xFF)] + rest + [last])
        try refused("manifest is no JSON", [Entry("manifest.json", data)])
        try refused("manifest is empty", [Entry("manifest.json", Data())])
        try refused("manifest over the limit", [Entry("manifest.json", padded)] + good + [end(padded, good)])
        try refused("manifest says it is huge", [Entry("manifest.json", json, size: 1 << 40)])
        try refused("deep JSON", [Entry("manifest.json", Data(repeating: UInt8(ascii: "["), count: 500_000))])
    }

    /// What decides how much memory macOS takes to open a file is checked first.
    func testCraftedContainers() throws {
        let data = try json(manifest([]))
        let entries = [Entry("manifest.json", data), end(data, [])]
        XCTAssertNoThrow(try BackupArchive.read(try craft(entries), password: nil, into: nil))
        XCTAssertNoThrow(try BackupArchive.read(try craft(entries, password: password), password: password, into: nil))
        assertDamaged(try craft(entries, blockSize: 64 << 20))
        assertDamaged(try craft(entries, password: password, blockSize: 64 << 20), password: password)

        let url = try craft(entries, password: password)
        for (index, value) in [(4, 1), (7, 3), (8, 1), (11, 0x7f)] as [(Int, UInt8)] { // profile, scrypt cost, size of the public data
            var bytes = try Data(contentsOf: url)
            bytes[index] = value
            let changed = root.appendingPathComponent("container-\(index)")
            try bytes.write(to: changed)
            XCTAssertThrowsError(try BackupArchive.read(changed, password: password, into: nil), "byte \(index)") {
                XCTAssertEqual($0 as? BackupError, .notABackup)
            }
        }
    }

    func testNewerVersion() throws {
        var newer = manifest([])
        newer.version = 2
        let data = try json(newer)
        // Even when nothing else in it is known.
        for data in [data, Data(#"{"version": 2, "volumes": []}"#.utf8)] {
            let url = try craft([Entry("manifest.json", data), end(data, [])])
            XCTAssertThrowsError(try BackupArchive.readManifest(url, password: nil)) { XCTAssertEqual($0 as? BackupError, .newerVersion(2)) }
            XCTAssertThrowsError(try BackupArchive.read(url, password: nil, into: nil)) { XCTAssertEqual($0 as? BackupError, .newerVersion(2)) }
        }
        newer.version = 0
        assertDamaged(try craft([Entry("manifest.json", try json(newer))]))
        XCTAssertThrowsError(try write(newer))
    }

    // MARK: Restoring into a folder

    func testNeverWritesThroughWhatIsThere() throws {
        try put("tpm/state", Data("new".utf8))
        let url = try write(try manifest("tpm/state"))
        let outside = try newTarget()

        let linkedFolder = try newTarget()
        try fm.createSymbolicLink(at: linkedFolder.appendingPathComponent("tpm"), withDestinationURL: outside)
        XCTAssertThrowsError(try BackupArchive.read(url, password: nil, into: linkedFolder))

        let linkedFile = try newTarget()
        try fm.createDirectory(at: linkedFile.appendingPathComponent("tpm"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkedFile.appendingPathComponent("tpm/state"), withDestinationURL: outside.appendingPathComponent("state"))
        XCTAssertThrowsError(try BackupArchive.read(url, password: nil, into: linkedFile)) { XCTAssertEqual($0 as? BackupError, .exists("tpm/state")) }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])

        let existing = try newTarget()
        try fm.createDirectory(at: existing.appendingPathComponent("tpm"), withIntermediateDirectories: true)
        try Data("old".utf8).write(to: existing.appendingPathComponent("tpm/state"))
        XCTAssertThrowsError(try BackupArchive.read(url, password: nil, into: existing)) { XCTAssertEqual($0 as? BackupError, .exists("tpm/state")) }
        XCTAssertEqual(try Data(contentsOf: existing.appendingPathComponent("tpm/state")), Data("old".utf8))
    }

    // MARK: Failures while writing

    func testSourceThatChangesOrCannotBeRead() throws {
        try put("disk.img", random(10 << 20))
        let disk = source.appendingPathComponent("disk.img")
        let written = try manifest("disk.img")
        XCTAssertThrowsError(try write(written, beforePiece: { truncate(disk.path, 5 << 20) }), "shrinks")
        assertUnfinishedIsRefused()
        XCTAssertThrowsError(try write(written), "shorter from the start")
        // Shrinks to where only a hole was left to read.
        try putSparse("sparse.img", size: 64 << 20, [0: random(4096)])
        let sparse = try manifest("sparse.img")
        XCTAssertThrowsError(try write(sparse, beforePiece: { truncate(self.source.appendingPathComponent("sparse.img").path, 1 << 20) }), "shrinks in a hole")
        assertUnfinishedIsRefused()

        let current = try manifest("disk.img")
        chmod(disk.path, 0)
        XCTAssertThrowsError(try write(current), "unreadable")
        chmod(disk.path, 0o600)
        XCTAssertNoThrow(try write(current))

        try fm.createSymbolicLink(at: source.appendingPathComponent("link.img"), withDestinationURL: disk)
        XCTAssertThrowsError(try manifest("link.img"), "symlink")
        XCTAssertThrowsError(try manifest("missing.img"), "missing")
        XCTAssertThrowsError(try manifest("../source/disk.img"), "unsafe path")
        var twice = current
        twice.files.append(twice.files[0])
        XCTAssertThrowsError(try write(twice), "listed twice")
    }

    func testSourceThatGrows() throws {
        func assertChanged(_ manifest: BackupManifest, _ message: String, beforePiece: () throws -> Void = {}) {
            XCTAssertThrowsError(try write(manifest, beforePiece: beforePiece), message) {
                guard case VitrineError.io(let reason) = $0, reason.contains("changed") else { return XCTFail("\(message): \($0)") }
            }
            assertUnfinishedIsRefused()
        }
        // Smaller gaps wouldn't be holes on APFS.
        try putSparse("disk.img", size: 64 << 20, [0: random(65536)])
        let disk = source.appendingPathComponent("disk.img")
        let written = try manifest("disk.img")
        assertChanged(written, "while it is written", beforePiece: { truncate(disk.path, 65 << 20) })
        assertChanged(written, "before it is written")

        // The same size, but more data than the manifest says.
        truncate(disk.path, 64 << 20)
        XCTAssertNoThrow(try write(written))
        let handle = try FileHandle(forWritingTo: disk)
        try handle.seek(toOffset: 32 << 20)
        try handle.write(contentsOf: random(65536))
        try handle.close()
        assertChanged(written, "more data")
    }

    func testWritesOnlyToAnEmptyFile() throws {
        try put("config.json", Data("{}".utf8))
        let url = root.appendingPathComponent("existing")
        try Data("x".utf8).write(to: url)
        let fd = open(url.path, O_RDWR)
        defer { close(fd) }
        XCTAssertThrowsError(try BackupArchive.write(manifest: try manifest("config.json"), root: source, to: fd, password: nil))
        XCTAssertEqual(try Data(contentsOf: url), Data("x".utf8))
    }

    /// Little data is written only when the streams are closed.
    func testWriteErrorReachesTheCaller() throws {
        try put("config.json", Data("{}".utf8))
        let small = try manifest("config.json")
        for password in [nil, password] {
            XCTAssertThrowsError(try write(small, password: password, flags: O_RDONLY)) {
                XCTAssertEqual(($0 as? POSIXError)?.code, .EBADF, "\($0)")
            }
        }
    }

    func testCancel() throws {
        try put("disk.img", random(20 << 20))
        let written = try manifest("disk.img")
        for password in [nil, password] {
            let export = BackupCancellation()
            var last: UInt64 = 0
            XCTAssertThrowsError(try write(written, password: password, cancellation: export, progress: { last = $0; export.cancel() })) {
                XCTAssertEqual($0 as? VitrineError, .cancelled)
            }
            XCTAssertEqual(last, 4 << 20)
            assertUnfinishedIsRefused(password: password)

            let url = try write(written, password: password)
            for target in [nil, try newTarget()] {
                let restore = BackupCancellation()
                last = 0
                XCTAssertThrowsError(try BackupArchive.read(url, password: password, into: target, cancellation: restore,
                                                            progress: { last = $0; restore.cancel() })) {
                    XCTAssertEqual($0 as? VitrineError, .cancelled)
                }
                XCTAssertEqual(last, 4 << 20)
            }
            // An error from the caller's own check (free space) arrives unchanged.
            XCTAssertThrowsError(try write(written, password: password, beforePiece: { throw BackupError.noSpace(needed: 5) })) {
                XCTAssertEqual($0 as? BackupError, .noSpace(needed: 5))
            }
            assertUnfinishedIsRefused(password: password)
            XCTAssertThrowsError(try BackupArchive.read(url, password: password, into: try newTarget(), beforePiece: { throw BackupError.noSpace(needed: 5) })) {
                XCTAssertEqual($0 as? BackupError, .noSpace(needed: 5))
            }
        }
    }
}
