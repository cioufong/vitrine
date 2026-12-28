import XCTest
import Security
@testable import VitrineQEMU

final class SPICEProtocolTests: XCTestCase {
    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }

    // Expected bytes produced by spice_probe.py's link() for the display channel with
    // channel caps 1<<7 and connection id 0x11223344:
    //   mess = struct.pack("<IBBIII", 0x11223344, 2, 0, 1, 1, 18) + struct.pack("<II", 1<<3, 1<<7)
    //   b"REDQ" + struct.pack("<III", 2, 2, len(mess)) + mess
    func testLinkMessageBytes() {
        let expected = hex("5245445102000000020000001a0000004433221102000100000001000000120000000800000080000000")
        let got = SPICEProtocol.linkMessage(channel: .display, connectionID: 0x1122_3344,
                                            channelCaps: SPICEProtocol.displayCapGLScanout)
        XCTAssertEqual(got, expected)
        XCTAssertEqual(SPICEProtocol.displayCapGLScanout, 1 << 7)
    }

    func testParseLinkHeader() throws {
        let header = hex("524544510200000002000000b2000000")
        let parsed = try SPICEProtocol.parseLinkHeader(header)
        XCTAssertEqual(parsed.majorVersion, 2)
        XCTAssertEqual(parsed.minorVersion, 2)
        XCTAssertEqual(parsed.size, 178)
        XCTAssertThrowsError(try SPICEProtocol.parseLinkHeader(hex("58585858020000000200000000000000")))
        XCTAssertThrowsError(try SPICEProtocol.parseLinkHeader(hex("5245")))
    }

    func testParseLinkReply() throws {
        let key = Data((0..<162).map { UInt8($0 & 0xFF) })
        var reply = Data([0x05, 0x00, 0x00, 0x00]) + key
        reply += hex("010000000100000016000000")        // num_common_caps, num_channel_caps, caps_offset
        // Pass a slice with nonzero startIndex, as a socket buffer would.
        let framed = Data(repeating: 0xAA, count: 16) + reply
        let parsed = try SPICEProtocol.parseLinkReply(framed.dropFirst(16))
        XCTAssertEqual(parsed.error, 5)
        XCTAssertEqual(parsed.publicKeyDER, key)
        XCTAssertEqual(parsed.publicKeyDER.startIndex, 0)
        XCTAssertThrowsError(try SPICEProtocol.parseLinkReply(Data(count: 100)))
    }

    func testEncryptedPasswordDecryptsWithMatchingKey() throws {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeySizeInBits as String: 1024]
        var err: Unmanaged<CFError>?
        guard let priv = SecKeyCreateRandomKey(attrs as CFDictionary, &err),
              let pub = SecKeyCopyPublicKey(priv),
              let pkcs1 = SecKeyCopyExternalRepresentation(pub, &err) as Data? else {
            return XCTFail("key generation failed: \(String(describing: err?.takeRetainedValue()))")
        }
        // The server sends X.509 SubjectPublicKeyInfo DER (162 bytes for RSA-1024); the
        // Security framework exports PKCS#1, so wrap it in the SPKI header (from
        // `openssl rsa -pubout -outform DER`).
        let spki = hex("30819f300d06092a864886f70d010101050003818d00") + pkcs1
        XCTAssertEqual(spki.count, 162)
        let ticket = try SPICEProtocol.encryptedPassword(publicKeyDER: spki)
        XCTAssertEqual(ticket.count, 128)
        guard let plain = SecKeyCreateDecryptedData(priv, .rsaEncryptionOAEPSHA1, ticket as CFData, &err) as Data? else {
            return XCTFail("decrypt failed: \(String(describing: err?.takeRetainedValue()))")
        }
        XCTAssertEqual(plain, Data([0]))
        XCTAssertThrowsError(try SPICEProtocol.encryptedPassword(publicKeyDER: Data([1, 2, 3])))
    }

    func testFrameBytes() {
        XCTAssertEqual(SPICEProtocol.frame(type: 0x0140, payload: Data([9, 8])), hex("4001020000000908"))
        XCTAssertEqual(SPICEProtocol.frame(type: SPICEProtocol.displayGLDrawDone, payload: Data()), hex("6800" + "00000000"))
    }

    func testFrameAndReadBackAcrossSplitReads() throws {
        let scanout = Data((0..<20).map { UInt8($0) })
        let draw = Data((100..<116).map { UInt8($0) })
        let ping = Data((200..<212).map { UInt8($0) })
        let stream = SPICEProtocol.frame(type: SPICEProtocol.displayGLScanoutUnix, payload: scanout)
            + Data([UInt8(ascii: "@")])
            + SPICEProtocol.frame(type: SPICEProtocol.displayGLDraw, payload: draw)
            + SPICEProtocol.frame(type: SPICEProtocol.ping, payload: ping)
            + SPICEProtocol.frame(type: 7, payload: Data())

        for chunk in [1, 2, 3, 5, 7, stream.count] {
            var reader = SPICEProtocol.MessageReader()
            var out: [(UInt16, Data)] = []
            var at: Data?
            var offset = 0
            while offset < stream.count {
                let end = min(offset + chunk, stream.count)
                reader.append(stream[offset..<end])
                offset = end
                while true {
                    if out.count == 1 && at == nil {
                        guard let b = reader.take(1) else { break }
                        at = b
                        continue
                    }
                    guard let m = try reader.next() else { break }
                    out.append((m.type, m.payload))
                }
            }
            XCTAssertEqual(out.map { $0.0 }, [320, 321, 4, 7], "chunk \(chunk)")
            XCTAssertEqual(at, Data([UInt8(ascii: "@")]), "chunk \(chunk)")
            XCTAssertEqual(out.map { $0.1 }, [scanout, draw, ping, Data()], "chunk \(chunk)")
            XCTAssertEqual(out.first?.1.startIndex, 0)
            XCTAssertNil(try reader.next())
            XCTAssertEqual(reader.bufferedCount, 0)
        }
    }

    func testReaderRejectsOversizedMessage() {
        var reader = SPICEProtocol.MessageReader(maxMessageSize: 16)
        reader.append(hex("0100" + "11000000"))
        XCTAssertThrowsError(try reader.next())
    }

    func testGLScanoutParse() throws {
        // width 1920, height 1080, stride 7680, fourcc 'XR24', flags Y0TOP
        let payload = hex("80070000" + "38040000" + "001e0000" + "58523234" + "01000000")
        let s = try SPICEProtocol.GLScanout(payload)
        XCTAssertEqual(s.width, 1920)
        XCTAssertEqual(s.height, 1080)
        XCTAssertEqual(s.stride, 7680)
        XCTAssertEqual(s.fourcc, 0x3432_5258)
        XCTAssertEqual(s.flags, 1)
        XCTAssertTrue(s.yZeroTop)

        // A slice with nonzero startIndex; trailing bytes past 20 are ignored.
        let buffer = Data(repeating: 0xEE, count: 3)
            + hex("01000000" + "02000000" + "03000000" + "04000000" + "00000000" + "ffff")
        let bottomUp = try SPICEProtocol.GLScanout(buffer.dropFirst(3))
        XCTAssertEqual(bottomUp.width, 1)
        XCTAssertFalse(bottomUp.yZeroTop)
        XCTAssertThrowsError(try SPICEProtocol.GLScanout(Data(count: 19)))
    }

    func testInputsEncoding() {
        // Plain key: macOS kVK_ANSI_A → XT 0x1E.
        let a = XTScancodes.fromMac[0x00]!
        XCTAssertEqual(a, 0x1E)
        XCTAssertEqual(SPICEProtocol.keyDown(scancode: a), hex("6500" + "04000000" + "1e000000"))
        XCTAssertEqual(SPICEProtocol.keyUp(scancode: a), hex("6600" + "04000000" + "9e000000"))
        // Extended key: macOS kVK_RightControl → folded 0x9D (E0 1D). Bytes go out E0 first.
        let rctrl = XTScancodes.fromMac[0x3E]!
        XCTAssertEqual(rctrl, 0x9D)
        XCTAssertEqual(SPICEProtocol.keyDown(scancode: rctrl), hex("6500" + "04000000" + "e01d0000"))
        XCTAssertEqual(SPICEProtocol.keyUp(scancode: rctrl), hex("6600" + "04000000" + "e09d0000"))

        // MOUSE_POSITION: u32 x, u32 y, u16 buttons_state, u8 display_id.
        XCTAssertEqual(SPICEProtocol.mousePosition(x: 0x0102, y: 0x0304, buttons: SPICEProtocol.mouseButtonLeft | SPICEProtocol.mouseButtonRight),
                       hex("7000" + "0b000000" + "02010000" + "04030000" + "0500" + "00"))
        XCTAssertEqual(SPICEProtocol.mousePosition(x: 1, y: 2, buttons: 0, displayID: 1),
                       hex("7000" + "0b000000" + "01000000" + "02000000" + "0000" + "01"))
    }

    func testMonitorsConfig() {
        // MSGC_MAIN_AGENT_DATA carrying VDAgentMessage{protocol 1, type MONITORS_CONFIG 2, opaque 0, size 28}
        // + VDAgentMonitorsConfig{1 monitor, flags 0} + VDAgentMonConfig{height, width, depth 32, x 0, y 0}.
        let expected = hex("6b00" + "30000000"
            + "01000000" + "02000000" + "0000000000000000" + "1c000000"
            + "01000000" + "00000000"
            + "38040000" + "80070000" + "20000000" + "00000000" + "00000000")
        XCTAssertEqual(SPICEProtocol.monitorsConfig(width: 1920, height: 1080), expected)

        // For QEMU only: the same with four more bytes, counted in both the frame's size (at 2) and the
        // agent message's (at 6 + 16), which is what vdagentd compares.
        let longer = SPICEProtocol.monitorsConfig(width: 1920, height: 1080, forQEMUOnly: true)
        XCTAssertEqual(longer.count, expected.count + 4)
        XCTAssertEqual([UInt8](expected[2..<6]) + [UInt8](longer[2..<6]), [48, 0, 0, 0, 52, 0, 0, 0])
        XCTAssertEqual([UInt8](expected[22..<26]) + [UInt8](longer[22..<26]), [28, 0, 0, 0, 32, 0, 0, 0])
        XCTAssertEqual(longer.dropFirst(26), expected.dropFirst(26) + Data(count: 4))
    }

    func testControlMessages() throws {
        XCTAssertEqual(SPICEProtocol.displayInitMessage(), hex("6500" + "0e000000" + String(repeating: "00", count: 14)))
        XCTAssertEqual(SPICEProtocol.attachChannelsMessage(), hex("6800" + "00000000"))
        XCTAssertEqual(SPICEProtocol.agentStart(tokens: 10), hex("6a00" + "04000000" + "0a000000"))
        XCTAssertEqual(SPICEProtocol.glDrawDoneMessage(), hex("6800" + "00000000"))
        XCTAssertEqual(SPICEProtocol.ackMessage(), hex("0200" + "00000000"))

        // SET_ACK(generation 7, window 20) → ACK_SYNC(7); PING → PONG with the first 12 bytes.
        XCTAssertEqual(try SPICEProtocol.ackSync(setAck: hex("07000000" + "14000000")),
                       hex("0100" + "04000000" + "07000000"))
        XCTAssertEqual(try SPICEProtocol.setAckWindow(hex("07000000" + "14000000")), 20)
        let ping = Data((0..<20).map { UInt8($0) })
        XCTAssertEqual(try SPICEProtocol.pong(ping: ping), SPICEProtocol.frame(type: 3, payload: ping.prefix(12)))
        XCTAssertThrowsError(try SPICEProtocol.pong(ping: Data(count: 11)))
        XCTAssertThrowsError(try SPICEProtocol.ackSync(setAck: Data(count: 4)))

        XCTAssertEqual(try SPICEProtocol.sessionID(mainInit: hex("78563412") + Data(count: 28)), 0x1234_5678)
        XCTAssertThrowsError(try SPICEProtocol.sessionID(mainInit: Data(count: 3)))
        XCTAssertEqual(try SPICEProtocol.linkResult(hex("00000000")), 0)
    }

    func testConstantsMatchHeaders() {
        XCTAssertEqual(SPICEChannel.main.rawValue, 1)
        XCTAssertEqual(SPICEChannel.display.rawValue, 2)
        XCTAssertEqual(SPICEChannel.inputs.rawValue, 3)
        XCTAssertEqual(SPICEProtocol.mainInit, 103)
        XCTAssertEqual(SPICEProtocol.mainAttachChannels, 104)
        XCTAssertEqual(SPICEProtocol.mainAgentStart, 106)
        XCTAssertEqual(SPICEProtocol.mainAgentData, 107)
        XCTAssertEqual(SPICEProtocol.setAck, 3)
        XCTAssertEqual(SPICEProtocol.ackSync, 1)
        XCTAssertEqual(SPICEProtocol.ping, 4)
        XCTAssertEqual(SPICEProtocol.pong, 3)
        XCTAssertEqual(SPICEProtocol.ack, 2)
        XCTAssertEqual(SPICEProtocol.displayInit, 101)
        XCTAssertEqual(SPICEProtocol.displayGLScanoutUnix, 320)
        XCTAssertEqual(SPICEProtocol.displayGLDraw, 321)
        XCTAssertEqual(SPICEProtocol.displayGLDrawDone, 104)
        XCTAssertEqual(SPICEProtocol.inputsKeyDown, 101)
        XCTAssertEqual(SPICEProtocol.inputsKeyUp, 102)
        XCTAssertEqual(SPICEProtocol.inputsMousePosition, 112)
        XCTAssertEqual(SPICEProtocol.commonCapMiniHeader, 1 << 3)
        XCTAssertEqual(SPICEProtocol.glScanoutFlagY0Top, 1)
        XCTAssertEqual(SPICEProtocol.publicKeyBytes, 162)
    }

    // Values from spice-protocol enums.h / protocol.h; layouts from spice.proto
    // (mouse_mode is flags16, mouse_button enum8, mouse_button_mask flags16).
    func testMainAndMouseConstantsMatchHeaders() {
        XCTAssertEqual(SPICEProtocol.mainMouseMode, 105)             // SPICE_MSG_MAIN_MOUSE_MODE
        XCTAssertEqual(SPICEProtocol.mainAgentConnected, 107)        // SPICE_MSG_MAIN_AGENT_CONNECTED
        XCTAssertEqual(SPICEProtocol.mainAgentDisconnected, 108)     // SPICE_MSG_MAIN_AGENT_DISCONNECTED
        XCTAssertEqual(SPICEProtocol.mainServerAgentData, 109)       // SPICE_MSG_MAIN_AGENT_DATA
        XCTAssertEqual(SPICEProtocol.mainServerAgentToken, 110)      // SPICE_MSG_MAIN_AGENT_TOKEN
        XCTAssertEqual(SPICEProtocol.mainAgentConnectedTokens, 115)  // SPICE_MSG_MAIN_AGENT_CONNECTED_TOKENS
        XCTAssertEqual(SPICEProtocol.mainMouseModeRequest, 105)      // SPICE_MSGC_MAIN_MOUSE_MODE_REQUEST
        XCTAssertEqual(SPICEProtocol.mainAgentToken, 108)            // SPICE_MSGC_MAIN_AGENT_TOKEN
        XCTAssertEqual(SPICEProtocol.mainCapAgentConnectedTokens, 1 << 2)
        XCTAssertEqual(SPICEProtocol.mouseModeServer, 1)
        XCTAssertEqual(SPICEProtocol.mouseModeClient, 2)
        XCTAssertEqual(SPICEProtocol.inputsMousePress, 113)
        XCTAssertEqual(SPICEProtocol.inputsMouseRelease, 114)
        XCTAssertEqual(SPICEProtocol.mouseButtonIDUp, 4)               // SPICE_MOUSE_BUTTON_UP
        XCTAssertEqual(SPICEProtocol.mouseButtonIDDown, 5)             // SPICE_MOUSE_BUTTON_DOWN
    }

    func testMouseModeRequestBytes() {
        XCTAssertEqual(SPICEProtocol.mouseModeRequest(mode: SPICEProtocol.mouseModeClient),
                       hex("6900" + "02000000" + "0200"))
    }

    func testMousePressReleaseBytes() {
        // u8 button, u16 buttons_state.
        XCTAssertEqual(SPICEProtocol.mousePress(button: SPICEProtocol.mouseButtonIDUp, buttons: SPICEProtocol.mouseButtonLeft),
                       hex("7100" + "03000000" + "04" + "0100"))
        XCTAssertEqual(SPICEProtocol.mouseRelease(button: SPICEProtocol.mouseButtonIDDown, buttons: 0),
                       hex("7200" + "03000000" + "05" + "0000"))
    }

    func testAgentTokenBytes() {
        XCTAssertEqual(SPICEProtocol.agentToken(count: 1), hex("6c00" + "04000000" + "01000000"))
    }

    func testMainInitParse() throws {
        // session 0x11223344, display hint 1, supported modes 3, current 1, agent connected 1,
        // agent tokens 10, mm time, ram hint.
        let payload = hex("44332211" + "01000000" + "03000000" + "01000000" + "01000000" + "0a000000" + "05000000" + "06000000")
        let parsed = try SPICEProtocol.MainInit(payload)
        XCTAssertEqual(parsed.sessionID, 0x1122_3344)
        XCTAssertEqual(parsed.supportedMouseModes, 3)
        XCTAssertEqual(parsed.currentMouseMode, 1)
        XCTAssertTrue(parsed.agentConnected)
        XCTAssertEqual(parsed.agentTokens, 10)
        let sliced = try SPICEProtocol.MainInit((Data([0xEE]) + payload).dropFirst())
        XCTAssertEqual(sliced, parsed)
        XCTAssertThrowsError(try SPICEProtocol.MainInit(Data(count: 23)))
    }

    func testMouseModeParse() throws {
        let m = try SPICEProtocol.MouseMode(hex("0300" + "0100"))
        XCTAssertEqual(m.supported, 3)
        XCTAssertEqual(m.current, 1)
        XCTAssertThrowsError(try SPICEProtocol.MouseMode(Data(count: 3)))
    }
}
