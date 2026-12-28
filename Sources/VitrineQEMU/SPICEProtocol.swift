import Foundation
import Security

/// SPICE channel types (spice/enums.h, `SPICE_CHANNEL_*`).
public enum SPICEChannel: UInt8, Sendable {
    case main = 1, display = 2, inputs = 3
}

public enum SPICEProtocolError: Error, Equatable {
    case truncated(String)
    case badMagic
    case messageTooLarge(UInt32)
    case badPublicKey
    case encryptionFailed
}

/// Pure SPICE wire codec (no I/O). All integers are little-endian; structs are packed.
/// Numbers and layouts come from spice-protocol 0.14.4 (protocol.h, enums.h, vd_agent.h) and
/// spice-common's spice.proto for message payloads. Message encoders return complete frames
/// (mini header + payload) ready to write to the channel's socket.
public enum SPICEProtocol {
    // MARK: Link (protocol.h)
    public static let magic = Data("REDQ".utf8)
    public static let versionMajor: UInt32 = 2
    public static let versionMinor: UInt32 = 2
    /// SPICE_TICKET_PUBKEY_BYTES = 1024 / 8 + 34.
    public static let publicKeyBytes = 162
    /// 1 << SPICE_COMMON_CAP_MINI_HEADER.
    public static let commonCapMiniHeader: UInt32 = 1 << 3
    /// 1 << SPICE_DISPLAY_CAP_GL_SCANOUT.
    public static let displayCapGLScanout: UInt32 = 1 << 7

    // MARK: Common messages (enums.h)
    public static let setAck: UInt16 = 3        // SPICE_MSG_SET_ACK
    public static let ping: UInt16 = 4          // SPICE_MSG_PING
    public static let ackSync: UInt16 = 1       // SPICE_MSGC_ACK_SYNC
    public static let ack: UInt16 = 2           // SPICE_MSGC_ACK
    public static let pong: UInt16 = 3          // SPICE_MSGC_PONG

    // MARK: Main channel
    public static let mainInit: UInt16 = 103            // SPICE_MSG_MAIN_INIT
    public static let mainAttachChannels: UInt16 = 104  // SPICE_MSGC_MAIN_ATTACH_CHANNELS
    public static let mainAgentStart: UInt16 = 106      // SPICE_MSGC_MAIN_AGENT_START
    public static let mainAgentData: UInt16 = 107       // SPICE_MSGC_MAIN_AGENT_DATA
    /// Client monitors config travels as agent data (vd_agent.h `VD_AGENT_MONITORS_CONFIG`).
    public static let agentProtocol: UInt32 = 1         // VD_AGENT_PROTOCOL
    public static let agentMonitorsConfig: UInt32 = 2   // VD_AGENT_MONITORS_CONFIG
    public static let mainMouseModeRequest: UInt16 = 105    // SPICE_MSGC_MAIN_MOUSE_MODE_REQUEST
    public static let mainAgentToken: UInt16 = 108          // SPICE_MSGC_MAIN_AGENT_TOKEN
    // Server → client.
    public static let mainMouseMode: UInt16 = 105           // SPICE_MSG_MAIN_MOUSE_MODE
    public static let mainAgentConnected: UInt16 = 107      // SPICE_MSG_MAIN_AGENT_CONNECTED
    public static let mainAgentDisconnected: UInt16 = 108   // SPICE_MSG_MAIN_AGENT_DISCONNECTED
    public static let mainServerAgentData: UInt16 = 109     // SPICE_MSG_MAIN_AGENT_DATA
    public static let mainServerAgentToken: UInt16 = 110    // SPICE_MSG_MAIN_AGENT_TOKEN
    public static let mainAgentConnectedTokens: UInt16 = 115 // SPICE_MSG_MAIN_AGENT_CONNECTED_TOKENS
    /// 1 << SPICE_MAIN_CAP_AGENT_CONNECTED_TOKENS (protocol.h).
    public static let mainCapAgentConnectedTokens: UInt32 = 1 << 2
    // SpiceMouseMode (enums.h); flags16 on the wire.
    public static let mouseModeServer: UInt16 = 1 << 0
    public static let mouseModeClient: UInt16 = 1 << 1

    // MARK: Display channel
    public static let displayInit: UInt16 = 101          // SPICE_MSGC_DISPLAY_INIT
    public static let displayGLScanoutUnix: UInt16 = 320 // SPICE_MSG_DISPLAY_GL_SCANOUT_UNIX
    public static let displayGLDraw: UInt16 = 321        // SPICE_MSG_DISPLAY_GL_DRAW
    public static let displayGLDrawDone: UInt16 = 104    // SPICE_MSGC_DISPLAY_GL_DRAW_DONE
    /// SPICE_GL_SCANOUT_FLAGS_Y0TOP.
    public static let glScanoutFlagY0Top: UInt32 = 1 << 0

    // MARK: Inputs channel
    public static let inputsKeyDown: UInt16 = 101        // SPICE_MSGC_INPUTS_KEY_DOWN
    public static let inputsKeyUp: UInt16 = 102          // SPICE_MSGC_INPUTS_KEY_UP
    public static let inputsMousePosition: UInt16 = 112  // SPICE_MSGC_INPUTS_MOUSE_POSITION
    public static let inputsMousePress: UInt16 = 113     // SPICE_MSGC_INPUTS_MOUSE_PRESS
    public static let inputsMouseRelease: UInt16 = 114   // SPICE_MSGC_INPUTS_MOUSE_RELEASE
    // SpiceMouseButton (enums.h); enum8 on the wire. The wheel is a press/release of UP/DOWN.
    public static let mouseButtonIDUp: UInt8 = 4
    public static let mouseButtonIDDown: UInt8 = 5
    // SpiceMouseButtonMask (enums.h); on the wire it is flags16.
    public static let mouseButtonLeft: UInt16 = 1 << 0
    public static let mouseButtonMiddle: UInt16 = 1 << 1
    public static let mouseButtonRight: UInt16 = 1 << 2
    public static let mouseButtonUp: UInt16 = 1 << 3
    public static let mouseButtonDown: UInt16 = 1 << 4

    // MARK: Link handshake

    /// SpiceLinkHeader + SpiceLinkMess + one common cap (mini header) + one channel cap.
    public static func linkMessage(channel: SPICEChannel, connectionID: UInt32, channelCaps: UInt32) -> Data {
        var mess = Data()
        mess.appendLE(connectionID)
        mess.append(channel.rawValue)
        mess.append(0)                       // channel_id
        mess.appendLE(UInt32(1))             // num_common_caps
        mess.appendLE(UInt32(1))             // num_channel_caps
        mess.appendLE(UInt32(18))            // caps_offset = sizeof(SpiceLinkMess)
        mess.appendLE(commonCapMiniHeader)
        mess.appendLE(channelCaps)
        var out = magic
        out.appendLE(versionMajor)
        out.appendLE(versionMinor)
        out.appendLE(UInt32(mess.count))
        return out + mess
    }

    public struct LinkHeader: Equatable, Sendable {
        public var majorVersion: UInt32
        public var minorVersion: UInt32
        /// Size of the SpiceLinkReply that follows.
        public var size: UInt32
    }

    /// Parses the 16-byte SpiceLinkHeader the server sends before its SpiceLinkReply.
    public static func parseLinkHeader(_ data: Data) throws -> LinkHeader {
        guard data.count >= 16 else { throw SPICEProtocolError.truncated("link header") }
        guard Data(data.prefix(4)) == magic else { throw SPICEProtocolError.badMagic }
        return LinkHeader(majorVersion: data.u32(at: 4), minorVersion: data.u32(at: 8), size: data.u32(at: 12))
    }

    public struct LinkReply: Equatable, Sendable {
        public var error: UInt32
        /// X.509 SubjectPublicKeyInfo DER of the server's 1024-bit RSA ticket key.
        public var publicKeyDER: Data
    }

    /// Parses a SpiceLinkReply body (after the link header).
    public static func parseLinkReply(_ data: Data) throws -> LinkReply {
        guard data.count >= 4 + publicKeyBytes else { throw SPICEProtocolError.truncated("link reply") }
        let start = data.startIndex + 4
        return LinkReply(error: data.u32(at: 0), publicKeyDER: Data(data[start..<start + publicKeyBytes]))
    }

    /// Encrypts the empty password (a single NUL byte) with the server's key, RSA-OAEP/SHA-1.
    public static func encryptedPassword(publicKeyDER: Data) throws -> Data {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(publicKeyDER as CFData, attrs as CFDictionary, &err) else {
            err?.release()
            throw SPICEProtocolError.badPublicKey
        }
        guard let out = SecKeyCreateEncryptedData(key, .rsaEncryptionOAEPSHA1, Data([0]) as CFData, &err) else {
            err?.release()
            throw SPICEProtocolError.encryptionFailed
        }
        return out as Data
    }

    /// The u32 link result the server sends after the ticket (0 = SPICE_LINK_ERR_OK).
    public static func linkResult(_ data: Data) throws -> UInt32 {
        guard data.count >= 4 else { throw SPICEProtocolError.truncated("link result") }
        return data.u32(at: 0)
    }

    // MARK: Mini header framing

    /// SpiceMiniDataHeader (u16 type, u32 size) + payload.
    public static func frame(type: UInt16, payload: Data) -> Data {
        var out = Data(capacity: 6 + payload.count)
        out.appendLE(type)
        out.appendLE(UInt32(payload.count))
        out.append(payload)
        return out
    }

    /// Pull-based reassembly of mini-header messages from a byte stream. `next()` consumes one
    /// whole message at a time and leaves following bytes untouched, so raw bytes that sit
    /// outside the framing (the `@` after GL_SCANOUT_UNIX that carries the fd) can be taken
    /// with `take(_:)`.
    public struct MessageReader: Sendable {
        private var buffer = Data()
        public let maxMessageSize: UInt32

        public init(maxMessageSize: UInt32 = 64 << 20) {
            self.maxMessageSize = maxMessageSize
        }

        public var bufferedCount: Int { buffer.count }

        public mutating func append(_ bytes: Data) {
            buffer.append(bytes)
        }

        /// The next complete message, or nil if more bytes are needed.
        public mutating func next() throws -> (type: UInt16, payload: Data)? {
            guard buffer.count >= 6 else { return nil }
            let type = buffer.u16(at: 0)
            let size = buffer.u32(at: 2)
            guard size <= maxMessageSize else { throw SPICEProtocolError.messageTooLarge(size) }
            guard buffer.count >= 6 + Int(size) else { return nil }
            let start = buffer.startIndex + 6
            let payload = Data(buffer[start..<start + Int(size)])
            buffer = Data(buffer[(start + Int(size))...])
            return (type, payload)
        }

        /// Exactly `count` raw bytes, or nil if fewer are buffered.
        public mutating func take(_ count: Int) -> Data? {
            guard buffer.count >= count else { return nil }
            let out = Data(buffer.prefix(count))
            buffer = Data(buffer.dropFirst(count))
            return out
        }
    }

    // MARK: Common replies

    public static func ackMessage() -> Data { frame(type: ack, payload: Data()) }

    /// Window size from a SET_ACK payload (u32 generation, u32 window).
    public static func setAckWindow(_ setAckPayload: Data) throws -> UInt32 {
        guard setAckPayload.count >= 8 else { throw SPICEProtocolError.truncated("set_ack") }
        return setAckPayload.u32(at: 4)
    }

    /// ACK_SYNC answering a SET_ACK payload: echoes the generation.
    public static func ackSync(setAck setAckPayload: Data) throws -> Data {
        guard setAckPayload.count >= 8 else { throw SPICEProtocolError.truncated("set_ack") }
        var p = Data()
        p.appendLE(setAckPayload.u32(at: 0))
        return frame(type: ackSync, payload: p)
    }

    /// PONG answering a PING payload: echoes u32 id + u64 timestamp (the first 12 bytes).
    public static func pong(ping pingPayload: Data) throws -> Data {
        guard pingPayload.count >= 12 else { throw SPICEProtocolError.truncated("ping") }
        return frame(type: pong, payload: Data(pingPayload.prefix(12)))
    }

    // MARK: Main channel

    /// session_id from a MAIN_INIT payload; used as connection_id when linking other channels.
    public static func sessionID(mainInit payload: Data) throws -> UInt32 {
        guard payload.count >= 4 else { throw SPICEProtocolError.truncated("main init") }
        return payload.u32(at: 0)
    }

    public static func attachChannelsMessage() -> Data { frame(type: mainAttachChannels, payload: Data()) }

    /// The fields of MSG_MAIN_INIT the client acts on (all u32 on the wire).
    public struct MainInit: Equatable, Sendable {
        public var sessionID, supportedMouseModes, currentMouseMode, agentTokens: UInt32
        public var agentConnected: Bool

        public init(_ payload: Data) throws {
            guard payload.count >= 24 else { throw SPICEProtocolError.truncated("main init") }
            sessionID = payload.u32(at: 0)
            supportedMouseModes = payload.u32(at: 8)
            currentMouseMode = payload.u32(at: 12)
            agentConnected = payload.u32(at: 16) != 0
            agentTokens = payload.u32(at: 20)
        }
    }

    /// MSG_MAIN_MOUSE_MODE: flags16 supported_modes, flags16 current_mode.
    public struct MouseMode: Equatable, Sendable {
        public var supported, current: UInt16

        public init(_ payload: Data) throws {
            guard payload.count >= 4 else { throw SPICEProtocolError.truncated("mouse mode") }
            supported = payload.u16(at: 0)
            current = payload.u16(at: 2)
        }
    }

    /// MSGC_MAIN_MOUSE_MODE_REQUEST (flags16 mode). Client mode is what makes spice-server
    /// honour MOUSE_POSITION (absolute tablet coordinates).
    public static func mouseModeRequest(mode: UInt16) -> Data {
        var p = Data()
        p.appendLE(mode)
        return frame(type: mainMouseModeRequest, payload: p)
    }

    /// MSGC_MAIN_AGENT_TOKEN: returns tokens for agent data the server sent us.
    public static func agentToken(count: UInt32) -> Data {
        var p = Data()
        p.appendLE(count)
        return frame(type: mainAgentToken, payload: p)
    }

    /// MSGC_MAIN_AGENT_START; spice-server only accepts agent data (incl. monitors config)
    /// after this, and only when a vdagent port exists.
    public static func agentStart(tokens: UInt32) -> Data {
        var p = Data()
        p.appendLE(tokens)
        return frame(type: mainAgentStart, payload: p)
    }

    /// One head at 0,0, sent as MSGC_MAIN_AGENT_DATA: VDAgentMessage + VDAgentMonitorsConfig
    /// + VDAgentMonConfig (height, width, depth, x, y).
    ///
    /// spice-server hands it to QEMU, which offers the guest a mode of that size, and to the guest's
    /// spice-vdagent, which sets it. `forQEMUOnly` adds four bytes: QEMU doesn't mind them, vdagentd
    /// ignores a config whose length isn't exactly right.
    public static func monitorsConfig(width: UInt32, height: UInt32, forQEMUOnly: Bool = false) -> Data {
        var config = Data()
        config.appendLE(UInt32(1))     // num_of_monitors
        config.appendLE(UInt32(0))     // flags
        config.appendLE(height)
        config.appendLE(width)
        config.appendLE(UInt32(32))    // depth
        config.appendLE(Int32(0))      // x
        config.appendLE(Int32(0))      // y
        if forQEMUOnly { config.appendLE(UInt32(0)) }
        var msg = Data()
        msg.appendLE(agentProtocol)
        msg.appendLE(agentMonitorsConfig)
        msg.appendLE(UInt64(0))        // opaque
        msg.appendLE(UInt32(config.count))
        msg.append(config)
        return frame(type: mainAgentData, payload: msg)
    }

    // MARK: Display channel

    /// MSGC_DISPLAY_INIT with no caches: u8 pixmap_cache_id, i64 size, u8 glz id, i32 window.
    public static func displayInitMessage() -> Data { frame(type: displayInit, payload: Data(count: 14)) }

    public static func glDrawDoneMessage() -> Data { frame(type: displayGLDrawDone, payload: Data()) }

    /// GL_SCANOUT_UNIX payload (the fd itself arrives as SCM_RIGHTS with a following `@` byte).
    public struct GLScanout: Equatable, Sendable {
        public var width, height, stride, fourcc, flags: UInt32
        public var yZeroTop: Bool { flags & SPICEProtocol.glScanoutFlagY0Top != 0 }

        public init(_ payload: Data) throws {
            guard payload.count >= 20 else { throw SPICEProtocolError.truncated("gl scanout") }
            width = payload.u32(at: 0)
            height = payload.u32(at: 4)
            stride = payload.u32(at: 8)
            fourcc = payload.u32(at: 12)
            flags = payload.u32(at: 16)
        }
    }

    // MARK: Inputs channel

    /// `scancode` is an XT (set 1) make code as stored in `XTScancodes.fromMac`: extended
    /// keys are folded into bit 7 (0x9D = E0 1D). Bytes are sent in order, E0 first,
    /// matching spice-gtk's spice_make_scancode.
    public static func keyDown(scancode: UInt16) -> Data { key(type: inputsKeyDown, scancode: scancode, release: false) }

    public static func keyUp(scancode: UInt16) -> Data { key(type: inputsKeyUp, scancode: scancode, release: true) }

    private static func key(type: UInt16, scancode: UInt16, release: Bool) -> Data {
        let base = UInt32(scancode & 0x7F) | (release ? 0x80 : 0)
        let code = scancode & 0x80 != 0 ? 0xE0 | (base << 8) : base
        var p = Data()
        p.appendLE(code)
        return frame(type: type, payload: p)
    }

    /// MOUSE_POSITION: u32 x, u32 y, u16 buttons_state, u8 display_id.
    public static func mousePosition(x: UInt32, y: UInt32, buttons: UInt16, displayID: UInt8 = 0) -> Data {
        var p = Data()
        p.appendLE(x)
        p.appendLE(y)
        p.appendLE(buttons)
        p.append(displayID)
        return frame(type: inputsMousePosition, payload: p)
    }

    /// MOUSE_PRESS: u8 button (SpiceMouseButton), u16 buttons_state.
    public static func mousePress(button: UInt8, buttons: UInt16) -> Data { mouseButton(type: inputsMousePress, button: button, buttons: buttons) }

    /// MOUSE_RELEASE: u8 button (SpiceMouseButton), u16 buttons_state.
    public static func mouseRelease(button: UInt8, buttons: UInt16) -> Data { mouseButton(type: inputsMouseRelease, button: button, buttons: buttons) }

    private static func mouseButton(type: UInt16, button: UInt8, buttons: UInt16) -> Data {
        var p = Data([button])
        p.appendLE(buttons)
        return frame(type: type, payload: p)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) }
    }

    /// Little-endian reads relative to startIndex (works on slices).
    func u16(at offset: Int) -> UInt16 {
        let i = startIndex + offset
        return UInt16(self[i]) | UInt16(self[i + 1]) << 8
    }

    func u32(at offset: Int) -> UInt32 {
        let i = startIndex + offset
        return UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
}
