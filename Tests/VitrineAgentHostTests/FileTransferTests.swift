import XCTest
@testable import VitrineAgentProtocol

/// Builds ustar archives for tests (enough of the format for hostile entries).
enum TarFixture {
    struct Entry { var name: String; var type: Character; var body = Data(); var link = "" }

    static func field(_ s: String, _ n: Int) -> Data {
        var d = Data(s.utf8.prefix(n)); d.append(Data(count: n - d.count)); return d
    }
    static func octal(_ v: Int, _ n: Int) -> Data {
        field(String(String(v, radix: 8).suffix(n - 1)).leftPad(n - 1), n)
    }

    static func archive(_ entries: [Entry]) -> Data {
        var out = Data()
        for e in entries {
            var h = Data()
            h += field(e.name, 100) + octal(0o644, 8) + octal(0, 8) + octal(0, 8)
            h += octal(e.type == "0" || e.type == "x" ? e.body.count : 0, 12) + octal(0, 12)
            h += Data(repeating: 0x20, count: 8) // checksum placeholder
            h += Data([UInt8(e.type.asciiValue!)]) + field(e.link, 100)
            h += field("ustar", 6) + field("00", 2)
            h += Data(count: 512 - h.count)
            let sum = h.reduce(0) { $0 + Int($1) }
            h.replaceSubrange(148..<156, with: field(String(String(sum, radix: 8)).leftPad(6), 7) + Data([0x20]))
            out += h + e.body
            if e.body.count % 512 != 0 { out += Data(count: 512 - e.body.count % 512) }
        }
        return out + Data(count: 1024)
    }
}

extension String {
    func leftPad(_ n: Int) -> String { String(repeating: "0", count: max(0, n - count)) + self }
}

final class FileTransferTests: XCTestCase {
    var tmp: URL!
    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ft-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    func testTarExtractorRejects() throws {
        let cases: [String: [TarFixture.Entry]] = [
            "absolute": [.init(name: "/tmp/evil", type: "0", body: Data("x".utf8))],
            "dotdot": [.init(name: "d/../../evil", type: "0", body: Data("x".utf8))],
            "through symlink": [.init(name: "l", type: "2", link: "."), .init(name: "l/f", type: "0", body: Data("x".utf8))],
            "device": [.init(name: "dev", type: "3")],
            "duplicate": [.init(name: "f", type: "0", body: Data("1".utf8)), .init(name: "f", type: "0", body: Data("2".utf8))],
        ]
        for (name, entries) in cases {
            let parent = tmp.appendingPathComponent(UUID().uuidString)
            let dir = parent.appendingPathComponent("in")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tarFile = parent.appendingPathComponent("a.tar")
            try TarFixture.archive(entries).write(to: tarFile)
            XCTAssertThrowsError(try TarExtractor.extract(tarFile, into: dir), name)
            XCTAssertFalse(FileManager.default.fileExists(atPath: parent.appendingPathComponent("evil").path), name)
        }
    }

    /// A guest can send any size field: one that overflows must be refused, not crash the owner.
    func testTarExtractorRejectsHugeSizes() throws {
        var base256 = TarFixture.archive([.init(name: "f", type: "0", body: Data("x".utf8))])
        base256.replaceSubrange(124..<136, with: [0x80, 0, 0, 0] + [UInt8](repeating: 0xFF, count: 8))
        base256[128] = 0x7F
        let record = { (v: String) -> String in let body = " size=\(v)\n"; return "\(body.utf8.count + 2)\(body)" }
        for (name, archive) in [
            ("base-256", base256),
            ("pax max", TarFixture.archive([.init(name: "P", type: "x", body: Data(record("9223372036854775807").utf8)),
                                            .init(name: "f", type: "0", body: Data("x".utf8))])),
            ("pax huge", TarFixture.archive([.init(name: "P", type: "x", body: Data(record("99999999999999999999999").utf8)),
                                             .init(name: "f", type: "0", body: Data("x".utf8))])),
        ] {
            let dir = tmp.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let tarFile = tmp.appendingPathComponent("\(UUID().uuidString).tar")
            try archive.write(to: tarFile)
            XCTAssertThrowsError(try TarExtractor.extract(tarFile, into: dir), name)
        }
    }

    /// Links pointing outside the folder are left out and reported; the rest is extracted.
    func testTarExtractorSkipsEscapingLinks() throws {
        let tarFile = tmp.appendingPathComponent("s.tar"), dir = tmp.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try TarFixture.archive([
            .init(name: "d/", type: "5"), .init(name: "d/f", type: "0", body: Data("x".utf8)),
            .init(name: "d/abs", type: "2", link: "/usr/bin/python3"), .init(name: "d/up", type: "2", link: "../../outside"),
            .init(name: "d/ok", type: "2", link: "f"),
        ]).write(to: tarFile)
        XCTAssertEqual(try TarExtractor.extract(tarFile, into: dir), ["d/abs", "d/up"])
        let fm = FileManager.default
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("d/abs").path))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: dir.appendingPathComponent("d/up").path))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("d/ok"), encoding: .utf8), "x")
    }

    /// A folder received onto an existing folder merges into it, like scp.
    func testReceiverMergesFolder() throws {
        let fm = FileManager.default
        let dst = tmp.appendingPathComponent("d")
        try fm.createDirectory(at: dst.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: dst.appendingPathComponent("keep.txt"))
        try Data("old".utf8).write(to: dst.appendingPathComponent("a.txt"))
        let src = tmp.appendingPathComponent("src/d")
        try fm.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("new".utf8).write(to: src.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: src.appendingPathComponent("sub/b.txt"))
        try transfer(src, to: dst)
        for (f, want) in ["keep.txt": "keep", "a.txt": "new", "sub/b.txt": "b"] {
            XCTAssertEqual(try String(contentsOf: dst.appendingPathComponent(f), encoding: .utf8), want, f)
        }
        XCTAssertEqual(partials(tmp), [])
        // A file where the copy has a folder, or a folder through an existing link, fails.
        let outside = tmp.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: dst.appendingPathComponent("l"), withDestinationURL: outside)
        try fm.createDirectory(at: src.appendingPathComponent("l"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: src.appendingPathComponent("l/evil"))
        XCTAssertThrowsError(try transfer(src, to: dst))
        XCTAssertFalse(fm.fileExists(atPath: outside.appendingPathComponent("evil").path))
        XCTAssertEqual(partials(tmp), [])
    }

    func testTarExtractorWritesTree() throws {
        let tarFile = tmp.appendingPathComponent("a.tar"), dir = tmp.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try TarFixture.archive([
            .init(name: "top/", type: "5"), .init(name: "top/a.txt", type: "0", body: Data("hello".utf8)),
            .init(name: "top/empty/", type: "5"), .init(name: "top/link", type: "2", link: "a.txt"),
        ]).write(to: tarFile)
        try TarExtractor.extract(tarFile, into: dir)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("top/link"), encoding: .utf8), "hello")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("top/empty").path, isDirectory: &isDir) && isDir.boolValue)
    }

    /// Go's archive/tar (the Linux and Windows agents) writes a pax header for long or non-ASCII names.
    /// Lengths that end before the record's own key, or that overflow: the record is ignored, not a crash.
    func testTarExtractorSurvivesMalformedPaxLengths() throws {
        for (i, body) in ["1 path=x\n", "2 path=x\n", "3  \n", "\(Int.max) path=x\n", "9 a=b\n\(Int.max) path=x\n"].enumerated() {
            let tarFile = tmp.appendingPathComponent("m\(i).tar"), dir = tmp.appendingPathComponent("m\(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try TarFixture.archive([
                .init(name: "PaxHeaders/x", type: "x", body: Data(body.utf8)),
                .init(name: "ok.txt", type: "0", body: Data("A".utf8)),
            ]).write(to: tarFile)
            _ = try? TarExtractor.extract(tarFile, into: dir)
            XCTAssertNil(TarExtractor.pax(Data(body.utf8))["path"], body)
        }
        XCTAssertEqual(TarExtractor.pax(Data("6 a=b\n".utf8)), ["a": "b"])
    }

    func testTarExtractorReadsPaxPath() throws {
        let long = "下載 " + String(repeating: "長", count: 60) + ".txt"
        let record = { (k: String, v: String) -> String in
            let body = " \(k)=\(v)\n"
            var n = body.utf8.count + 1
            while String(n).count + body.utf8.count != n { n = String(n).count + body.utf8.count }
            return "\(n)\(body)"
        }
        let pax = Data(record("path", "top/" + long).utf8)
        let tarFile = tmp.appendingPathComponent("p.tar"), dir = tmp.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try TarFixture.archive([
            .init(name: "top/", type: "5"),
            .init(name: "PaxHeaders/x", type: "x", body: pax),
            .init(name: "top/short-name", type: "0", body: Data("A".utf8)),
        ]).write(to: tarFile)
        try TarExtractor.extract(tarFile, into: dir)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("top").appendingPathComponent(long), encoding: .utf8), "A")
    }

    /// Sends `item` through a FileSender into a FileReceiver placed at `destination`.
    func transfer(_ item: URL, to destination: URL) throws {
        let sender = try FileSender(item: item, id: 1)
        defer { sender.close() }
        let h = sender.header
        let receiver = try FileReceiver(id: 1, kind: h.kind, size: h.size, mode: h.mode, destination: destination)
        var expected: UInt32 = 0
        while let chunk = try sender.nextChunk() {
            XCTAssertEqual(chunk.seq, expected); expected += 1
            XCTAssertLessThanOrEqual(chunk.data.count, FileChunk.maxData)
            let done = try receiver.write(chunk)
            XCTAssertEqual(done, chunk.last)
            if chunk.last { break }
        }
    }

    func partials(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(".vitrine-partial") }
    }

    func testFolderRoundTripThroughTar() throws {
        let src = tmp.appendingPathComponent("tree"), fm = FileManager.default
        try fm.createDirectory(at: src.appendingPathComponent("sub/empty"), withIntermediateDirectories: true)
        try Data("A".utf8).write(to: src.appendingPathComponent("sub/下載 a.txt"))
        try fm.createSymbolicLink(atPath: src.appendingPathComponent("link").path, withDestinationPath: "sub/下載 a.txt")
        let out = tmp.appendingPathComponent("out")
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let sender = try FileSender(item: src, id: 1)
        XCTAssertEqual(sender.header.kind, .tar); XCTAssertEqual(sender.header.size, -1); XCTAssertEqual(sender.header.name, "tree")
        sender.close()
        try transfer(src, to: out.appendingPathComponent("copy"))
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("copy/link"), encoding: .utf8), "A")
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: out.appendingPathComponent("copy/sub/empty").path, isDirectory: &isDir) && isDir.boolValue)
        XCTAssertFalse(fm.fileExists(atPath: out.appendingPathComponent("copy/._link").path), "no AppleDouble files")
        XCTAssertEqual(partials(out), [])
    }

    func testReceiverAtomicOverwrite() throws {
        let target = tmp.appendingPathComponent("f.txt")
        try Data("old".utf8).write(to: target)
        let r = try FileReceiver(id: 1, kind: .file, size: 3, mode: nil, destination: target)
        XCTAssertFalse(try r.write(FileChunk(id: 1, seq: 0, last: false, data: Data("ne".utf8))))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "old")
        XCTAssertTrue(try r.write(FileChunk(id: 1, seq: 1, last: true, data: Data("w".utf8))))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "new")
        XCTAssertEqual(partials(tmp), [])
    }

    func testReceiverRejectsOutOfOrderAndCleansUp() throws {
        let r = try FileReceiver(id: 1, kind: .file, size: -1, mode: nil, destination: tmp.appendingPathComponent("f"))
        XCTAssertThrowsError(try r.write(FileChunk(id: 1, seq: 1, last: false, data: Data("x".utf8))))
        r.abort()
        XCTAssertEqual(partials(tmp), [])
    }

    func testPushPullBoundarySizes() throws {
        for size in [0, FileChunk.maxData, FileChunk.maxData + 1] {
            let src = tmp.appendingPathComponent("src-\(size).bin")
            let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            try data.write(to: src)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: src.path)
            let dst = tmp.appendingPathComponent("dst-\(size).bin")
            try transfer(src, to: dst)
            XCTAssertEqual(try Data(contentsOf: dst), data, "size \(size)")
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: dst.path)[.posixPermissions] as? Int), 0o600)
        }
    }

    func testDestinationSemantics() throws {
        XCTAssertEqual(try FileDestination.resolve(tmp, name: "f"), tmp.appendingPathComponent("f"))
        XCTAssertEqual(try FileDestination.resolve(tmp.appendingPathComponent("new"), name: "f"), tmp.appendingPathComponent("new"))
        XCTAssertThrowsError(try FileDestination.resolve(tmp.appendingPathComponent("missing/x"), name: "f"))
        for bad in ["", ".", "..", "a/b"] { XCTAssertThrowsError(try FileDestination.resolve(tmp, name: bad), bad) }
    }
}
