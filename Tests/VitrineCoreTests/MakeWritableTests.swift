import XCTest
@testable import VitrineCore

/// Removing a VM adds write permission inside it first; that must never reach what its symlinks point to.
final class MakeWritableTests: XCTestCase {
    func testSymlinkTargetsKeepTheirPermissions() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("writable-\(UUID().uuidString)")
        try fm.createDirectory(at: root.appendingPathComponent("vm/dir"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside"), inside = root.appendingPathComponent("vm/dir/file")
        for f in [outside, inside] {
            try Data("x".utf8).write(to: f)
            try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: f.path)
        }
        let link = root.appendingPathComponent("vm/link")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertEqual(lchmod(link.path, 0o555), 0) // a link can itself lack the write bit
        func mode(_ u: URL) throws -> Int? { (try fm.attributesOfItem(atPath: u.path)[.posixPermissions] as? NSNumber)?.intValue }

        fm.makeWritable(root.appendingPathComponent("vm"))
        fm.makeWritable(link)

        XCTAssertEqual(try mode(outside), 0o444)
        XCTAssertEqual(try mode(inside), 0o644)
    }
}
