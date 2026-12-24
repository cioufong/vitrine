import XCTest
@testable import VitrineCore

final class DiskImageRawTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-raw-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func file(_ name: String, size: UInt64, _ parts: [UInt64: Data]) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try DiskImage.createRaw(at: url, sizeBytes: size)
        let h = try FileHandle(forWritingTo: url)
        for (offset, data) in parts { try h.seek(toOffset: offset); try h.write(contentsOf: data) }
        try h.close()
        return url
    }

    /// Data at the very start, across blocks, a lone byte at the end of a block, and an end that isn't on a block.
    func testCopiesEverythingAndLeavesHolesForZeros() throws {
        let size: UInt64 = (40 << 20) + 512
        let source = try file("a", size: size, [0: Data([1]), (5 << 20) - 3: Data(repeating: 7, count: 10),
                                                (20 << 20) + 65535: Data([9]), size - 1: Data([3])])
        let copy = folder.appendingPathComponent("b")
        var last = 0.0
        try DiskImage.copySparse(from: source.path, size: size, to: copy) { XCTAssertGreaterThan($0, last); last = $0 }
        XCTAssertEqual(last, 1)
        XCTAssertEqual(try Data(contentsOf: copy), try Data(contentsOf: source))
        XCTAssertLessThan(DiskImage.allocatedSize(of: copy), 1 << 20)
    }

    func testAShortSourceAndAnExistingDestinationFail() throws {
        let source = try file("a", size: 1 << 20, [:]), copy = folder.appendingPathComponent("b")
        XCTAssertThrowsError(try DiskImage.copySparse(from: source.path, size: 2 << 20, to: copy))
        XCTAssertThrowsError(try DiskImage.copySparse(from: source.path, size: 1 << 20, to: copy)) // there from the first
    }

    func testFindsTheWholeDisk() {
        XCTAssertEqual(DiskImage.wholeDisk(in: "/dev/disk12 \tGUID_partition_scheme\t\n/dev/disk12s1\tLinux\n"), "/dev/disk12")
        XCTAssertEqual(DiskImage.wholeDisk(in: "/dev/disk5s2 x\n/dev/disk5\n"), "/dev/disk5")
        XCTAssertNil(DiskImage.wholeDisk(in: "error: /dev/disk"))
    }

    func testCopiesAnASIFImage() throws {
        let image = folder.appendingPathComponent("disk.asif"), copy = folder.appendingPathComponent("copy")
        guard try DiskImage.create(at: image, sizeBytes: 64 << 20, format: .asif) == .asif else { throw XCTSkip("needs macOS 26") }
        try DiskImage.copyASIFToRaw(image, to: copy)
        XCTAssertEqual(DiskImage.format(of: copy), .raw)
        XCTAssertEqual(DiskImage.virtualSize(of: copy), 64 << 20)
        XCTAssertTrue(DiskImage.isBlank(copy))
    }
}
