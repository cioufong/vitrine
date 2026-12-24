import XCTest
@testable import VitrineVZ
@testable import VitrineCore
import VitrineQEMU

/// Against the real gateway (scripts/build-gateway.sh).
final class GatewayProcessTests: XCTestCase {
    private let mac = "52:54:00:aa:bb:cc"
    private var log = FileManager.default.temporaryDirectory.appendingPathComponent("gateway-\(UUID().uuidString).log")

    override func setUpWithError() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { root.deleteLastPathComponent() }
        let built = root.appendingPathComponent("dist/vitrine-gateway")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: built.path), "run scripts/build-gateway.sh")
        GatewayProcess.program = built
    }

    override func tearDown() {
        GatewayProcess.program = nil
        try? FileManager.default.removeItem(at: log)
    }

    /// Asks for the gateway's hardware address, as a guest does first.
    private func answersARP(_ fd: Int32) -> Bool {
        let me: [UInt8] = [0x52, 0x54, 0, 0xaa, 0xbb, 0xcc]
        let head = [UInt8](repeating: 0xff, count: 6) + me + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1]
        let ask = head + me + [10, 88, 0, 2] + [UInt8](repeating: 0, count: 6) + [10, 88, 0, 1]
        guard send(fd, ask, ask.count, 0) == ask.count else { return false }
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var answer = [UInt8](repeating: 0, count: 2000)
        let n = recv(fd, &answer, answer.count, 0)
        return n >= 42 && answer[21] == 2 && Array(answer[28..<32]) == [10, 88, 0, 1]
    }

    func testStartsAnswersAndStops() throws {
        let (gateway, fd) = try GatewayProcess.start(.init(mac: mac, route: .allowlist, allow: ["example.com"]), log: log)
        defer { close(fd) }
        gateway.whenItEnds { XCTFail("stopped on purpose") }
        XCTAssertTrue(answersARP(fd))
        gateway.stop()
        gateway.stop()
        // Its end of the wire closes with it: nothing goes on answering.
        let deadline = Date().addingTimeInterval(5)
        while answersARP(fd), Date() < deadline { usleep(50_000) }
        XCTAssertFalse(answersARP(fd))
    }

    func testRefusedSettingsSayWhy() throws {
        XCTAssertThrowsError(try GatewayProcess.start(.init(mac: mac, route: .allowlist, allow: ["https://example.com"]), log: log)) {
            XCTAssertTrue($0.localizedDescription.contains("not a site's name"), $0.localizedDescription)
        }
    }

    /// Both sides agree on every setting: the gateway refuses what it doesn't know.
    func testTunnelAndProxySettingsAreTaken() throws {
        typealias Gateway = VMConfig.NetworkConfig.Gateway
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        let tunnel = Gateway(wireguard: .init(address: "10.9.0.2", dns: ["10.9.0.1"], publicKey: key, endpoint: "127.0.0.1:9",
                                              keepalive: 25, mtu: 1280), allow: ["example.com"])
        let proxy = Gateway(socks5: .init(server: "127.0.0.1:9", username: "ann"))
        for (gateway, secret) in [(tunnel, GatewaySecret(privateKey: key, presharedKey: key)), (proxy, GatewaySecret(password: "pw"))] {
            XCTAssertThrowsError(try GatewayProcess.Settings(gateway, mac: mac, secret: nil))
            let (process, fd) = try GatewayProcess.start(.init(gateway, mac: mac, secret: secret), log: log)
            defer { close(fd); process.stop() }
            XCTAssertTrue(answersARP(fd))
        }
    }

    func testGrantedAddressesGoToTheNextGateway() throws {
        var settings = GatewayProcess.Settings(mac: mac, route: .allowlist, allow: ["example.com"])
        for granted in [nil, ["93.184.216.34": 60]] as [[String: Int]?] {
            settings.granted = granted
            let (gateway, fd) = try GatewayProcess.start(settings, log: log)
            defer { close(fd) }
            for _ in 0..<2 {
                let answer = try XCTUnwrap(gateway.granted())
                XCTAssertEqual(Array(answer.keys), granted.map { Array($0.keys) } ?? [])
                for left in answer.values { XCTAssertTrue((40...60).contains(left), "\(left)") }
            }
            gateway.stop()
            XCTAssertNil(gateway.granted())
        }
    }

    func testAFrozenGatewayHoldsUpNeitherASuspendNorAStop() throws {
        let (gateway, fd) = try GatewayProcess.start(.init(mac: mac, route: .allowlist, allow: ["example.com"]), log: log)
        defer { close(fd) }
        gateway.signalForTest(SIGSTOP)
        defer { gateway.signalForTest(SIGCONT) }
        let answered = expectation(description: "gave up")
        let begin = Date()
        DispatchQueue.global().async {
            XCTAssertNil(gateway.granted())
            answered.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.3)
        let stop = Date()
        gateway.stop()
        XCTAssertLessThan(Date().timeIntervalSince(stop), 0.2)
        wait(for: [answered], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(begin), 1.5, "the stop ends the wait")
    }

    func testAGatewayThatDidNotAnswerInTimeIsNotAskedAgain() throws {
        let (gateway, fd) = try GatewayProcess.start(.init(mac: mac, route: .allowlist, allow: ["example.com"]), log: log)
        defer { close(fd); gateway.stop() }
        gateway.signalForTest(SIGSTOP)
        XCTAssertNil(gateway.granted())
        gateway.signalForTest(SIGCONT)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertNil(gateway.granted(), "that would be the answer to the first question")
    }

    func testAnEndByItselfIsTold() throws {
        let (gateway, fd) = try GatewayProcess.start(.init(mac: mac, route: .offline, allow: nil), log: log)
        defer { close(fd); gateway.stop() }
        let told = expectation(description: "told")
        gateway.whenItEnds { told.fulfill() }
        gateway.killForTest()
        wait(for: [told], timeout: 5)
        let again = expectation(description: "also afterwards")
        gateway.whenItEnds { again.fulfill() }
        wait(for: [again], timeout: 5)
        XCTAssertFalse(answersARP(fd))
    }

    /// Without a gateway there is no network, whatever went wrong before.
    func testNothingTakesTheGatewaysPlace() throws {
        var c = VMConfig(name: "x", guestOS: .linux, cpuCount: 1, memoryMiB: 1024)
        c.network.mode = .gateway
        c.network.gateway = .init(route: .offline)
        let bundle = VMBundle(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vitrine"))
        for qemu in [true, false] {
            GatewayProcess.program = URL(fileURLWithPath: "/nonexistent/vitrine-gateway")
            XCTAssertThrowsError(try NetworkLink.open(bundle: bundle, config: c, qemu: qemu))
        }
        try? FileManager.default.removeItem(at: bundle.socketDirectory)
    }
}
