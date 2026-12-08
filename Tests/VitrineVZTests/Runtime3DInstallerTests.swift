import XCTest
import CryptoKit
@testable import VitrineVZ
import VitrineCore
import VitrineQEMU

final class Runtime3DInstallerTests: XCTestCase {
    private var tmp: URL!
    private let noEnv: [String: String] = [:]

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rt3d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    /// A tiny archive laid out like the real one (`bin/…` at the root).
    private func makeArchive() throws -> (url: URL, sha: String) {
        let stage = tmp.appendingPathComponent("stage")
        try FileManager.default.createDirectory(at: stage.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let q = stage.appendingPathComponent("bin/qemu-system-aarch64")
        try Data("#!/bin/sh\n".utf8).write(to: q)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: q.path)
        let archive = tmp.appendingPathComponent("rt.tar.gz")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-czf", archive.path, "-C", stage.path, "bin"]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let sha = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        return (archive, sha)
    }

    private func base() -> URL { tmp.appendingPathComponent("base") }
    private func install(_ a: (url: URL, sha: String), sha: String? = nil) async throws -> Runtime3D {
        try await Runtime3DInstaller.ensureInstalled(from: a.url, sha256: sha ?? a.sha,
                                                     into: Runtime3D.installDirectory(base: base()),
                                                     environment: noEnv, progress: { _ in })
    }

    func testInstallsAndMarksComplete() async throws {
        let a = try makeArchive()
        let old = base().appendingPathComponent("0.0.1")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        let other = base().appendingPathComponent("0.0.1.tar.gz.part")
        try Data("x".utf8).write(to: other)
        let rt = try await install(a)
        XCTAssertEqual(rt.root.path, Runtime3D.installDirectory(base: base()).path)
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: rt.qemu.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rt.root.appendingPathComponent(Runtime3D.completeMarker).path))
        XCTAssertNotNil(Runtime3D.locate(environment: noEnv, installBase: base()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path), "older version directory is removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path), "unrelated files are left alone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: base().appendingPathComponent("\(Runtime3D.version).tar.gz.part").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rt.root.path + ".tmp"))
    }

    func testChecksumMismatchLeavesNothing() async throws {
        let a = try makeArchive()
        do {
            _ = try await install(a, sha: String(repeating: "0", count: 64))
            XCTFail("expected a checksum failure")
        } catch let VitrineError.io(message) {
            XCTAssertEqual(message, "the 3D runtime download is damaged (checksum mismatch); try again")
        }
        XCTAssertNil(Runtime3D.locate(environment: noEnv, installBase: base()))
        let left = (try? FileManager.default.contentsOfDirectory(atPath: base().path)) ?? []
        XCTAssertEqual(left.filter { !$0.hasPrefix(".") }, [], "no partial, no directory")
    }

    func testAlreadyInstalledSkipsDownload() async throws {
        let a = try makeArchive()
        _ = try await install(a)
        let missing = tmp.appendingPathComponent("nope.tar.gz")
        let rt = try await Runtime3DInstaller.ensureInstalled(
            from: missing, sha256: "00", into: Runtime3D.installDirectory(base: base()),
            environment: noEnv, progress: { _ in })
        XCTAssertEqual(rt.root.path, Runtime3D.installDirectory(base: base()).path)
    }

    func testInterruptedExtractionIsNotLocated() throws {
        // A directory with QEMU but no marker (a crash between rename and marker) is not usable.
        let dir = Runtime3D.installDirectory(base: base())
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let q = dir.appendingPathComponent("bin/qemu-system-aarch64")
        try Data("x".utf8).write(to: q)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: q.path)
        XCTAssertNil(Runtime3D.locate(environment: noEnv, installBase: base()))
    }

    func testRecoversFromInterruptedInstall() async throws {
        let a = try makeArchive()
        let dir = Runtime3D.installDirectory(base: base())
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("junk"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: dir.path + ".tmp/stale"), withIntermediateDirectories: true)
        let rt = try await install(a)
        XCTAssertNotNil(Runtime3D.locate(environment: noEnv, installBase: base()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rt.root.appendingPathComponent("junk").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rt.root.appendingPathComponent("stale").path))
    }

    func testConcurrentCallsBothSucceed() async throws {
        let a = try makeArchive()
        async let r1 = install(a)
        async let r2 = install(a)
        let (x, y) = try await (r1, r2)
        XCTAssertEqual(x.root.path, y.root.path)
        XCTAssertNotNil(Runtime3D.locate(environment: noEnv, installBase: base()))
    }

    func testBrokenArchiveNeverBecomesLocatable() async throws {
        let bad = tmp.appendingPathComponent("bad.tar.gz")
        try Data("not a tarball".utf8).write(to: bad)
        let sha = SHA256.hash(data: try Data(contentsOf: bad)).map { String(format: "%02x", $0) }.joined()
        do { _ = try await install((bad, sha)); XCTFail("expected failure") } catch {}
        XCTAssertNil(Runtime3D.locate(environment: noEnv, installBase: base()))
        XCTAssertFalse(FileManager.default.fileExists(atPath: Runtime3D.installDirectory(base: base()).path))
    }

    // MARK: fix round 1

    func testWrongIntoThrowsAndDeletesNothing() async throws {
        let a = try makeArchive()
        let keep = base().appendingPathComponent("0.0.9")
        let notes = base().appendingPathComponent("notes")
        let wrong = base().appendingPathComponent("elsewhere")
        for d in [keep, notes, wrong] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        do {
            _ = try await Runtime3DInstaller.ensureInstalled(from: a.url, sha256: a.sha, into: wrong,
                                                             environment: noEnv, progress: { _ in })
            XCTFail("expected a refusal")
        } catch {}
        for d in [keep, notes, wrong] { XCTAssertTrue(FileManager.default.fileExists(atPath: d.path), d.lastPathComponent) }
    }

    func testOnlyVersionShapedSiblingsAreRemoved() async throws {
        let a = try makeArchive()
        let notes = base().appendingPathComponent("notes")
        let oldV = base().appendingPathComponent("0.0.1")
        for d in [notes, oldV] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        _ = try await install(a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: notes.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldV.path))
    }

    func testInvalidOverrideThrowsWithoutDownloadingOrDeleting() async throws {
        let a = try makeArchive()
        _ = try await install(a)
        let marker = Runtime3D.installDirectory(base: base()).appendingPathComponent(Runtime3D.completeMarker)
        let env = ["VITRINE_QEMU3D_PREFIX": tmp.appendingPathComponent("nowhere").path]
        do {
            _ = try await Runtime3DInstaller.ensureInstalled(
                from: tmp.appendingPathComponent("missing.tar.gz"), sha256: a.sha,
                into: Runtime3D.installDirectory(base: base()), environment: env, progress: { _ in })
            XCTFail("expected an error")
        } catch let VitrineError.io(message) {
            XCTAssertTrue(message.contains("VITRINE_QEMU3D_PREFIX"), message)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the installed copy must survive")
    }

    func testMarkedButUnusableDirectoryIsNotDeleted() async throws {
        let a = try makeArchive()
        let dir = Runtime3D.installDirectory(base: base())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let marker = dir.appendingPathComponent(Runtime3D.completeMarker)
        try Data().write(to: marker)
        do { _ = try await install(a); XCTFail("expected an error") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testMatchingLeftoverPartIsReusedWithoutDownloading() async throws {
        let a = try makeArchive()
        try FileManager.default.createDirectory(at: base(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: a.url, to: base().appendingPathComponent("\(Runtime3D.version).tar.gz.part"))
        let rt = try await Runtime3DInstaller.ensureInstalled(
            from: tmp.appendingPathComponent("missing.tar.gz"), sha256: a.sha,
            into: Runtime3D.installDirectory(base: base()), environment: noEnv, progress: { _ in })
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: rt.qemu.path))
    }

    func testDownloadFailureIsWrappedWithContext() async throws {
        do {
            _ = try await Runtime3DInstaller.ensureInstalled(
                from: tmp.appendingPathComponent("missing.tar.gz"), sha256: "00",
                into: Runtime3D.installDirectory(base: base()), environment: noEnv, progress: { _ in })
            XCTFail("expected an error")
        } catch let VitrineError.io(message) {
            XCTAssertTrue(message.hasPrefix("couldn't download the 3D runtime:"), message)
        }
    }

    func testBaseDirectoryIsPrivate() async throws {
        let a = try makeArchive()
        _ = try await install(a)
        let perms = try FileManager.default.attributesOfItem(atPath: base().path)[.posixPermissions] as? Int
        XCTAssertEqual(perms.map { $0 & 0o777 }, 0o700)
    }

    // MARK: fix round 2

    func testFailedDownloadKeepsThePartialForResume() async throws {
        try FileManager.default.createDirectory(at: base(), withIntermediateDirectories: true)
        let part = base().appendingPathComponent("\(Runtime3D.version).tar.gz.part")
        try Data("half".utf8).write(to: part)
        do {
            _ = try await Runtime3DInstaller.ensureInstalled(
                from: tmp.appendingPathComponent("missing.tar.gz"), sha256: "00",
                into: Runtime3D.installDirectory(base: base()), environment: noEnv, progress: { _ in })
            XCTFail("expected an error")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: part.path))
    }

    func testMarkedButUnusableFailsBeforeDownloadingAndSaysWhy() async throws {
        let dir = Runtime3D.installDirectory(base: base())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data().write(to: dir.appendingPathComponent(Runtime3D.completeMarker))
        do {
            _ = try await Runtime3DInstaller.ensureInstalled(
                from: tmp.appendingPathComponent("missing.tar.gz"), sha256: "00", into: dir,
                environment: noEnv, progress: { _ in })
            XCTFail("expected an error")
        } catch let VitrineError.io(message) {
            XCTAssertTrue(message.contains("bin/qemu-system-aarch64 is missing or not executable"), message)
        }
    }

    func testReusedPartialReportsFullProgress() async throws {
        let a = try makeArchive()
        try FileManager.default.createDirectory(at: base(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: a.url, to: base().appendingPathComponent("\(Runtime3D.version).tar.gz.part"))
        let seen = Box()
        _ = try await Runtime3DInstaller.ensureInstalled(
            from: tmp.appendingPathComponent("missing.tar.gz"), sha256: a.sha,
            into: Runtime3D.installDirectory(base: base()), environment: noEnv, progress: { seen.set($0) })
        XCTAssertEqual(seen.value, 1)
    }

    private final class Box: @unchecked Sendable {
        private let l = NSLock(); private var v = 0.0
        func set(_ x: Double) { l.lock(); v = x; l.unlock() }
        var value: Double { l.lock(); defer { l.unlock() }; return v }
    }
}
