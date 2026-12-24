import XCTest
@testable import VitrineVZ

final class ImageChecksumTests: XCTestCase {
    let a = String(repeating: "a", count: 128), b = String(repeating: "B", count: 128)
    let c = String(repeating: "c", count: 64), d = String(repeating: "D", count: 64)

    func testFindsTheEntryForTheImage() {
        let listing = "\(a)  debian-13-generic-amd64.tar.xz\n\(b)  debian-13-generic-arm64.tar.xz\n"
        XCTAssertEqual(CloudImageInstaller.entry(in: listing, for: "debian-13-generic-arm64.tar.xz", .sha512), b.lowercased())
        XCTAssertEqual(CloudImageInstaller.entry(in: "\(a) *disk.tar.xz", for: "disk.tar.xz", .sha512), a)
    }

    func testReadsUbuntusList() {
        let listing = "\(c) *ubuntu-26.04-server-cloudimg-amd64.img\n\(d) *ubuntu-26.04-server-cloudimg-arm64.img\n"
        XCTAssertEqual(CloudImageInstaller.entry(in: listing, for: "ubuntu-26.04-server-cloudimg-arm64.img", .sha256), d.lowercased())
        XCTAssertEqual(CloudImageInstaller.entry(in: "\(c)  disk.img", for: "disk.img", .sha256), c)
    }

    func testReadsFedorasSignedList() {
        let listing = """
        -----BEGIN PGP SIGNED MESSAGE-----
        Hash: SHA256

        # Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2: 596705280 bytes
        SHA256 (Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2) = \(d)
        # Fedora-Cloud-Base-UEFI-UKI-45-1.4.aarch64.qcow2: 1 bytes
        SHA256 (Fedora-Cloud-Base-UEFI-UKI-45-1.4.aarch64.qcow2) = \(c)
        -----BEGIN PGP SIGNATURE-----

        iQIzBAEBCAAdFiEE
        -----END PGP SIGNATURE-----
        """
        XCTAssertEqual(CloudImageInstaller.entry(in: listing, for: "Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2", .sha256), d.lowercased())
        XCTAssertEqual(CloudImageInstaller.entry(in: listing.replacingOccurrences(of: "\n", with: "\r\n"),
                                                 for: "Fedora-Cloud-Base-UEFI-UKI-45-1.4.aarch64.qcow2", .sha256), c)
        XCTAssertEqual(CloudImageInstaller.entry(in: "SHA512 (disk.raw) = \(a)", for: "disk.raw", .sha512), a)
    }

    func testRejectsMissingOrMalformedEntries() {
        XCTAssertNil(CloudImageInstaller.entry(in: "\(a)  other.tar.xz", for: "disk.tar.xz", .sha512))
        XCTAssertNil(CloudImageInstaller.entry(in: "abc123  disk.tar.xz", for: "disk.tar.xz", .sha512))
        XCTAssertNil(CloudImageInstaller.entry(in: String(repeating: "z", count: 128) + "  disk.tar.xz", for: "disk.tar.xz", .sha512))
        XCTAssertNil(CloudImageInstaller.entry(in: "\(a)  disk.tar.xz.part", for: "disk.tar.xz", .sha512))
    }

    func testNeverTakesAnotherFileAlgorithmOrLength() {
        let z = String(repeating: "z", count: 64), short = String(repeating: "c", count: 63)
        let otherFile = """
        SHA256 (other.img) = \(c)
        SHA256 (disk.img.part) = \(c)
        SHA256 (old-disk.img) = \(c)
        SHA256 (old/disk.img) = \(c)
        \(c)  old/disk.img
        \(c)  old disk.img
        """
        let otherAlgorithm = """
        SHA512 (disk.img) = \(c)
        SHA512 (disk.img) = \(a)
        SHA512/256 (disk.img) = \(c)
        BLAKE2b-256 (disk.img) = \(c)
        XSHA256 (disk.img) = \(c)
        """
        let otherLength = """
        SHA256 (disk.img) = \(a)
        SHA256 (disk.img) = \(c)0
        SHA256 (disk.img) = \(short)
        \(a)  disk.img
        \(a) *disk.img
        \(c)0  disk.img
        """
        let noEntry = """
        SHA256 (disk.img) = \(z)
        SHA256 (disk.img) = \(c) \(d)
        SHA256 (disk.img) =
        SHA256 (disk.img)
        SHA256 disk.img = \(c)
        # \(c)  disk.img
        \(c)
        """
        let wrong = [otherFile, otherAlgorithm, otherLength, noEntry].flatMap { $0.components(separatedBy: "\n") }
        XCTAssertEqual(wrong.count, 24)
        for line in wrong {
            XCTAssertNil(CloudImageInstaller.entry(in: line, for: "disk.img", .sha256), line)
            // It doesn't hide the right one either.
            XCTAssertEqual(CloudImageInstaller.entry(in: "\(line)\nSHA256 (disk.img) = \(d)\n", for: "disk.img", .sha256), d.lowercased(), line)
        }
        XCTAssertNil(CloudImageInstaller.entry(in: "\(c)  disk.img\nSHA256 (disk.img) = \(c)", for: "disk.img", .sha512))
    }

    func testHashesFiles() throws {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("vitrine-sha-\(UUID().uuidString)")
        try Data("abc".utf8).write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        XCTAssertEqual(try CloudImageInstaller.digest(of: f, .sha512),
                       "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f")
        XCTAssertEqual(try CloudImageInstaller.digest(of: f, .sha256),
                       "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    func testDebianListsItsChecksumFile() {
        XCTAssertEqual(CloudImageInstaller.debian13.checksum, .sha512)
        XCTAssertEqual(CloudImageInstaller.debian13.checksums.scheme, "https")
        XCTAssertEqual(CloudImageInstaller.debian13.checksums.deletingLastPathComponent(),
                       CloudImageInstaller.debian13.url.deletingLastPathComponent())
    }
}
