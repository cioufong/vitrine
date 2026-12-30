import SwiftUI
import AppKit
import Combine
import VitrineCore
import VitrineVZ
import VitrineAgentHost
import VitrineAgentProtocol
import VitrineQEMU
import Virtualization

/// App-wide state: the VM library, live controllers, and Coherence sessions.
@MainActor
final class AppModel: ObservableObject {
    @Published var bundles: [VMBundle] = []
    @Published var selection: VMBundle?
    /// Setting it shows the alert at once, on whichever window is in front (not only the Control
    /// Center, which may be closed while the user works in a VM window).
    var alert: AlertItem? {
        didSet { if let alert { showAlert(alert) } }
    }
    /// Tests look at the alert, the question before quitting and the end here instead.
    lazy var showAlert: (AlertItem) -> Void = { [weak self] in self?.present($0) }
    lazy var askBeforeStopping: () -> Bool = { [weak self] in self?.confirmStoppingTransfer() ?? true }
    var terminate: () -> Void = { NSApp.terminate(nil) }
    @Published var configTab: ConfigTab = .general
    /// Bundle paths currently in Coherence mode.
    @Published var coherenceActive: Set<String> = []
    /// VMs the user put in Coherence: if the agent reconnects (guest reboot, agent update) Coherence
    /// resumes automatically instead of silently ending.
    private var coherenceDesired: Set<String> = []

    private var controllers: [String: VirtualMachineController] = [:]
    private var coherence: [String: CoherenceController] = [:]
    private var sinks: [String: DisplaySink] = [:]
    private var coherenceSessions: [String: AgentSession] = [:]
    /// Window frames saved while in Picture in Picture.
    private var pipSavedFrames: [String: NSRect] = [:]
    @Published var pictureInPicture: Set<String> = []
    /// Display windows by bundle path, captured by WindowAccessor so Coherence can hide them.
    var displayWindows: [String: NSWindow] = [:]
    /// Opens a VM's display window (SwiftUI's openWindow, handed over by the Control Center) for
    /// code outside views, such as vitrine://show.
    var openVMWindow: ((String) -> Void)?
    /// The same for the Control Center, for a backup opened in the Finder.
    var openControlCenter: (() -> Void)? {
        didSet {
            guard openControlCenter != nil, let url = fileToImport else { return }
            fileToImport = nil
            // Set while the Control Center appears: it can't show a sheet or open itself before that is over.
            DispatchQueue.main.async { MainActor.assumeIsolated { self.handle(url: url) } }
        }
    }
    /// Opened in the Finder before `openControlCenter` was there.
    var fileToImport: URL?
    private var subscriptions: [String: AnyCancellable] = [:]
    /// Pending app-catalog requests by bundle path (see createLaunchers).
    var catalogWaiters: [String: (AppCatalog) -> Void] = [:]
    /// The import under way (File ▸ Import…, or a drop on the Control Center), if any.
    let importSession: VMImportSession
    /// The export under way (Export… in a VM's menu), if any. Never together with an import.
    let exportSession: VMExportSession

    /// The VMs being moved to QEMU.
    let qemuConversions = QEMUConversions()

    /// The VMs being moved to other folders.
    let moves = VMMoves()
    /// Moved VMs that can't be found now.
    @Published private(set) var unavailable: [UnavailableVM] = []
    /// Moves that were cut short and can't be finished yet.
    @Published var moveProblems: [VMMove.Leftover] = []
    /// VMs that are copied in full, by path: a clone of one on another disk.
    @Published private(set) var cloning: [String: BackupCancellation] = [:]

    /// VMs that another process (vitrinectl) runs, by path, as far as the Control Center's cards have seen.
    @Published private(set) var runningElsewhere: Set<String> = []

    func runsElsewhere(_ bundle: VMBundle) -> Bool { runningElsewhere.contains(bundle.url.path) }

    func setRunsElsewhere(_ bundle: VMBundle, _ runs: Bool) {
        guard runs != runsElsewhere(bundle) else { return }
        if runs { runningElsewhere.insert(bundle.url.path) } else { runningElsewhere.remove(bundle.url.path) }
    }

    /// An import, an export or a move to QEMU runs that quitting would stop.
    var isTransferring: Bool { importSession.isBusy || exportSession.isBusy || qemuConversions.isBusy || moves.isBusy || !cloning.isEmpty }

    /// Asks before what is under way is thrown away by quitting. True to go ahead.
    private func confirmStoppingTransfer() -> Bool {
        if qemuConversions.isBusy {
            guard Self.confirmStoppingMove() else { return false }
            if !importSession.isBusy, !exportSession.isBusy, !moves.isBusy, cloning.isEmpty { return true }
        }
        if moves.isBusy || !cloning.isEmpty {
            guard moves.isBusy ? Self.confirmStoppingMove(String(localized: "A virtual machine is being moved")) : Self.confirmStoppingClone() else { return false }
            if !importSession.isBusy, !exportSession.isBusy { return true }
        }
        guard exportSession.isBusy else { return Self.confirmStoppingImport() }
        let alert = NSAlert()
        alert.messageText = String(localized: "“\(exportSession.bundle?.name ?? "")” is being exported")
        alert.informativeText = String(localized: "Quitting stops the export and removes the unfinished backup. The virtual machine is not changed.")
        alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
        alert.addButton(withTitle: String(localized: "Stop Export and Quit"))
        alert.alertStyle = .warning
        NSApp.activate()
        return alert.runModal() != .alertFirstButtonReturn
    }

    /// Stops them and waits until the engine has cleaned up.
    func stopTransfers() async {
        await importSession.cancelAndWait()
        await exportSession.cancelAndWait()
        await qemuConversions.cancelAndWait()
        await moves.cancelAndWait()
        for cancellation in cloning.values { cancellation.cancel() }
        while !cloning.isEmpty { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    private static func confirmStoppingMove(_ title: String = String(localized: "A virtual machine is being moved to QEMU")) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = String(localized: "Quitting stops the move. The virtual machine stays as it was.")
        alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
        alert.addButton(withTitle: String(localized: "Stop Move and Quit"))
        alert.alertStyle = .warning
        NSApp.activate()
        return alert.runModal() != .alertFirstButtonReturn
    }

    private static func confirmStoppingClone() -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "A virtual machine is being cloned")
        alert.informativeText = String(localized: "Quitting stops cloning and removes the unfinished clone. The original is not changed.")
        alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
        alert.addButton(withTitle: String(localized: "Stop Cloning and Quit"))
        alert.alertStyle = .warning
        NSApp.activate()
        return alert.runModal() != .alertFirstButtonReturn
    }

    private static func confirmStoppingImport() -> Bool {
        let alert = NSAlert()
        alert.messageText = String(localized: "A virtual machine is being imported")
        alert.informativeText = String(localized: "Quitting stops the import and removes the partly imported virtual machine. The original is not changed.")
        alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
        alert.addButton(withTitle: String(localized: "Stop Import and Quit"))
        alert.alertStyle = .warning
        NSApp.activate()
        return alert.runModal() != .alertFirstButtonReturn
    }

    /// Quit from the menus. AppKit refuses to quit while a window shows a sheet, before the app
    /// delegate is asked, so with the import sheet up Quit did nothing at all. Here the import or export is
    /// settled first (asking if one is running) and its sheet closed; then the app quits as usual.
    func requestQuit() {
        guard importSession.isActive || exportSession.isActive else { terminate(); return }
        if isTransferring, !askBeforeStopping() { return }
        Task { @MainActor in
            await stopTransfers()
            for _ in 0..<100 where isTransferring { try? await Task.sleep(nanoseconds: 50_000_000) }
            importSession.close()
            exportSession.close()
            // The sheet takes a moment to leave its window; quitting before that is refused again.
            for _ in 0..<60 where NSApp?.windows.contains(where: { $0.attachedSheet != nil }) == true {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            // Not from inside this task: quitting with VMs running waits in a nested run loop for
            // work that runs on the main actor, which this task would still be holding.
            RunLoop.main.perform { MainActor.assumeIsolated { self.terminate() } }
        }
    }

    struct AlertItem: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        /// A button besides Cancel, and what it does.
        var action: (title: String, run: () -> Void)? = nil
    }

    /// A sheet on the front titled window, or a dialog of its own when there is none (in seamless
    /// mode every visible window is a borderless guest window).
    private func present(_ item: AlertItem) {
        let a = NSAlert()
        a.messageText = item.title
        a.informativeText = item.message
        if let action = item.action {
            a.addButton(withTitle: action.title)
            a.addButton(withTitle: String(localized: "Cancel"))
        }
        let respond: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn { item.action?.run() }
        }
        func usable(_ w: NSWindow?) -> NSWindow? {
            guard let w, w.isVisible, w.styleMask.contains(.titled), w.attachedSheet == nil else { return nil }
            return w
        }
        if let w = usable(NSApp.keyWindow) ?? usable(NSApp.mainWindow) ?? NSApp.orderedWindows.lazy.compactMap(usable).first {
            a.beginSheetModal(for: w, completionHandler: respond)
        } else {
            NSApp.activate()
            respond(a.runModal())
        }
    }

    private var didAutoStart = false
    /// The app's single model, for AppKit callbacks (quit handling).
    static weak var shared: AppModel?

    /// Bumped whenever thumbnails are refreshed so cards reload their image.
    @Published var thumbnailGeneration = 0
    private var thumbnailTimer: Timer?

    init(importSession: VMImportSession? = nil, exportSession: VMExportSession? = nil) {
        self.importSession = importSession ?? VMImportSession()
        self.exportSession = exportSession ?? VMExportSession()
        Self.recoverLibraryAtLaunch()
        let library = VMLibrary.root
        Task.detached(priority: .utility) {
            // The clones of a moved VM's export are next to it.
            for folder in Set([library] + VMLibrary.movedPackages(in: library).map { $0.deletingLastPathComponent() }) { VMBackup.removeLeftovers(in: folder) }
        }
        refresh()
        AppModel.shared = self
        thumbnailTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshThumbnails() }
        }
        watchLibrary()
        watchVolumes()
        finishMoves()
        watchClipboardFocus()
        self.importSession.onImported = { [weak self] bundle in
            self?.refresh()
            self?.selection = bundle
        }
    }

    /// Before anything starts: ends QEMUs left running by an earlier Vitrine process that died
    /// (taking a bundle's lock does that), and moves VMs whose creation was interrupted (quit or
    /// crash mid-install, Ctrl-C on `vitrinectl create`) to the Trash. VMs another process holds
    /// are left alone.
    static func recoverLibraryAtLaunch() {
        for b in VMLibrary.list(includingInstalling: true) where !b.isLocked {
            if b.isInstalling {
                if let trashed = try? b.trashAbandonedCreation() {
                    NSLog("Vitrine: moved \(b.name), whose creation was interrupted, to the Trash (\(trashed.path))")
                }
            } else if QEMUOrphan.hasRecord(for: b, id: (try? b.loadConfig())?.id) {
                try? b.withExclusiveLock {}
            }
        }
    }

    private var libraryWatch: DispatchSourceFileSystemObject?
    private var pendingCreationCheck = false
    private var focusObservers: [NSObjectProtocol] = []

    /// A VM shares the clipboard only while one of its windows is key in the active app (see
    /// VirtualMachineController.setClipboardFocus). Recomputed from scratch on every key-window or
    /// activation change, a turn of the run loop later, once AppKit has settled the new key window.
    private func watchClipboardFocus() {
        let names: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                                          NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification]
        focusObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.updateClipboardFocus() } }
            }
        }
    }

    func updateClipboardFocus() {
        let key = NSApp?.isActive == true ? NSApp.keyWindow : nil
        for (path, c) in controllers {
            let focused = key.map { $0 === displayWindows[path] || coherence[path]?.owns($0) == true } ?? false
            c.setClipboardFocus(focused)
        }
    }

    /// Re-lists the library when VMs are created, imported or deleted outside the app (vitrinectl).
    private func watchLibrary() {
        let fd = open(VMLibrary.root.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            // Again a moment later: a new bundle's directory appears before its configuration.
            MainActor.assumeIsolated { self?.refresh() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MainActor.assumeIsolated { self?.refresh() } }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        libraryWatch = source
    }

    /// Saves a thumbnail of every visible running VM (live Control Center cards).
    func refreshThumbnails() {
        var changed = false
        for (path, window) in displayWindows where window.isVisible {
            guard let c = controllers[path], c.state == .running, let view = window.contentView else { continue }
            if Thumbnailer.save(from: view, to: c.bundle.thumbnailURL) { changed = true }
        }
        if changed { thumbnailGeneration += 1 }
    }

    /// Thumbnail right before the display goes away (suspend / shut down).
    func captureThumbnail(_ bundle: VMBundle) {
        if let view = displayWindows[bundle.url.path]?.contentView, Thumbnailer.save(from: view, to: bundle.thumbnailURL) {
            thumbnailGeneration += 1
        }
    }

    /// VMs that are running or paused.
    var activeControllers: [VirtualMachineController] {
        controllers.values.filter { $0.state == .running || $0.state == .paused }
    }

    /// VMs with a live backend, including ones mid-transition (starting, suspending, stopping).
    var liveControllers: [VirtualMachineController] {
        controllers.values.filter {
            $0.qemu != nil || $0.virtualMachine != nil || ![.stopped, .suspended, .error].contains($0.state)
        }
    }

    /// On quit, suspend every running VM so nothing is powered off mid-write. A VM that can't be
    /// suspended, or doesn't shut down in time, is only shut down or forced off once the user
    /// agreed (QuitSequence). Returns false when the user chose to keep Vitrine open.
    func prepareVMsForQuit() async -> Bool {
        for c in activeControllers { captureThumbnail(c.bundle) }
        for key in coherenceActive { exitCoherence(VMBundle(url: URL(fileURLWithPath: key)), takeKey: false) }
        // Let in-flight transitions (a suspend already saving, a VM still booting) settle first.
        let settle = Date().addingTimeInterval(120)
        // (.error with a live backend is not a transition: nothing will settle it but a forced stop.)
        while liveControllers.contains(where: { ![.running, .paused, .error].contains($0.state) }), Date() < settle {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        // A VM left in .error by a failed suspend still runs: its suspend and shutdown fail, so
        // the user is asked before it is forced off.
        let targets = activeControllers + liveControllers.filter { $0.state == .error }
        let quit = await QuitSequence.run(targets) { question in
            NSApp.activate()
            return Self.askWhileQuitting(question)
        }
        guard quit else { return false }
        // Never leave a backend running behind a quitting app (a VM stuck starting or stopping).
        // One that macOS didn't turn off ends with Vitrine.
        for c in liveControllers where c.runProblem != .didNotStop {
            c.note("still \(c.state) when Vitrine quit; forced off")
            await c.forceStop()
        }
        return true
    }

    private static func askWhileQuitting(_ question: QuitQuestion) -> Bool {
        let alert = NSAlert()
        switch question {
        case .suspendFailed(let failures):
            let names = ListFormatter.localizedString(byJoining: failures.map(\.name))
            alert.messageText = String(localized: "Couldn't suspend \(names)")
            let reasons = failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n")
            alert.informativeText = reasons + "\n\n" + String(localized: "Shut it down before quitting (like choosing Shut Down inside the VM), or keep Vitrine open and try again.")
            alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
            alert.addButton(withTitle: String(localized: "Shut Down and Quit"))
        case .onlyForceLeft(let failures):
            let names = ListFormatter.localizedString(byJoining: failures.map(\.name))
            alert.messageText = String(localized: "Couldn't suspend \(names)")
            alert.informativeText = failures.map { "\($0.name): \($0.reason)" }.joined(separator: "\n") + "\n\n"
                + String(localized: "Vitrine can't shut an old Mac down. Keep Vitrine open and choose Shut Down in the menu inside the virtual machine. Forcing it off is like pulling the power cord: what isn't saved is lost, and its disk can be damaged.")
            alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
            alert.addButton(withTitle: String(localized: "Force Off and Quit"))
        case .didNotShutDown(let names):
            alert.messageText = String(localized: "\(ListFormatter.localizedString(byJoining: names)) didn't shut down")
            alert.informativeText = String(localized: "Forcing it off is like pulling the power cord: anything not yet saved inside the VM is lost.")
            alert.addButton(withTitle: String(localized: "Keep Vitrine Open"))
            alert.addButton(withTitle: String(localized: "Force Off and Quit"))
        }
        alert.alertStyle = .warning
        return alert.runModal() == .alertSecondButtonReturn
    }

    func refresh() {
        try? FileManager.default.createDirectory(at: VMLibrary.root, withIntermediateDirectories: true)
        bundles = VMLibrary.list()
        let away = VMLibrary.unavailable()
        if away != unavailable { unavailable = away }
        // A VM removed outside the app is forgotten, so that its open windows close (UnavailableVMView).
        let live = Set(liveControllers.map(ObjectIdentifier.init))
        controllers = controllers.filter { live.contains(ObjectIdentifier($0.value)) || !$0.value.bundle.isMissing }
        for b in bundles { controllers[b.url.path]?.reloadConfig() }
        // A VM being created (by vitrinectl, say) appears once its marker goes, which the library
        // watcher doesn't see (it is inside the bundle): look again while one is in progress.
        if !pendingCreationCheck, VMLibrary.list(includingInstalling: true).contains(where: \.isInstalling) {
            pendingCreationCheck = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                MainActor.assumeIsolated {
                    self?.pendingCreationCheck = false
                    self?.refresh()
                }
            }
        }
        if let sel = selection, !bundles.contains(sel) { selection = nil }
    }

    /// Starts VMs marked "Start when Vitrine opens" (once per launch).
    func autoStartIfNeeded() {
        guard !didAutoStart else { return }
        didAutoStart = true
        for b in bundles where (try? b.loadConfig())?.features.startWithVitrine == true && b.runningPID() == nil {
            start(b)
        }
    }

    /// Applies the VM's "when window is closed" option.
    func windowClosed(_ bundle: VMBundle) {
        guard let c = controllers[bundle.url.path], c.state == .running || c.state == .paused,
              !coherenceActive.contains(bundle.url.path) else { return }
        switch c.config.features.closeAction {
        case .suspend where c.config.features.disposable: stop(bundle) // its state is discarded anyway
        case .suspend: suspend(bundle, shuttingDownIfBlocked: true)
        case .shutDown: stop(bundle)
        case .keepRunning: break
        case .ask:
            let alert = NSAlert()
            alert.messageText = String(localized: "“\(bundle.name)” is still running")
            alert.informativeText = String(localized: "What do you want to do with the virtual machine?")
            // A 3D VM can't be suspended: offer only what it can do.
            let canSuspend = c.suspendUnsupportedReason == nil
            if canSuspend { alert.addButton(withTitle: String(localized: "Suspend")) }
            alert.addButton(withTitle: String(localized: "Shut Down"))
            alert.addButton(withTitle: String(localized: "Keep Running"))
            switch (alert.runModal(), canSuspend) {
            case (.alertFirstButtonReturn, true): suspend(bundle, shuttingDownIfBlocked: true)
            case (.alertSecondButtonReturn, true), (.alertFirstButtonReturn, false): stop(bundle)
            default: break
            }
        }
    }

    func restart(_ bundle: VMBundle) {
        guard let c = controllers[bundle.url.path] else { return }
        if c.needsShutDownInGuest { return explainShutDownInGuest(bundle, restart: true) }
        exitCoherence(bundle)
        Task {
            await c.stop()
            do { try await c.start() } catch { report(error, "Could not restart \(bundle.name)") }
        }
    }

    func controller(for bundle: VMBundle) -> VirtualMachineController? {
        if let c = controllers[bundle.url.path] { return c }
        guard let c = try? VirtualMachineController(bundle: bundle) else { return nil }
        controllers[bundle.url.path] = c
        // Its window may already be key (the notification came before the controller existed).
        DispatchQueue.main.async { [weak self] in self?.updateClipboardFocus() }
        // Screenshots and input over the control socket use whichever view presents the guest.
        c.displayViewProvider = { [weak self] in
            guard let self else { return nil }
            if let v = self.vmView(for: bundle) as? GuestDisplayView, v.virtualMachine != nil { return v }
            return self.sinks[bundle.url.path]?.view
        }
        // `vitrinectl stop|suspend` go through the same actions as the UI.
        c.lifecycleRequestHandler = { [weak self] op in
            switch op {
            case .suspend: self?.suspend(bundle)
            case .forceStop: self?.stop(bundle, force: true, confirming: false) // `--force` said so
            default: self?.stop(bundle)
            }
        }
        c.diskLostHandler = { [weak self] in
            guard let self else { return }
            self.alert = .init(title: String(localized: "“\(bundle.name)” was turned off"),
                               message: String(localized: "Its disk was disconnected while it was running. What the virtual machine hadn't saved is lost."))
            self.refresh()
        }
        // Leave Coherence automatically if the VM stops or the agent drops.
        subscriptions[bundle.url.path] = c.objectWillChange.sink { [weak self, weak c] in
            DispatchQueue.main.async {
                guard let self, let c else { return }
                let key = bundle.url.path
                if self.coherenceActive.contains(key), c.state != .running || c.agent == nil
                    || self.coherenceSessions[key] !== c.agent {
                    self.exitCoherence(bundle, userInitiated: false)
                }
                if c.state != .running { self.coherenceDesired.remove(key) }
                if self.coherenceDesired.contains(key), !self.coherenceActive.contains(key),
                   c.state == .running, c.agent?.guestHello != nil, !c.agentLacksDesktop {
                    self.enterCoherence(bundle, userInitiated: false)
                }
            }
        }
        return c
    }

    func report(_ error: Error, _ title: String.LocalizationValue = "Something went wrong") {
        alert = AlertItem(title: String(localized: title), message: VMMoveText.message(for: error))
    }

    // MARK: Lifecycle actions

    func start(_ bundle: VMBundle, recovery: Bool = false, fromDisc: Bool = false) {
        guard let c = controller(for: bundle) else { return }
        Task {
            do { try await c.start(recovery: recovery, fromDisc: fromDisc) } catch { report(error, "Could not start \(bundle.name)") }
        }
    }

    func stop(_ bundle: VMBundle, force: Bool = false, confirming: Bool = true) {
        guard let c = controllers[bundle.url.path] else { return }
        if force, confirming, c.needsShutDownInGuest, c.state == .running || c.state == .paused, !confirmForceStop(bundle) { return }
        if !force, c.needsShutDownInGuest { return explainShutDownInGuest(bundle) }
        captureThumbnail(bundle)
        Task { if force { await c.forceStop() } else { await c.stop() } }
    }

    func suspend(_ bundle: VMBundle, shuttingDownIfBlocked: Bool = false) {
        guard let c = controllers[bundle.url.path] else { return }
        captureThumbnail(bundle)
        exitCoherence(bundle)
        Task {
            if shuttingDownIfBlocked {
                let generation = c.qemu
                let migrationBlocker = await generation?.migrationBlocker()
                guard c.qemu === generation, c.state == .running || c.state == .paused else { return }
                if let reason = c.suspendUnsupportedReason ?? c.suspendBlocker ?? migrationBlocker {
                    if c.needsShutDownInGuest { return explainShutDownInGuest(bundle, problem: reason) }
                    await c.stop()
                    return
                }
            }
            do { try await c.suspend() } catch { report(error, "Could not suspend") }
        }
    }

    // MARK: USB

    func attachUSB(_ bundle: VMBundle, _ attachment: USBAttachment) {
        guard let c = controllers[bundle.url.path] else { return }
        Task {
            do {
                let (_, warning) = try await c.attachUSB(attachment)
                if let warning {
                    alert = .init(title: String(localized: "\(attachment.localizedLabel) may not work"),
                                  message: String(localized: "QEMU reported:\n\(warning)\n\nmacOS keeps USB devices its own drivers use; those can only be passed to Windows VMs when QEMU runs as root."))
                }
            } catch { report(error, "Could not attach \(attachment.localizedLabel)") }
        }
    }

    func detachUSB(_ bundle: VMBundle, id: String) {
        guard let c = controllers[bundle.url.path] else { return }
        Task { do { try await c.detachUSB(id: id) } catch { report(error, "Could not eject") } }
    }

    /// Asks for a disk image and plugs it in as a USB drive.
    func attachUSBImage(_ bundle: VMBundle) {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Attach a Disk Image as a USB Drive")
        panel.prompt = String(localized: "Attach")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let readOnly = NSButton(checkboxWithTitle: String(localized: "Read-only"), target: nil, action: nil)
        panel.accessoryView = readOnly
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        attachUSB(bundle, .image(path: url.path, readOnly: readOnly.state == .on))
    }

    func togglePause(_ bundle: VMBundle) {
        guard let c = controllers[bundle.url.path] else { return }
        Task {
            do { if c.state == .paused { try await c.resume() } else { try await c.pause() } }
            catch { report(error) }
        }
    }

    func delete(_ bundle: VMBundle) {
        do {
            try bundle.deleteSafely(trash: true)
            controllers[bundle.url.path] = nil
            refresh()
        } catch { report(error) }
    }

    func discardSavedState(_ bundle: VMBundle) {
        do { try controller(for: bundle)?.discardSavedState() } catch { report(error, "Couldn't discard the suspended state") }
    }

    func clone(_ bundle: VMBundle) {
        var n = 2
        var name = "\(bundle.name) \(n)"
        while FileManager.default.fileExists(atPath: VMLibrary.bundleURL(named: name).path) { n += 1; name = "\(bundle.name) \(n)" }
        let dest = VMLibrary.bundleURL(named: name)
        guard let size = VMCloner.fullCopySize(of: bundle) else {
            do {
                let out = try VMCloner.clone(bundle, to: dest, newName: name)
                refresh()
                selection = out
            } catch { report(error, "Clone failed") }
            return
        }
        // On another disk nothing can be shared: say what it takes, and don't stand still meanwhile.
        let question = NSAlert()
        question.messageText = String(localized: "Clone “\(bundle.name)” to the library?")
        question.informativeText = String(localized: "The virtual machine is on another disk, so \(formatBytes(size)) will be copied to the library's, which can take a while.")
        question.addButton(withTitle: String(localized: "Clone"))
        question.addButton(withTitle: String(localized: "Cancel"))
        NSApp.activate()
        guard question.runModal() == .alertFirstButtonReturn else { return }
        let cancellation = BackupCancellation()
        cloning[bundle.url.path] = cancellation
        Task {
            do {
                let copyName = name
                let out = try await Task.detached { try VMCloner.clone(bundle, to: dest, newName: copyName, cancellation: cancellation) }.value
                refresh()
                selection = out
            } catch VitrineError.cancelled {
                refresh()
            } catch { report(error, "Clone failed") }
            cloning[bundle.url.path] = nil
        }
    }

    func installAgent(_ bundle: VMBundle) {
        Task {
            do {
                _ = try await AgentInstaller.install(into: bundle)
                alert = .init(title: String(localized: "Vitrine Agent installed"),
                              message: String(localized: "Inside the VM, allow “Vitrine Agent” under Privacy & Security → Screen & System Audio Recording and Accessibility to enable Coherence."))
            } catch { report(error, "Agent installation failed") }
        }
    }

    // MARK: Coherence

    func coherenceController(for bundle: VMBundle) -> CoherenceController? { coherence[bundle.url.path] }

    func toggleCoherence(_ bundle: VMBundle) {
        if coherenceActive.contains(bundle.url.path) { exitCoherence(bundle) } else { enterCoherence(bundle) }
    }

    /// Has a macOS guest ask its user to allow Vitrine Agent what seamless mode needs; agents don't
    /// ask on their own, so this is the user's explicit choice.
    func allowAgentControl(_ bundle: VMBundle) {
        guard let c = controllers[bundle.url.path], c.state == .running else { return }
        guard c.agent?.guestHello != nil else {
            alert = .init(title: String(localized: "Vitrine Agent not connected"),
                          message: String(localized: "Seamless mode needs the Vitrine Agent running inside the VM. Choose Actions ▸ Install Vitrine Agent."))
            return
        }
        guard c.requestAgentPermissions() else {
            alert = .init(title: String(localized: "Agent too old"),
                          message: String(localized: "Update the Vitrine Agent in the VM (Actions → Install Vitrine Agent)."))
            return
        }
        alert = .init(title: String(localized: "Allow Vitrine Agent in the VM"),
                      message: String(localized: "The VM now asks you to let Vitrine Agent record the screen and control the computer, which seamless mode needs. Allow both there; the agent then restarts by itself to use them."))
    }

    /// - Parameter userInitiated: the user asked for it (not an automatic re-entry), so the guest's
    ///   focused window may take key from whatever window has it.
    func enterCoherence(_ bundle: VMBundle, userInitiated: Bool = true) {
        guard let c = controllers[bundle.url.path], c.state == .running else { return }
        guard !c.config.features.isolated else {
            alert = .init(title: String(localized: "This VM is isolated"),
                          message: String(localized: "Seamless mode would mix its windows with the Mac's. Isolation can be turned off in the configuration while the VM is shut down."))
            return
        }
        guard let session = c.agent, let hello = session.guestHello else {
            alert = .init(title: String(localized: "Vitrine Agent not connected"),
                          message: String(localized: "Seamless mode needs the Vitrine Agent running inside the VM. Choose Actions ▸ Install Vitrine Agent."))
            return
        }
        guard !c.agentLacksDesktop else {
            alert = .init(title: String(localized: "No desktop to show"),
                          message: String(localized: "Seamless mode needs somebody logged in to a desktop in the VM (X11, not Wayland)."))
            return
        }
        guard hello.capabilities.contains("coherence") else {
            // Current macOS agents ask for their permissions only when the user wants them to.
            if c.config.guestOS == .macOS, hello.capabilities.contains("permissions") {
                alert = .init(title: String(localized: "Seamless mode needs permission"),
                              message: String(localized: "Seamless mode needs Vitrine Agent to record the screen and control the computer inside the VM. Ask in the VM, allow both there, and try again once the agent has restarted (a few seconds)."),
                              action: (String(localized: "Ask in the VM"), { _ = c.requestAgentPermissions() }))
                return
            }
            alert = .init(title: String(localized: "Screen Recording permission needed"),
                          message: String(localized: "Inside the VM, open System Settings → Privacy & Security → Screen & System Audio Recording and enable “Vitrine Agent”, then try again."))
            return
        }
        guard let screen = displayWindows[bundle.url.path]?.screen ?? NSScreen.main else { return }
        if c.qemu != nil {
            enterQEMUCoherence(bundle, controller: c, session: session, screen: screen, userInitiated: userInitiated)
            return
        }
        guard let vm = c.virtualMachine else { return }
        // Match the guest display to the host screen so windows map 1:1.
        // macOS guests render HiDPI natively. Linux/X11 guests get full pixels only when their desktop
        // runs at 2× (agent reports scale 2, e.g. Xft.dpi 192); otherwise 1× in host points.
        let guestHiDPI = c.config.guestOS == .macOS || (session.display?.scale ?? 1) >= 2
        let px: (width: Int, height: Int, ppi: Int) = guestHiDPI
            ? CoherenceDisplay.pixels(for: screen)
            : (Int(screen.frame.width), Int(screen.frame.height), 110)
        let cc = activateCoherence(bundle, controller: c, session: session, screen: screen, userInitiated: userInitiated)
        // The VM window gets hidden; an invisible sink keeps the display presented (required for
        // reconfiguration) without resizing the guest to a window.
        vmView(for: bundle)?.virtualMachine = nil
        sinks[bundle.url.path] = DisplaySink(virtualMachine: vm, screen: screen)
        displayWindows[bundle.url.path]?.orderOut(nil)
        c.reconfigureDisplayWhenReady(widthPixels: px.width, heightPixels: px.height, pixelsPerInch: px.ppi)
        // The agent restarts capture when the guest resolution changes, so starting early is fine.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self, weak cc] in
            // Coherence may have been exited (or re-entered) during the delay.
            guard let self, let cc, self.coherence[bundle.url.path] === cc else { return }
            cc.start()
        }
    }

    /// Coherence for QEMU guests (Windows): no VZ display to keep presented; the guest is asked for
    /// the screen's size (over VNC, or for a 3D VM through this app's own SPICE connection), and the
    /// geometry scales whatever mode the display driver picks.
    private func enterQEMUCoherence(_ bundle: VMBundle, controller c: VirtualMachineController, session: AgentSession,
                                    screen: NSScreen, userInitiated: Bool) {
        let cc = activateCoherence(bundle, controller: c, session: session, screen: screen, userInitiated: userInitiated)
        displayWindows[bundle.url.path]?.orderOut(nil)
        let size = (Int(screen.frame.width), Int(screen.frame.height))
        // A 3D guest without spice-vdagent never resizes and the request gives up only after 10 s:
        // Coherence doesn't wait for it (the geometry scales whatever size the guest keeps).
        let waitForResize = c.qemu?.config.display.acceleration3D != true
        Task { [weak self, weak cc, weak c] in
            let resize = Task { await Self.resizeQEMUDisplay(c, bundle: bundle, width: size.0, height: size.1) }
            if waitForResize { await resize.value }
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, let cc, self.coherence[bundle.url.path] === cc else { return }
            cc.start()
        }
    }

    /// Resizes a QEMU VM's display through this app, which runs it (for a 3D VM, its only SPICE
    /// client). Best effort: a failure is logged (also to the VM's log), not shown.
    private static func resizeQEMUDisplay(_ c: VirtualMachineController?, bundle: VMBundle, width: Int, height: Int) async {
        guard let c else { return }
        do { _ = try await c.resizeQEMUDisplay(width: width, height: height) } catch {
            NSLog("Vitrine: resizing \(bundle.name)'s display to \(width)x\(height) failed: \(error.localizedDescription)")
        }
    }

    /// Creates and registers the Coherence controller for `bundle`, wired to its session and VM.
    /// The caller starts it once the guest display fits `screen`.
    private func activateCoherence(_ bundle: VMBundle, controller c: VirtualMachineController, session: AgentSession,
                                   screen: NSScreen, userInitiated: Bool) -> CoherenceController {
        let cc = CoherenceController(session: session, screen: screen)
        cc.takesKeyOnStart = userInitiated
        coherenceSessions[bundle.url.path] = session
        coherenceDesired.insert(bundle.url.path)
        cc.onExit = { [weak self] in self?.exitCoherence(bundle) }
        cc.onFileDrop = { [weak c] urls, point in c?.dropFiles(urls, guestPoint: point) }
        wireGuestApps(bundle, session: session)
        cc.onAppsChanged = { [weak session] apps in
            guard let session else { return }
            GuestAppDock.shared.update(bundle, session: session, apps: apps)
        }
        coherence[bundle.url.path] = cc
        coherenceActive.insert(bundle.url.path)
        return cc
    }

    /// - Parameter takeKey: make the VM's display window key; by default when the user asked, or
    ///   was in one of this VM's seamless windows.
    func exitCoherence(_ bundle: VMBundle, userInitiated: Bool = true, takeKey: Bool? = nil) {
        let key = bundle.url.path
        if userInitiated { coherenceDesired.remove(key) }
        coherenceSessions[key] = nil
        guard coherenceActive.contains(key) else { return }
        // Seamless mode ending by itself (agent dropped, VM stopped) must not take key, and with it
        // the Mac clipboard, from another window, unless the user was in one of this VM's windows.
        let takeKey = takeKey ?? (userInitiated || coherence[key]?.owns(NSApp.keyWindow) == true)
        coherence[key]?.stop()
        coherence[key] = nil
        coherenceActive.remove(key)
        GuestAppDock.shared.removeAll(bundle)
        sinks[key]?.close()
        sinks[key] = nil
        if let c = controllers[key], let view = vmView(for: bundle) {
            view.automaticallyReconfiguresDisplay = c.config.display.autoResize
            view.virtualMachine = c.virtualMachine // with auto-resize this also resizes the guest to the window
        }
        if let c = controllers[key], c.state == .running, c.qemu != nil {
            let d = c.config.display
            Task { [weak c] in await Self.resizeQEMUDisplay(c, bundle: bundle, width: d.widthPixels, height: d.heightPixels) }
        } else if let c = controllers[key], c.state == .running, !c.config.display.autoResize {
            c.reconfigureDisplay(widthPixels: c.config.display.widthPixels, heightPixels: c.config.display.heightPixels)
        }
        if takeKey { displayWindows[key]?.makeKeyAndOrderFront(nil) } else { displayWindows[key]?.orderFront(nil) }
        updateClipboardFocus()
    }

    // MARK: View modes

    /// Picture in Picture: a small always-on-top window on every Space.
    func togglePictureInPicture(_ bundle: VMBundle) {
        let key = bundle.url.path
        guard let w = displayWindows[key] else { return }
        if pictureInPicture.contains(key) {
            pictureInPicture.remove(key)
            w.level = .normal
            w.collectionBehavior = [.managed, .participatesInCycle]
            if let f = pipSavedFrames.removeValue(forKey: key) { w.setFrame(f, display: true, animate: true) }
        } else {
            if coherenceActive.contains(key) { exitCoherence(bundle) }
            if w.styleMask.contains(.fullScreen) { w.toggleFullScreen(nil) }
            pipSavedFrames[key] = w.frame
            pictureInPicture.insert(key)
            w.level = .floating
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            let vis = (w.screen ?? NSScreen.main)?.visibleFrame ?? .zero
            let size = NSSize(width: 480, height: 300)
            w.setFrame(NSRect(x: vis.maxX - size.width - 20, y: vis.minY + 20, width: size.width, height: size.height),
                       display: true, animate: true)
        }
    }

    func toggleFullScreen(_ bundle: VMBundle) {
        if pictureInPicture.contains(bundle.url.path) { togglePictureInPicture(bundle) }
        if coherenceActive.contains(bundle.url.path) { exitCoherence(bundle) }
        displayWindows[bundle.url.path]?.toggleFullScreen(nil)
    }

    /// Opens the guest's serial console in Terminal (`vitrinectl console`; Ctrl-] detaches).
    func openSerialConsole(_ bundle: VMBundle) {
        guard let ctl = Bundle.main.url(forAuxiliaryExecutable: "vitrinectl") else {
            report(VitrineError.unsupported("vitrinectl is missing from the app bundle"), "Could not open the serial console")
            return
        }
        func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var script = "#!/bin/sh\nclear\n"
        if let home = ProcessInfo.processInfo.environment["VITRINE_HOME"] { script += "export VITRINE_HOME=\(quote(home))\n" }
        script += "exec \(quote(ctl.path)) console \(quote(bundle.name))\n"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Vitrine Console - \(bundle.name).command")
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            NSWorkspace.shared.open(file)
        } catch {
            report(error, "Could not open the serial console")
        }
    }

    /// Presses a key combination in the guest (Actions ▸ Send Key).
    func sendKeys(_ combo: SendKeyCombo, to bundle: VMBundle) {
        guard let c = controllers[bundle.url.path], c.state == .running else { return }
        if let q = c.qemu {
            Task { do { try await q.sendKeys(qcodes: combo.qcodes) } catch { report(error, "Could not send \(combo.title)") } }
        } else if let view = vmView(for: bundle) as? GuestDisplayView {
            view.send(combo)
        } else {
            report(VitrineError.unsupported("open the VM's window to send keys"), "Could not send \(combo.title)")
        }
    }

    /// The VZVirtualMachineView inside a VM's display window.
    func vmView(for bundle: VMBundle) -> VZVirtualMachineView? {
        func find(_ v: NSView) -> VZVirtualMachineView? {
            if let vm = v as? VZVirtualMachineView { return vm }
            for s in v.subviews { if let f = find(s) { return f } }
            return nil
        }
        return displayWindows[bundle.url.path]?.contentView.flatMap(find)
    }
}
