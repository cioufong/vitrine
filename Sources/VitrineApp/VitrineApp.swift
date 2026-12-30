import SwiftUI
import VitrineCore
import VitrineVZ
import VitrineAgentHost

@main
struct VitrineApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = AppModel()

    init() {
        // Broken pipes (ssh exiting early, guest agent dropping) must surface as errors, not kill the app.
        signal(SIGPIPE, SIG_IGN)
        // Run locks taken by this process say "app", so vitrinectl asks us instead of signalling.
        VMBundle.processRole = .app
    }

    var body: some Scene {
        Window("Control Center", id: "control-center") {
            ControlCenterView()
                .environmentObject(model)
                .onAppear { model.autoStartIfNeeded() }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 420, height: 480)
        .commands { VitrineCommands(model: model) }

        Window("Installation Assistant", id: "assistant") {
            InstallationAssistantView().environmentObject(model)
        }
        .windowResizability(.contentSize)
        // Without this it opens at its least height. The 100 only have to cover the title bar: SwiftUI cuts
        // the window to the content's largest height, and AssistantWindow.fit to the screen.
        .defaultSize(width: AssistantWindow.width, height: AssistantWindow.height + 100)

        Window("Software Update", id: "update") { UpdateView() }
            .windowResizability(.contentSize)

        WindowGroup(UIName.configuration.text(), id: "config", for: String.self) { $path in
            if let path {
                ConfigurationView(bundle: VMBundle(url: URL(fileURLWithPath: path))).environmentObject(model)
            }
        }
        .windowResizability(.contentMinSize)

        WindowGroup("Virtual Machine", id: "vm", for: String.self) { $path in
            if let path {
                VMWindowView(bundle: VMBundle(url: URL(fileURLWithPath: path))).environmentObject(model)
            }
        }
        .windowToolbarStyle(.unifiedCompact)

        Settings {
            SettingsView()
        }

        MenuBarExtra {
            StatusMenu().environmentObject(model)
        } label: {
            Image(systemName: model.coherenceActive.isEmpty ? "square.on.square" : "square.on.square.fill")
                // There from the launch on, also when the Control Center isn't.
                .modifier(WindowOpener(model: model))
        }
    }
}

/// Focused VM (bundle path) of the key VM window, for the Actions/View menus.
struct FocusedVMKey: FocusedValueKey { typealias Value = String }
extension FocusedValues {
    var focusedVM: String? {
        get { self[FocusedVMKey.self] }
        set { self[FocusedVMKey.self] = newValue }
    }
}

struct VitrineCommands: Commands {
    @ObservedObject var model: AppModel
    @FocusedValue(\.focusedVM) var focusedVM
    @Environment(\.openWindow) private var openWindow
    @AppStorage(VMStatusBar.visibilityKey) private var showStatusBar = true

    var bundle: VMBundle? { focusedVM.map { VMBundle(url: URL(fileURLWithPath: $0)) } }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New…") { openWindow(id: "assistant") }.keyboardShortcut("n")
            Button("Import…") {
                // The import sheet lives on the Control Center, which may be closed.
                openWindow(id: "control-center")
                model.chooseImportSource()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
        }
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                openWindow(id: "update")
                Task { await UpdateChecker.shared.check() }
            }
        }
        CommandGroup(replacing: .appTermination) {
            // Not the stock item: AppKit refuses to quit while the import or export sheet is up (see requestQuit).
            Button("Quit Vitrine") { model.requestQuit() }.keyboardShortcut("q")
        }
        CommandGroup(after: .windowArrangement) {
            Button("Control Center") { openWindow(id: "control-center") }.keyboardShortcut("1", modifiers: [.command, .option])
        }
        CommandMenu("Actions") {
            if let b = bundle, let c = model.controller(for: b) {
                let running = c.state == .running || c.state == .paused
                Button(running ? (c.state == .paused ? "Resume" : "Pause") : (c.state == .suspended ? "Resume" : "Start")) {
                    running ? model.togglePause(b) : model.start(b)
                }.keyboardShortcut("p", modifiers: [.command, .control])
                Button("Suspend") { model.suspend(b) }.disabled(!running || c.suspendUnsupportedReason != nil)
                    .help(c.suspendUnsupportedReason == nil ? "" : String(localized: "VMs with 3D acceleration can't be suspended. Shut the VM down instead."))
                Button("Shut Down") { model.stop(b) }.disabled(!running)
                Button("Restart") { model.restart(b) }.disabled(!running)
                Button("Force Stop") { model.stop(b, force: true) }.disabled(!running && !c.hasLiveBackend)
                if c.config.guestOS == .oldMac {
                    Divider()
                    DiscMenuItems(bundle: b, controller: c)
                }
                Divider()
                Button("Take Snapshot…") { model.configTab = .snapshots; openWindow(id: "config", value: b.url.path) }
                    .keyboardShortcut("s", modifiers: [.command, .control])
                Button("Manage Snapshots…") { model.configTab = .snapshots; openWindow(id: "config", value: b.url.path) }
                Divider()
                Menu("Send Key") {
                    ForEach(SendKeyCombo.allCases) { combo in
                        Button(combo.title) { model.sendKeys(combo, to: b) }
                    }
                }
                .disabled(c.state != .running)
                Button("Open Serial Console") { model.openSerialConsole(b) }
                    .disabled(c.state != .running || c.config.guestOS == .macOS)
                Divider()
                if c.config.supportsAgent {
                    Button("Install Vitrine Agent") { model.installAgent(b) }.disabled(c.state != .running)
                }
                if c.config.guestOS == .macOS {
                    Button("Allow Vitrine Agent Control…") { model.allowAgentControl(b) }
                        .disabled(c.state != .running || !(c.agentLacksPermissions || c.agentLacksFullDiskAccess))
                }
                if c.config.supportsAgent {
                    Button("Add Apps to Launchpad") { model.createLaunchers(b) }.disabled(c.state != .running)
                }
                Button("Configure…") { model.configTab = .general; openWindow(id: "config", value: b.url.path) }
                    .keyboardShortcut(",", modifiers: [.command, .shift])
            } else {
                Text("No virtual machine selected")
            }
        }
        CommandMenu(UIName.devicesMenu.text()) {
            if let b = bundle, let c = model.controller(for: b) {
                USBMenuItems(bundle: b, controller: c)
            } else {
                Text("No virtual machine selected")
            }
        }
        CommandGroup(before: .toolbar) {
            // Coherence windows aren't VM windows, so offer "Exit" whenever any VM is in Coherence.
            if bundle == nil, let active = model.coherenceActive.first {
                Button("Exit Seamless Mode") { model.exitCoherence(VMBundle(url: URL(fileURLWithPath: active))) }
                    .keyboardShortcut("c", modifiers: [.command, .control])
                Divider()
            }
            if let b = bundle {
                Button(model.coherenceActive.contains(b.url.path) ? "Exit Seamless Mode" : "Enter Seamless Mode") {
                    model.toggleCoherence(b)
                }
                .keyboardShortcut("c", modifiers: [.command, .control])
                .disabled(model.controller(for: b)?.config.supportsAgent == false)
                Button(model.pictureInPicture.contains(b.url.path) ? "Exit Picture in Picture" : "Enter Picture in Picture") {
                    model.togglePictureInPicture(b)
                }
                .keyboardShortcut("p", modifiers: [.command, .control, .option])
                Button("Toggle Full Screen") { model.toggleFullScreen(b) }
                    .keyboardShortcut("f", modifiers: [.command, .control])
                Button(showStatusBar ? "Hide Status Bar" : "Show Status Bar") { showStatusBar.toggle() }
                    .keyboardShortcut("/")
                Divider()
            }
        }
    }
}

/// Menu bar icon menu: VMs with quick actions .
struct StatusMenu: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Control Center") { openWindow(id: "control-center"); NSApp.activate() }
        Divider()
        ForEach(model.bundles, id: \.self) { b in
            if let c = model.controller(for: b) {
                StatusMenuItem(bundle: b, controller: c)
            }
        }
        Divider()
        Button("New…") { openWindow(id: "assistant"); NSApp.activate() }
        Button("Import…") { openWindow(id: "control-center"); NSApp.activate(); model.chooseImportSource() }
        Button("Quit Vitrine") { model.requestQuit() }
    }
}

private struct StatusMenuItem: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let bundle: VMBundle
    @ObservedObject var controller: VirtualMachineController

    var body: some View {
        Menu("\(bundle.name) — \(controller.state.label)") {
            VMActionsMenu(bundle: bundle, controller: controller, runsElsewhere: model.runsElsewhere(bundle))
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var demo: (SyntheticGuest, CoherenceController)?
    private var guestAppObserver: NSObjectProtocol?
    /// Replaced by tests.
    var replyToTerminate: (Bool) -> Void = { NSApp.reply(toApplicationShouldTerminate: $0) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        guestAppObserver = AppModel.observeGuestAppProxies()
        AppModel.shared?.startUSBMonitor()
        UpdateChecker.shared.start()
        if CommandLine.arguments.contains("--coherence-demo") { startCoherenceDemo() }
        if let i = CommandLine.arguments.firstIndex(of: "--start"), i + 1 < CommandLine.arguments.count {
            let name = CommandLine.arguments[i + 1]
            let coherence = CommandLine.arguments.contains("--coherence")
            Task { @MainActor in await self.autoStart(name: name, coherence: coherence) }
        }
    }

    /// `--start <vm> [--coherence]`: start/resume a VM and optionally enter Coherence once the agent is up.
    @MainActor private func autoStart(name: String, coherence: Bool) async {
        try? await Task.sleep(nanoseconds: 500_000_000)
        guard let model = AppModel.shared, let bundle = try? VMLibrary.find(name),
              let c = model.controller(for: bundle) else { return }
        model.start(bundle)
        guard coherence else { return }
        for _ in 0..<240 {
            if c.state == .running, c.agent?.guestHello != nil, !c.agentLacksDesktop {
                model.enterCoherence(bundle)
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// vitrine://launch URLs from guest app launchers (sent when Vitrine wasn't running), and backups opened in
    /// the Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            // On a cold launch the model may not exist yet.
            for _ in 0..<40 where AppModel.shared == nil { try? await Task.sleep(nanoseconds: 100_000_000) }
            AppModel.shared?.handle(urls: urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Dock icon menu: start or show each VM.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let model = AppModel.shared else { return nil }
        let menu = NSMenu()
        for b in model.bundles {
            guard let c = model.controller(for: b) else { continue }
            let running = c.state == .running || c.state == .paused
            let item = NSMenuItem(title: "\(b.name) — \(c.state.label)", action: #selector(dockVMAction(_:)), keyEquivalent: "")
            item.representedObject = b.url.path
            item.target = self
            item.toolTip = running ? String(localized: "Show") : String(localized: "Start")
            menu.addItem(item)
        }
        return menu
    }

    @MainActor @objc private func dockVMAction(_ item: NSMenuItem) {
        guard let path = item.representedObject as? String, let model = AppModel.shared else { return }
        let b = VMBundle(url: URL(fileURLWithPath: path))
        if let c = model.controller(for: b), c.state != .running && c.state != .paused { model.start(b) }
        if let w = model.displayWindows[path] { w.makeKeyAndOrderFront(nil) }
        NSApp.activate()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model = AppModel.shared else { return .terminateNow }
        // Dock icons go only once quitting is certain (the user may still cancel below).
        let removeDockIcons = { MainActor.assumeIsolated { for b in model.bundles { GuestAppDock.shared.removeAll(b) } } }
        // An import or export under way is stopped (its half-made VM or file removed) before quitting, once the user agrees.
        let transferring = MainActor.assumeIsolated { model.isTransferring }
        if transferring, !MainActor.assumeIsolated({ model.askBeforeStopping() }) { return .terminateCancel }
        guard transferring || !model.liveControllers.isEmpty else { removeDockIcons(); return .terminateNow }
        // VMs with a drive attached can't be suspended safely: ask before shutting them down.
        let blocked = MainActor.assumeIsolated { model.activeControllers.filter { $0.suspendBlocker != nil && !$0.needsShutDownInGuest } }
        if !blocked.isEmpty {
            let alert = NSAlert()
            let names = ListFormatter.localizedString(byJoining: blocked.map(\.bundle.name))
            alert.messageText = String(localized: "USB drives are connected to \(names)")
            alert.informativeText = String(localized: "Vitrine can't suspend a VM while a drive is connected (the guest may not have written everything to it yet). Eject the drive in the guest and disconnect it, or shut the VM down before quitting.")
            alert.addButton(withTitle: String(localized: "Cancel"))
            alert.addButton(withTitle: String(localized: "Shut Down and Quit"))
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        Task { @MainActor in
            if transferring { await model.stopTransfers() }
            let quit = model.liveControllers.isEmpty ? true : await model.prepareVMsForQuit()
            if quit { removeDockIcons() }
            replyToTerminate(quit)
        }
        return .terminateLater
    }

    /// Runs Coherence against a synthetic guest (no VM): two windows cropped from a four-colour
    /// framebuffer, mapped onto the main screen. Useful for checking rendering and input plumbing.
    @MainActor private func startCoherenceDemo() {
        guard let screen = NSScreen.main else { return }
        let guest = SyntheticGuest(widthPoints: Int(screen.frame.width), heightPoints: Int(screen.frame.height),
                                   scale: screen.backingScaleFactor)
        let cc = CoherenceController(session: guest.hostSession, screen: screen)
        guest.hostSession.onStateChange = { state in
            if case .ready = state { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { cc.start() } }
        }
        guest.start()
        demo = (guest, cc)
    }
}
