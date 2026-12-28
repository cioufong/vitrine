import AppKit
import Virtualization
import VitrineCore
import VitrineAgentProtocol
import VitrineAgentHost
import VitrineQEMU

/// Screenshots, typing and clicks for Virtualization.framework guests, requested over the control
/// socket (`vitrinectl screenshot|keys|click`, the MCP server). Input goes through the display view
/// as virtual USB keyboard and pointer events, so it works without a guest agent: at login screens,
/// in installers and in guests that never granted Accessibility access.
extension VirtualMachineController {
    func handleAutomation(_ request: VMControl.Request) async throws -> VMControl.Response {
        // The client gives up after `automationTimeout`; finish (or refuse) input before then.
        let deadline = Date().addingTimeInterval(VMControl.automationTimeout - 2)
        guard state == .running else { throw VitrineError.invalidConfig("\(bundle.name) isn't running") }
        if let qemu {
            return try await handleQEMUDisplayRequest(request, qemu: qemu, deadline: deadline)
        }
        switch request.op {
        case .screenshot:
            let view = try automationView()
            guard let path = request.paths?.first else { throw VitrineError.invalidConfig("no output path") }
            // A display that has just been presented needs a moment for its first frame.
            for attempt in 0..<30 {
                do {
                    let size = try view.screenshot(to: URL(fileURLWithPath: path))
                    return VMControl.Response(ok: true, width: Int(size.width), height: Int(size.height))
                } catch where attempt < 29 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            throw VitrineError.unsupported("the guest display has no frame yet")
        case .sample:
            guard let x = request.x, let y = request.y, let w = request.width, let h = request.height, w > 0, h > 0 else {
                throw VitrineError.invalidConfig("sample needs x, y, width and height")
            }
            return VMControl.Response(ok: true, color: try automationView().meanColor(in: CGRect(x: x, y: y, width: w, height: h)))
        case .keys:
            let chords = request.chords ?? []
            guard chords.count <= VMControl.maxKeyChords else {
                throw VitrineError.invalidConfig("\(chords.count) keys are more than \(VMControl.maxKeyChords) at once; send them in parts")
            }
            // The view is looked up once it's this request's turn: the queue wait may have replaced it.
            let run = virtualMachine
            try await automationInput.run(until: deadline) { [self] in
                try stillRunning(run)
                try await automationInputView(until: deadline).type(chords, until: deadline)
            }
            return VMControl.Response(ok: true)
        case .pointer:
            guard let x = request.x, let y = request.y else { throw VitrineError.invalidConfig("no coordinates") }
            let run = virtualMachine
            try await automationInput.run(until: deadline) { [self] in
                try stillRunning(run)
                let view = try await automationInputView(until: deadline)
                if let sink = automationSink, sink.view === view, let size = view.guestPixelSize {
                    let scale = NSScreen.main?.backingScaleFactor ?? 2
                    sink.setViewSize(CGSize(width: size.width / scale, height: size.height / scale))
                }
                try await view.pointer(x: x, y: y, button: request.button, clicks: request.clicks ?? 1)
            }
            return VMControl.Response(ok: true)
        default:
            throw VitrineError.unsupported("not an automation request")
        }
    }

    /// A QEMU guest's screenshot or resize, for a 3D VM only: this process holds its one SPICE
    /// connection. Keys and clicks still go over QMP from `vitrinectl` (`input-send-event` works with
    /// any display), as do VNC VMs' screenshots (`screendump`). Whether this run is 3D is decided by
    /// the config it was started with, not the saved one.
    private func handleQEMUDisplayRequest(_ request: VMControl.Request, qemu: QEMUMachine, deadline: Date) async throws -> VMControl.Response {
        guard qemu.config.display.acceleration3D, request.op == .screenshot || request.op == .displaySize else {
            throw VitrineError.unsupported("QEMU guests are driven over QMP (vitrinectl talks to QEMU directly)")
        }
        guard let display = qemu.display else { throw VitrineError.unsupported("\(bundle.name)'s display isn't connected") }
        if request.op == .screenshot {
            guard let path = request.paths?.first else { throw VitrineError.invalidConfig("no output path") }
            let (w, h) = try await QEMUOwnerDisplay.screenshot(display, to: URL(fileURLWithPath: path))
            return VMControl.Response(ok: true, width: w, height: h)
        }
        guard let w = request.width, let h = request.height else { throw VitrineError.invalidConfig("displaySize needs width and height") }
        let (nw, nh) = try await resizeQEMU3DDisplay(display, width: w, height: h, deadline: deadline)
        return VMControl.Response(ok: true, width: nw, height: nh)
    }

    /// Resizes this VM's QEMU display and returns its size afterwards: a 3D VM's through its own
    /// SPICE connection (see `QEMUOwnerDisplay.resize`), a VNC VM's through a second VNC connection.
    /// Failures are written to the VM's log too.
    public func resizeQEMUDisplay(width: Int, height: Int) async throws -> (Int, Int) {
        do {
            guard state == .running, let qemu else { throw VitrineError.invalidConfig("\(bundle.name) isn't running") }
            guard qemu.config.display.acceleration3D else {
                return try await QEMUMachine.setDisplaySize(bundle: bundle, width: width, height: height)
            }
            guard let display = qemu.display else { throw VitrineError.unsupported("\(bundle.name)'s display isn't connected") }
            return try await resizeQEMU3DDisplay(display, width: width, height: height,
                                                 deadline: Date().addingTimeInterval(VMControl.automationTimeout - 2))
        } catch {
            log.write("display resize to \(width)x\(height) failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// One resize at a time, queued with the display input: each waits for the guest's answer.
    /// Whether it goes through the agent is decided at its turn (the agent may have come or gone).
    private func resizeQEMU3DDisplay(_ display: GuestDisplayConnection, width: Int, height: Int, deadline: Date) async throws -> (Int, Int) {
        var size = (0, 0)
        try await automationInput.run(until: deadline) { [self] in
            let routed = agentRoutedDisplay.map { $0 === display } ?? false
            size = try await QEMUOwnerDisplay.resize(display, width: width, height: height,
                                                     guestOS: qemu?.config.guestOS ?? config.guestOS,
                                                     routedThroughAgent: routed, vmName: bundle.name)
        }
        return size
    }

    /// Types `request.text` through the guest agent (both backends). The agent injects it as text,
    /// so any character arrives whatever the guest's keyboard layout, but only into a logged-in
    /// session the agent runs in. An agent that may not inject input (macOS without Accessibility)
    /// gets the text pasted instead, see `pasteText`. Queued with the display input so the two
    /// don't interleave, and answered once the guest has typed it, so what is sent next (Return)
    /// comes after it.
    func handleAgentText(_ request: VMControl.Request) async throws -> VMControl.Response {
        guard state == .running else { throw VitrineError.invalidConfig("\(bundle.name) isn't running") }
        let text = request.text ?? ""
        let deadline = Date().addingTimeInterval(VMControl.textTimeout(text) - 2)
        guard text.count <= VMControl.maxKeyChords else {
            throw VitrineError.invalidConfig("\(text.count) characters are more than \(VMControl.maxKeyChords) at once; send them in parts")
        }
        guard let events = KeyEvent.typing(text) else {
            throw VitrineError.invalidConfig("the text has control characters other than newline and tab")
        }
        let pieces = PastedText.pieces(text)
        var via = "agent"
        try await automationInput.run(until: deadline) { [self] in
            guard state == .running, let agent, let hello = agent.guestHello else {
                throw VitrineError.unsupported("\(bundle.name)'s guest agent isn't connected (it may still be starting, or nobody is logged in)")
            }
            if hello.capabilities.contains("input") {
                try await AgentTyping.type(events, through: agent, until: deadline)
                return
            }
            guard !agentLacksDesktop else {
                throw VitrineError.unsupported("nobody is logged in to a desktop in \(bundle.name), which the guest agent needs to type")
            }
            // The macOS agent only offers input once it may post events (Accessibility), which only
            // a person can allow. It can still set the clipboard, and ⌘V needs no permission.
            guard qemu == nil, hello.capabilities.contains("clipboard") else {
                throw VitrineError.unsupported("\(bundle.name)'s guest agent doesn't take input")
            }
            guard pieces.count(where: \.isText) <= PastedText.maxRuns else {
                throw VitrineError.invalidConfig("pasting takes about a second per line; send at most \(PastedText.maxRuns) lines at once")
            }
            try await pasteText(pieces, through: agent, until: deadline)
            via = "paste"
        }
        return VMControl.Response(ok: true, via: via)
    }

    /// Pastes text into whatever has focus: each run of it through the guest clipboard and ⌘V on
    /// the VM's keyboard, newlines and tabs as the Return and Tab keys (a pasted newline doesn't
    /// run a shell command). With clipboard sharing on and the VM's window focused, the guest
    /// clipboard then gets the Mac's content back, which it held before; otherwise the pasted text
    /// stays on it.
    private func pasteText(_ pieces: [PastedText.Piece], through agent: AgentSession, until deadline: Date) async throws {
        let view = try await automationInputView(until: deadline)
        for piece in pieces {
            switch piece {
            case .key(let key):
                try await view.type([[key]], until: deadline)
            case .text(let s):
                let content = ClipboardContent(items: [.init(type: NSPasteboard.PasteboardType.string.rawValue, data: Data(s.utf8))])
                guard agent.send(.clipboard(content)) else { throw VitrineError.backend("the guest agent disconnected while pasting") }
                try await Task.sleep(nanoseconds: 300_000_000) // the agent sets its pasteboard before ⌘V arrives
                try await view.type([["meta_l", "v"]], until: deadline)
                try await Task.sleep(nanoseconds: 500_000_000) // the app reads the pasteboard while handling ⌘V
            }
        }
        // Only to a focused VM: a background VM never gets the Mac clipboard.
        if clipboardGate.allowsSending, let shared = pasteboard?.snapshot() { _ = agent.send(.clipboard(shared)) }
    }

    /// Input queued behind other input belongs to the run that accepted it: a VM stopped and started
    /// again meanwhile is at a new boot or login screen the input wasn't meant for.
    private func stillRunning(_ run: VZVirtualMachine?) throws {
        guard let run, virtualMachine === run, state == .running else {
            throw VitrineError.invalidConfig("\(bundle.name) stopped before this input's turn")
        }
    }

    /// `automationView` once it takes input: one just made drops keys and clicks until it has shown
    /// the guest's first frame. A display that stays without one (a guest still booting) gets the
    /// input after `firstFrameTimeout` all the same, but none does after `deadline`, when the client
    /// has given up.
    private func automationInputView(until deadline: Date) async throws -> GuestDisplayView {
        let run = virtualMachine
        let latest = Date().addingTimeInterval(Self.firstFrameTimeout)
        while true {
            try stillRunning(run)
            guard Date() < deadline else { throw VitrineError.backend("the guest display took too long to appear") }
            // Looked up again each time: opening the VM's window replaces the invisible one.
            let view = try automationView()
            if Thumbnailer.surface(in: view) != nil || Date() >= latest { return view }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    nonisolated static let firstFrameTimeout: TimeInterval = 3

    /// The view presenting the guest: the owner's (window or seamless sink) if it has one, else an
    /// invisible sink made for automation, closed again once the owner presents the VM itself.
    func automationView() throws -> GuestDisplayView {
        guard let vm = virtualMachine else { throw VitrineError.invalidConfig("\(bundle.name) isn't running") }
        if let v = displayViewProvider?(), v.window != nil, v.virtualMachine === vm {
            automationSink?.close()
            automationSink = nil
            return v
        }
        if let sink = automationSink { return sink.view }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            throw VitrineError.unsupported("no display to present \(bundle.name) on (is anyone logged in?)")
        }
        // `vitrinectl run` without --gui may not own windows; an accessory app may, without a Dock icon.
        if NSApp.activationPolicy() == .prohibited { NSApp.setActivationPolicy(.accessory) }
        let sink = DisplaySink(virtualMachine: vm, screen: screen)
        automationSink = sink
        return sink.view
    }
}

/// Screenshots and resizes of a QEMU display by the process holding its connection (for a 3D VM,
/// the only SPICE client spice-server allows: QMP `screendump` is black in GL mode).
@MainActor
enum QEMUOwnerDisplay {
    /// How long a resize waits for the guest to change its display.
    nonisolated static let resizeTimeout: TimeInterval = 10
    /// Through the agent: how long a changed size must hold to be the guest's answer.
    nonisolated static let agentModeSettleTime: TimeInterval = 0.5

    /// Writes the display as PNG; a display that has just started gets a moment for its first frame.
    static func screenshot(_ display: GuestDisplayConnection, to url: URL, attempts: Int = 30,
                           retryInterval: UInt64 = 100_000_000) async throws -> (Int, Int) {
        for attempt in 0..<attempts {
            do { return try display.writePNG(to: url) } catch where attempt < attempts - 1 {
                try? await Task.sleep(nanoseconds: retryInterval)
            }
        }
        throw VitrineError.unsupported("the guest display has no frame yet")
    }

    /// Asks the guest for `width`×`height` and waits up to `timeout` for its display to take that
    /// size (what `onResize` reports; polled, as the window's view owns that callback). A guest that
    /// settles on another size instead: that size, if it changed by the deadline (never 0x0).
    /// SPICE passes the request on through the guest agent only (spice-vdagent) and keeps it until
    /// one connects. So a request that times out is withdrawn by asking for the size the display
    /// kept, and so is a request for the current size sent, not skipped: either replaces an earlier
    /// pending one, which an agent starting later would otherwise apply.
    /// `routedThroughAgent`: a Windows guest's Vitrine agent takes the request (SetDisplayMode) and
    /// switches to its closest mode, rarely the size asked for, so a size that changed from the
    /// start and held for `agentModeSettleTime` is the answer; one that never changed kept its
    /// closest mode (the route exists only with the agent's capability), so that size is the answer
    /// too. `guestOS` (and `vmName`) pick the fix the error names.
    static func resize(_ display: GuestDisplayConnection, width: Int, height: Int,
                       timeout: TimeInterval = resizeTimeout, guestOS: VMConfig.GuestOS = .linux,
                       routedThroughAgent: Bool = false, vmName: String? = nil) async throws -> (Int, Int) {
        guard width > 0, height > 0 else { throw VitrineError.invalidConfig("\(width)x\(height) isn't a display size") }
        // spice-vdagent rounds a width down to a multiple of 8 (VESA CVT) and, for one QEMU offers unrounded,
        // makes a mode of its own that freezes the display (see `SPICEClient.flushResizeLocked`).
        func takenWidth(_ w: Int) -> Int { routedThroughAgent || w < 8 ? w : w & ~7 }
        let width = takenWidth(width)
        let start = (display.width, display.height)
        guard display.supportsResize else { throw VitrineError.unsupported("this VM's display can't be resized") }
        display.requestDesktopSize(width: width, height: height)
        if start == (width, height) { return start }
        let deadline = Date().addingTimeInterval(timeout)
        var seen = start, seenSince = Date()
        do {
            while Date() < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
                let now = (display.width, display.height)
                if now == (width, height) { return (width, height) }
                guard routedThroughAgent else { continue }
                if now != seen {
                    seen = now; seenSince = Date()
                } else if now != start, now.0 > 0, now.1 > 0, Date().timeIntervalSince(seenSince) >= agentModeSettleTime {
                    return now
                }
            }
        } catch {
            withdraw(display, keeping: (takenWidth(start.0), start.1))
            throw error
        }
        let now = (display.width, display.height)
        if now != start, now.0 > 0, now.1 > 0 { return now }
        withdraw(display, keeping: (takenWidth(start.0), start.1))
        if routedThroughAgent, start.0 > 0, start.1 > 0 { return start }
        throw VitrineError.unsupported("the display stayed \(start.0)x\(start.1): " + resizeFix(guestOS: guestOS, vmName: vmName))
    }

    /// What a guest needs for its 3D display to follow a resize.
    nonisolated static func resizeFix(guestOS: VMConfig.GuestOS, vmName: String? = nil) -> String {
        guestOS == .windows
            ? "resizing a 3D VM needs the Vitrine agent 0.5 or later in Windows (update it with `vitrinectl agent install \(vmName ?? "<vm>")`)"
            : "resizing a 3D VM needs spice-vdagent running in the guest"
    }

    /// Replaces a request still pending in the client with the size the display has (a 0x0 display
    /// has none to ask for; the client ignores such a request).
    private static func withdraw(_ display: GuestDisplayConnection, keeping size: (Int, Int)) {
        if size.0 > 0, size.1 > 0 { display.requestDesktopSize(width: size.0, height: size.1) }
    }
}

/// Runs keyboard and pointer operations one at a time. The control server handles each request in
/// its own main-actor task, and those interleave at every `await`: two typing requests would mix
/// their characters, and a click could land between another's pointer move and button press.
@MainActor
final class AutomationInputQueue {
    private var tail: Task<Void, Never>?

    /// Runs `body` after every operation queued before it; refuses it if that wait outlasts `deadline`.
    func run(until deadline: Date, _ body: @escaping @MainActor () async throws -> Void) async throws {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            guard Date() < deadline else {
                throw VitrineError.backend("waited too long for earlier keyboard or mouse input to this VM to finish; try again")
            }
            try await body()
        }
        tail = Task { @MainActor in _ = try? await task.value }
        try await task.value
    }
}

/// Types through an agent that takes input, a part at a time.
@MainActor
enum AgentTyping {
    /// Code points before waiting for the guest. An agent answers no pings while it types, so a long
    /// text sent at once would look like a guest that stopped responding.
    static let scalarsPerPart = 32

    /// The events (a press and a release per character) cut into parts of about `scalarsPerPart`,
    /// never between a press and its release. An emoji can be many code points, each typed on its own.
    static func parts(_ events: [KeyEvent]) -> [Range<Int>] {
        var parts: [Range<Int>] = [], start = 0, scalars = 0
        for i in stride(from: 0, to: events.count, by: 2) {
            scalars += max(1, events[i].text.unicodeScalars.count)
            let end = min(i + 2, events.count)
            if scalars >= scalarsPerPart || end == events.count {
                parts.append(start..<end)
                (start, scalars) = (end, 0)
            }
        }
        return parts
    }

    /// Returns once the guest has typed everything.
    static func type(_ events: [KeyEvent], through agent: AgentSession, until deadline: Date) async throws {
        for part in parts(events) {
            guard Date() < deadline else { throw tooSlow(part.lowerBound, of: events.count) }
            for event in events[part] where !agent.send(.key(event)) {
                throw VitrineError.backend("the guest agent disconnected while typing")
            }
            guard await agent.flush(until: deadline) else {
                guard agent.isReady else { throw VitrineError.backend("the guest agent disconnected while typing") }
                throw tooSlow(part.lowerBound, of: events.count)
            }
        }
    }

    private static func tooSlow(_ typed: Int, of all: Int) -> VitrineError {
        .backend("the guest agent is typing too slowly or was restarted: only the first \(typed / 2) of \(all / 2) characters are known to be typed")
    }
}

/// Text to paste, cut into runs of text and the Return and Tab keys between them.
enum PastedText {
    enum Piece: Equatable {
        case text(String)
        /// A QEMU key name (`KeyNames`).
        case key(String)
        var isText: Bool { if case .text = self { return true } else { return false } }
    }

    /// Runs one request may paste: each takes about 0.8 s, within `VMControl.automationTimeout`.
    static let maxRuns = 20

    static func pieces(_ text: String) -> [Piece] {
        var pieces: [Piece] = [], run = ""
        for ch in text {
            let key: String?
            switch ch {
            case "\n", "\r", "\r\n": key = "ret"
            case "\t": key = "tab"
            default: key = nil
            }
            guard let key else { run.append(ch); continue }
            if !run.isEmpty { pieces.append(.text(run)); run = "" }
            pieces.append(.key(key))
        }
        if !run.isEmpty { pieces.append(.text(run)) }
        return pieces
    }
}
