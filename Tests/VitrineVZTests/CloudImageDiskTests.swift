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

    private static let cluster = 65536
    /// What one second-level table describes.
    private static let span: UInt64 = 512 << 20

    /// Version 2, clusters of 64 KB. `tables` second-level tables, each with `stored` clusters from its
    /// start; the first cluster of the disk is 0xAB, the others are zeros and take no space in the file.
    private func qcow2(tables: Int = 1, stored: Int = 1) throws -> URL {
        func bigEndian<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
        let cluster = Self.cluster
        let size: UInt64 = UInt64(tables) * Self.span
        var header = Data([0x51, 0x46, 0x49, 0xFB])
        header += bigEndian(UInt32(2)) // version
        header += bigEndian(UInt64(0)) // backing file
        header += bigEndian(UInt32(0))
        header += bigEndian(UInt32(16)) // cluster bits
        header += bigEndian(size)
        header += bigEndian(UInt32(0)) // encryption
        header += bigEndian(UInt32(tables)) // first-level entries
        header += bigEndian(UInt64(cluster))
        header += Data(count: 24) // reference counts and snapshots, which aren't read

        let copied: UInt64 = 1 << 63
        func entry(_ index: Int) -> Data {
            let offset = UInt64(index * cluster)
            return bigEndian(offset | copied)
        }
        // In the file: header, first-level table, second-level tables, data.
        let url = dir.appendingPathComponent("image.img")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: header))
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        let firstTable = 2
        let firstData: Int = firstTable + tables
        var l1 = Data()
        for table in 0..<tables {
            l1 += entry(firstTable + table)
            var l2 = Data()
            let data: Int = firstData + table * stored
            for index in 0..<stored { l2 += entry(data + index) }
            try file.seek(toOffset: UInt64((firstTable + table) * cluster))
            try file.write(contentsOf: l2)
        }
        try file.seek(toOffset: UInt64(cluster))
        try file.write(contentsOf: l1)
        try file.seek(toOffset: UInt64(firstData * cluster))
        try file.write(contentsOf: Data(repeating: 0xAB, count: cluster))
        let clusters: Int = firstData + tables * stored
        try file.truncate(atOffset: UInt64(clusters * cluster))
        return url
    }

    func testConvertsQcow2WhateverItsName() async throws {
        let disk = dir.appendingPathComponent("disk.img")
        let image = try qcow2()
        try await CloudImageInstaller.extractDisk(archive: image, member: nil, to: disk)
        XCTAssertEqual(DiskImage.virtualSize(of: disk), Self.span)
        let handle = try FileHandle(forReadingFrom: disk)
        defer { try? handle.close() }
        let start: Data? = try handle.read(upToCount: Self.cluster)
        XCTAssertEqual(start, Data(repeating: 0xAB, count: Self.cluster))
    }

    func testClonesARawImage() async throws {
        let image = dir.appendingPathComponent("raw.img")
        let disk = dir.appendingPathComponent("disk.img")
        try Data("raw".utf8).write(to: image)
        try await CloudImageInstaller.extractDisk(archive: image, member: nil, to: disk)
        XCTAssertEqual(try Data(contentsOf: disk), Data("raw".utf8))
    }

    func testSaysHowMuchSpaceIsNeeded() async throws {
        let disk = dir.appendingPathComponent("disk.img")
        let image = try qcow2()
        let free: UInt64 = 100 << 20
        do {
            try await CloudImageInstaller.extractDisk(archive: image, member: nil, to: disk, freeSpace: { _ in free })
            XCTFail("converted without enough space")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(formatBytes(Self.span)), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains(formatBytes(free)), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.path))
    }

    /// 32 GB, all of it stored, though the file is nearly empty: long enough to be caught in the middle.
    func testCancellingInTheMiddleStopsTheConversion() async throws {
        let image = try qcow2(tables: 64, stored: 8192)
        let disk = dir.appendingPathComponent("disk.img")
        let task = Task { try await CloudImageInstaller.extractDisk(archive: image, member: nil, to: disk, freeSpace: { _ in nil }) }
        let limit = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: disk.path), Date() < limit { await Task.yield() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: disk.path), "the conversion has begun")
        task.cancel()
        do {
            try await task.value
            XCTFail("converted although it was cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: disk.path))
    }

    func testCancelledBeforeTheConversion() async throws {
        let image = try qcow2()
        let disk = dir.appendingPathComponent("disk.img")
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
