import XCTest
@testable import VitrineVZ
@testable import VitrineCore

/// How a downloaded image becomes the VM's disk.
final class CloudImageDiskTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-cloud-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Version 2, clusters of 64 KB, 512 MB, with one stored cluster of 0xAB at the start of the disk.
    private func qcow2() throws -> URL {
        func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let cluster = 65536
        var header = Data([0x51, 0x46, 0x49, 0xFB])
        header += bigEndian(UInt32(2)) // version
        header += bigEndian(UInt64(0)) // backing file
        header += bigEndian(UInt32(0))
        header += bigEndian(UInt32(16)) // cluster bits
        header += bigEndian(UInt64(512 << 20))
        header += bigEndian(UInt32(0)) // encryption
        header += bigEndian(UInt32(1)) // first-level entries
        header += bigEndian(UInt64(cluster))
        header += Data(count: 24) // reference counts and snapshots, which aren't read
        let copied: UInt64 = 1 << 63
        var file = header + Data(count: cluster - header.count)
        for next in [2, 3] {
            let entry = bigEndian(UInt64(next * cluster) | copied)
            file += entry + Data(count: cluster - entry.count)
        }
        file += Data(repeating: 0xAB, count: cluster)
        let url = dir.appendingPathComponent("image.img")
        try file.write(to: url)
        return url
    }

    func testConvertsQcow2WhateverItsName() async throws {
        let disk = dir.appendingPathComponent("disk.img")
        try await CloudImageInstaller.extractDisk(archive: qcow2(), member: nil, to: disk)
        XCTAssertEqual(DiskImage.virtualSize(of: disk), 512 << 20)
        let handle = try FileHandle(forReadingFrom: disk)
        defer { try? handle.close() }
        XCTAssertEqual(try handle.read(upToCount: 65536), Data(repeating: 0xAB, count: 65536))
    }

    func testClonesARawImage() async throws {
        let image = dir.appendingPathComponent("raw.img"), disk = dir.appendingPathComponent("disk.img")
        try Data("raw".utf8).write(to: image)
        try await CloudImageInstaller.extractDisk(archive: image, member: nil, to: disk)
        XCTAssertEqual(try Data(contentsOf: disk), Data("raw".utf8))
    }

    func testSaysHowMuchSpaceIsNeeded() async throws {
        let disk = dir.appendingPathComponent("disk.img")
        do {
            try await CloudImageInstaller.extractDisk(archive: qcow2(), member: nil, to: disk, freeSpace: { _ in 100 << 20 })
            XCTFail("converted without enough space")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(formatBytes(512 << 20)), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains(formatBytes(100 << 20)), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.path))
    }

    func testCancellingStopsTheConversion() async throws {
        let image = try qcow2(), disk = dir.appendingPathComponent("disk.img")
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            try await CloudImageInstaller.extractDisk(archive: image, member: nil, to: disk)
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("converted although it was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.path))
    }
}
