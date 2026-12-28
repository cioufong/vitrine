import XCTest
@testable import VitrineCore

final class BuildLayoutTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-layout-\(UUID().uuidString)")
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    private func makeFile(_ path: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: url)
        return url
    }

    /// Homebrew runs vitrinectl through a link in its own `bin`, whose directory is then `Bundle.main`.
    func testLinkToTheAppsBinaryFindsTheAppsResources() throws {
        let binary = try makeFile("Vitrine.app/Contents/MacOS/vitrinectl")
        let bin = root.appendingPathComponent("homebrew/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let link = bin.appendingPathComponent("vitrinectl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: binary)

        let roots = BuildLayout.distRoots(executable: link, resources: bin).map(\.path)
        XCTAssertTrue(roots.contains(root.appendingPathComponent("Vitrine.app/Contents/Resources").path), "\(roots)")
        XCTAssertFalse(roots.contains(bin.appendingPathComponent("dist").path), "\(roots)")
    }

    func testDevelopmentBinaryFindsTheCheckoutsDist() throws {
        let binary = try makeFile("repo/.build/out/Products/Debug/vitrinectl")
        let roots = BuildLayout.distRoots(executable: binary, resources: nil).map(\.path)
        XCTAssertTrue(roots.contains(root.appendingPathComponent("repo/dist").path), "\(roots)")
        XCTAssertFalse(roots.contains { $0.hasSuffix("/Contents/Resources") }, "\(roots)")
    }
}
