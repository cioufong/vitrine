import XCTest
@testable import VitrineVZ
@testable import VitrineCore

/// The cached image, the published list and the download are stand-ins; hashing and deleting are real.
final class VerifiedDownloadTests: XCTestCase {
    private let distro = CloudImageInstaller.ubuntu2604
    private var publisher: Publisher!

    override func setUpWithError() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("verified-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        publisher = Publisher(folder.appendingPathComponent("image.img"))
    }

    private func fetch() async throws -> URL {
        let publisher = self.publisher!
        return try await CloudImageInstaller.verifiedDownload(
            distro, list: { try publisher.digest(for: $0) }, download: { _, _ in try publisher.download() }, progress: { _ in })
    }

    func testGoodCachedImageIsNotDownloaded() async throws {
        try publisher.cache("new")
        publisher.listed = ["new"]
        let file = try await fetch()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new")
        XCTAssertEqual(publisher.downloads, 0)
        XCTAssertEqual(publisher.lists, 1)
    }

    func testStaleCachedImageIsReplaced() async throws {
        try publisher.cache("old")
        publisher.listed = ["new"]
        publisher.offered = ["new"]
        let file = try await fetch()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new")
        XCTAssertEqual(publisher.downloads, 1)
    }

    func testFreshImageThatDoesNotMatchIsDeletedAndRefused() async throws {
        publisher.listed = ["new"]
        publisher.offered = ["damaged"]
        do {
            _ = try await fetch()
            XCTFail("a damaged image was accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("does not match its published"), error.localizedDescription)
        }
        XCTAssertEqual(publisher.downloads, 2, "one more try, not endless ones")
        XCTAssertFalse(FileManager.default.fileExists(atPath: publisher.image.path))
    }

    /// "latest" moved on while the first copy was checked.
    func testTheListIsFetchedAgainForTheSecondAttempt() async throws {
        try publisher.cache("old")
        publisher.listed = ["new", "newer"]
        publisher.offered = ["newer"]
        let file = try await fetch()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "newer")
        XCTAssertEqual(publisher.lists, 2)
    }

    /// Another process found the same stale image and deleted it first.
    func testStaleImageDeletedByAnotherProcess() async throws {
        try publisher.cache("old")
        publisher.listed = ["new"]
        publisher.offered = ["new"]
        publisher.deletedBeforeItIsRead = true
        let file = try await fetch()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "new")
        XCTAssertEqual(publisher.downloads, 1)
    }

    /// The same, while this process was reading it.
    func testDeletingAnImageThatIsGoneIsNoError() throws {
        XCTAssertNoThrow(try CloudImageInstaller.deleteImage(publisher.image))
        try publisher.cache("old")
        try CloudImageInstaller.deleteImage(publisher.image)
        XCTAssertFalse(FileManager.default.fileExists(atPath: publisher.image.path))
    }
}

/// Used by one task at a time.
private final class Publisher: @unchecked Sendable {
    let image: URL
    /// What each fetch of the list and each download is about; the last one stays.
    var listed: [String] = []
    var offered: [String] = []
    var deletedBeforeItIsRead = false
    private(set) var lists = 0
    private(set) var downloads = 0

    init(_ image: URL) { self.image = image }

    func cache(_ content: String) throws { try Data(content.utf8).write(to: image) }

    func digest(for distro: CloudImageInstaller.Distro) throws -> String {
        lists += 1
        let content = image.appendingPathExtension("listed")
        try Data(listed[min(lists, listed.count) - 1].utf8).write(to: content)
        return try CloudImageInstaller.digest(of: content, distro.checksum)
    }

    /// Like the real one: what is in the cache already is not downloaded.
    func download() throws -> URL {
        if !FileManager.default.fileExists(atPath: image.path) {
            downloads += 1
            try cache(offered[min(downloads, offered.count) - 1])
        }
        if deletedBeforeItIsRead {
            deletedBeforeItIsRead = false
            try FileManager.default.removeItem(at: image)
        }
        return image
    }
}
