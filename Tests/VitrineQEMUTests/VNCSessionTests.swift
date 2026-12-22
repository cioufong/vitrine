import XCTest
import VitrineCore
@testable import VitrineQEMU

/// The display's session over a socket pair handed to QEMU (`QMPClient.openVNCSession`).
final class VNCSessionTests: XCTestCase {
    /// A real QEMU takes the pair, and the client works over it: QEMU's `-vnc` socket is removed
    /// first, so nothing else could have connected.
    func testRealQEMUServesTheDisplayOverTheHandedOverSocket() throws {
        let qemu = try XCTUnwrap(["/opt/homebrew/bin", "/usr/local/bin"].map { "\($0)/qemu-system-aarch64" }
            .first(where: FileManager.default.isExecutableFile) ?? { throw XCTSkip("QEMU not installed") }())
        let dir = URL(fileURLWithPath: "/tmp/vnc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vnc = dir.appendingPathComponent("v").path, qmpPath = dir.appendingPathComponent("q").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: qemu)
        p.arguments = ["-M", "virt", "-S", "-nodefaults", "-device", "virtio-gpu-pci", "-display", "none",
                       "-vnc", "unix:\(vnc)", "-qmp", "unix:\(qmpPath),server=on,wait=off"]
        try p.run()
        defer { p.terminate(); p.waitUntilExit() }
        let qmp = try QMPClient(socketPath: qmpPath, timeout: 20)
        XCTAssertEqual(unlink(vnc), 0)

        let client = try RFBClient(socketPath: vnc, timeout: 1, connector: { try qmp.openVNCSession() })
        defer { client.close() }
        XCTAssertGreaterThan(client.width, 0)
        let painted = expectation(description: "a frame arrived")
        painted.assertForOverFulfill = false
        client.onFrame = { _ in painted.fulfill() }
        client.start()
        wait(for: [painted], timeout: 15)
        XCTAssertEqual(try qmp.status(), "prelaunch", "the control connection stays in step")
    }

    /// Without the hand-over (QEMU refuses it), the client uses the socket path as before.
    func testFallsBackToTheSocketPath() throws {
        let path = "/tmp/vnc-\(UUID().uuidString.prefix(8))"
        let listener = try UnixSocket.listen(path: path)
        defer { close(listener); unlink(path) }
        let accepted = expectation(description: "connected to the path")
        Thread.detachNewThread {
            let c = accept(listener, nil, nil)
            if c >= 0 { accepted.fulfill(); close(c) }
        }
        XCTAssertThrowsError(try RFBClient(socketPath: path, timeout: 3, connector: { throw VitrineError.io("refused") }))
        wait(for: [accepted], timeout: 5)
    }
}
