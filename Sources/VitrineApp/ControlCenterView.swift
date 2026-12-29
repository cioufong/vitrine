import SwiftUI
import VitrineCore
import VitrineVZ
import VitrineAgentHost

/// The compact VM list ("Control Center"): one card per VM with a hover play button
/// and a gear for configuration.
struct ControlCenterView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Group {
            if model.bundles.isEmpty, model.unavailable.isEmpty {
                EmptyLibraryView()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.bundles, id: \.self) { b in
                                Group {
                                    if let c = model.controller(for: b) {
                                        VMCard(bundle: b, controller: c, moves: model.moves)
                                    } else {
                                        UnreadableVMCard(bundle: b)
                                    }
                                }
                                .overlay {
                                    // A VM just imported or cloned.
                                    if model.selection == b {
                                        RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, lineWidth: 2)
                                            .allowsHitTesting(false)
                                    }
                                }
                                .id(b)
                            }
                            ForEach(model.unavailable, id: \.pointer) { AwayVMCard(vm: $0) }
                            ForEach(model.moveProblems.map { VMMoveText.message(for: $0) }, id: \.self) { problem in
                                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
                                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(12)
                    }
                    .onChange(of: model.selection) { _, sel in
                        if let sel { withAnimation { proxy.scrollTo(sel, anchor: .center) } }
                    }
                }
            }
        }
        .frame(minWidth: 380, idealWidth: 420, minHeight: 300, idealHeight: 460)
        .safeAreaInset(edge: .top, spacing: 0) { UpdateBanner() }
        .background(.background)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.chooseImportSource() } label: { Label("Import", systemImage: "square.and.arrow.down") }
                    .help("Import a virtual machine or disk image from another app")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { openWindow(id: "assistant") } label: { Label("New", systemImage: "plus") }
                    .help("Create a new virtual machine")
            }
        }
        .modifier(ImportHost(session: model.importSession))
        .modifier(ExportHost(session: model.exportSession))
        .navigationTitle("Control Center")
        .modifier(WindowOpener(model: model))
    }
}

/// Hands the model the ways to open windows, which only views have.
struct WindowOpener: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onAppear {
            model.openVMWindow = { [openWindow] path in openWindow(id: "vm", value: path) }
            model.openControlCenter = { [openWindow] in openWindow(id: "control-center") }
        }
    }
}

private struct EmptyLibraryView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "macwindow.badge.plus")
                .font(.system(size: 54, weight: .thin))
                .foregroundStyle(.tint)
            Text("No virtual machines yet").font(.title3.weight(.semibold))
            Text("Vitrine downloads macOS, installs it and sets up your account for you.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 280)
            Button("Create New…") { openWindow(id: "assistant") }
                .buttonStyle(.borderedProminent).controlSize(.large)
            Button("Import…") { model.chooseImportSource() }
                .controlSize(.large)
            Text("Or drop a VM from VMware, Parallels Desktop, VirtualBox or UTM, an OVA package or a disk image here.")
                .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 280)
            Text("A Vitrine backup can be restored too.")
                .font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 280)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A VM whose config.json can't be read (damaged, or written by a newer Vitrine): still listed, so
/// it doesn't look deleted, with the reason and a way to get at the files.
struct UnreadableVMCard: View {
    let bundle: VMBundle

    private var reason: String {
        do { _ = try bundle.loadConfig(); return "" } catch { return error.localizedDescription }
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22)).foregroundStyle(.orange)
                .frame(width: 56, height: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(bundle.name).font(.headline).lineLimit(1)
                Text("Can't read this VM's settings").font(.subheadline).foregroundStyle(.secondary)
                Text(reason).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                    .help(reason)
            }
            Spacer(minLength: 0)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([bundle.url]) }
                .buttonStyle(.borderless)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
    }
}

struct VMCard: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let bundle: VMBundle
    @ObservedObject var controller: VirtualMachineController
    @ObservedObject var moves: VMMoves
    @State private var hovering = false
    /// Another process (vitrinectl) runs this VM; Vitrine can't start it meanwhile.
    @State private var externalOwner: pid_t?

    var isIdle: Bool { [.stopped, .suspended, .error].contains(controller.state) && externalOwner == nil }
    /// It is moved or copied, and can't be used until that is done.
    private var isBusy: Bool { moves.isMoving(bundle) || model.cloning[bundle.url.path] != nil }

    var body: some View {
        row
            .task(id: controller.state) {
                // Poll while this process doesn't run the VM: vitrinectl may start or stop it any time.
                while !Task.isCancelled {
                    let idle = [.stopped, .suspended, .error].contains(controller.state)
                    let b = bundle
                    // lockOwner() may wait briefly for a starting process to write its pid: not on the main thread.
                    let owner = idle ? await Task.detached { b.lockOwner() }.value : nil
                    externalOwner = owner.flatMap { $0.pid == getpid() ? nil : $0.pid }
                    if !Task.isCancelled { model.setRunsElsewhere(bundle, externalOwner != nil) }
                    // An external runner may have suspended, discarded, or restored state since
                    // this controller was created. Refresh only once no process owns the bundle.
                    if idle && owner == nil { controller.refreshSavedState() }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                }
                // Nobody looks any more.
                model.setRunsElsewhere(bundle, false)
            }
    }

    private var row: some View {
        HStack(spacing: 12) {
            ZStack {
                VMThumbnail(osVersion: controller.config.osVersionLabel, state: controller.state,
                            isLinux: controller.config.guestOS == .linux, isWindows: controller.config.guestOS == .windows,
                            image: NSImage(contentsOf: bundle.thumbnailURL), generation: model.thumbnailGeneration)
                if externalOwner == nil && !isBusy && (hovering || controller.state == .running) {
                    Button {
                        if isIdle { model.start(bundle) }
                        openWindow(id: "vm", value: bundle.url.path)
                    } label: {
                        Image(systemName: isIdle ? "play.fill" : "macwindow")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help(isIdle ? "Start" : "Show window")
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(bundle.name).font(.headline).lineLimit(1)
                Text(controller.config.osVersionLabel).font(.subheadline).foregroundStyle(.secondary)
                if let progress = moves.progress[bundle.url.path] {
                    HStack(spacing: 6) {
                        ProgressView(value: progress.fraction) {
                            Text(progress.stage == .copying ? "Moving…" : "Checking the copy…").font(.caption).foregroundStyle(.secondary)
                        }
                        .controlSize(.small)
                        Button { moves.cancel(bundle) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).help("Stop Moving")
                            .accessibilityLabel("Stop Moving")
                    }
                } else if isBusy {
                    ProgressView("Cloning…").controlSize(.small).font(.caption)
                } else { HStack(spacing: 5) {
                    if let pid = externalOwner {
                        Circle().fill(VirtualMachineController.RunState.running.color).frame(width: 7, height: 7)
                        Text("Running in vitrinectl").font(.caption).foregroundStyle(.secondary)
                            .help("Started from the command line (pid \(pid)). Stop it there, or with `vitrinectl stop \(bundle.name)`.")
                    } else {
                        Circle().fill(controller.state.color).frame(width: 7, height: 7)
                        Text(controller.state.label).font(.caption).foregroundStyle(.secondary)
                    }
                    if controller.agent?.guestHello != nil {
                        Image(systemName: "puzzlepiece.extension.fill").font(.caption2).foregroundStyle(.secondary)
                            .help("Vitrine Agent connected")
                    }
                } }
            }
            Spacer(minLength: 0)
            Button { openWindow(id: "config", value: bundle.url.path) } label: {
                Image(systemName: "gearshape").font(.system(size: 15))
            }
            .buttonStyle(.borderless)
            .help("Configure")
            .disabled(isBusy)
            .opacity(hovering ? 1 : 0.55)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? Color.primary.opacity(0.06) : Color.primary.opacity(0.03)))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .onHover { hovering = $0 }
        .onTapGesture(count: 2) {
            guard externalOwner == nil, !isBusy else { return }
            if isIdle { model.start(bundle) }
            openWindow(id: "vm", value: bundle.url.path)
        }
        .contextMenu { VMActionsMenu(bundle: bundle, controller: controller, runsElsewhere: externalOwner != nil) }
    }
}

/// Stylised OS tile used until a live thumbnail exists.
struct VMThumbnail: View {
    let osVersion: String
    let state: VirtualMachineController.RunState
    var isLinux = false
    var isWindows = false
    var image: NSImage? = nil
    var generation = 0
    var body: some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(LinearGradient(colors: [Color(red: 0.25, green: 0.36, blue: 0.85), Color(red: 0.62, green: 0.32, blue: 0.78)],
                                 startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                if let image {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                        .id(generation)
                } else {
                    Image(systemName: isWindows ? "pc" : (isLinux ? "terminal.fill" : "apple.logo")).font(.system(size: 22)).foregroundStyle(.white.opacity(0.9))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .bottomTrailing) {
                if state == .suspended {
                    Image(systemName: "moon.zzz.fill").font(.caption).foregroundStyle(.white).padding(4)
                }
            }
            .saturation(state == .running || state == .paused ? 1 : 0.35)
            .frame(width: 96, height: 60)
            .shadow(color: .black.opacity(0.15), radius: 2, y: 1)
    }
}

/// Shared VM actions for context menus and the Actions menu.
struct VMActionsMenu: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let bundle: VMBundle
    @ObservedObject var controller: VirtualMachineController
    /// Another process runs the VM, as far as the caller knows.
    var runsElsewhere = false

    var body: some View {
        if model.moves.isMoving(bundle) {
            Button("Stop Moving") { model.moves.cancel(bundle) }
        } else if let cloning = model.cloning[bundle.url.path] {
            Button("Stop Cloning") { cloning.cancel() }
        } else {
            actions
        }
    }

    @ViewBuilder private var actions: some View {
        let exportBlocker = VMExportSession.blocker(state: controller.state, hasLiveBackend: controller.hasLiveBackend,
                                                    runsElsewhere: runsElsewhere, isInstalling: bundle.isInstalling)
        let running = controller.state == .running || controller.state == .paused
        if running {
            Button("Show Window") { openWindow(id: "vm", value: bundle.url.path) }
            Button(controller.state == .paused ? "Resume" : "Pause") { model.togglePause(bundle) }
            Button("Suspend") { model.suspend(bundle) }
                .disabled(controller.suspendUnsupportedReason != nil)
                .help(controller.suspendUnsupportedReason == nil ? "" : String(localized: "VMs with 3D acceleration can't be suspended. Shut the VM down instead."))
            Button("Shut Down") { model.stop(bundle) }
            Button("Restart") { model.restart(bundle) }
            Button("Force Stop") { model.stop(bundle, force: true) }
            Divider()
            if controller.config.guestOS == .oldMac { DiscMenuItems(bundle: bundle, controller: controller) }
            if controller.config.supportsAgent {
                Button(model.coherenceActive.contains(bundle.url.path) ? "Exit Seamless Mode" : "Enter Seamless Mode") {
                    model.toggleCoherence(bundle)
                }
                Button("Install Vitrine Agent") { model.installAgent(bundle) }
                Button("Add Apps to Launchpad") { model.createLaunchers(bundle) }
                    .disabled(controller.agent?.guestHello?.capabilities.contains("apps") != true)
            }
        } else if controller.hasLiveBackend {
            // E.g. .error after a suspend that couldn't be undone: the backend still runs.
            Button("Force Stop") { model.stop(bundle, force: true) }
        } else {
            Button(controller.state == .suspended ? "Resume" : "Start") {
                model.start(bundle); openWindow(id: "vm", value: bundle.url.path)
            }
            if controller.config.guestOS == .oldMac {
                DiscMenuItems(bundle: bundle, controller: controller)
            } else {
                Button("Start in Recovery Mode") { model.start(bundle, recovery: true); openWindow(id: "vm", value: bundle.url.path) }
            }
            if controller.state == .suspended { Button("Discard Suspended State") { model.discardSavedState(bundle) } }
        }
        Divider()
        Button("Configure…") { openWindow(id: "config", value: bundle.url.path) }
        Button("Snapshots…") { model.configTab = .snapshots; openWindow(id: "config", value: bundle.url.path) }
        Button("Clone") { model.clone(bundle) }.disabled(running || controller.hasLiveBackend)
        Button("Export…") {
            // Its sheet lives on the Control Center, which may be closed.
            openWindow(id: "control-center"); NSApp.activate()
            model.beginExport(bundle)
        }
        .disabled(exportBlocker != nil)
        .help(exportBlocker.map { VMExportSession.text(for: $0, oldMac: controller.config.oldMacSystem) } ?? "")
        Button("Move To…") { model.chooseMoveDestination(bundle) }.disabled(exportBlocker != nil)
        if bundle.libraryURL != bundle.url {
            Button("Move Back to Library…") { model.confirmMove(bundle, to: nil) }.disabled(exportBlocker != nil)
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([bundle.url]) }
        Divider()
        Button("Remove…", role: .destructive) { model.delete(bundle) }.disabled(running || controller.hasLiveBackend)
    }
}

/// The disc drive of an old Mac, in the VM's menus.
struct DiscMenuItems: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openWindow) private var openWindow
    let bundle: VMBundle
    @ObservedObject var controller: VirtualMachineController

    var body: some View {
        let running = controller.state == .running || controller.state == .paused
        let off = (controller.state == .stopped || controller.state == .error) && !controller.hasLiveBackend && !model.runsElsewhere(bundle)
        Button("Change Disc…") { model.chooseDisc(bundle) }
            .disabled(!off && !(running && !controller.config.features.isolated))
        Button("Eject Disc") { model.ejectDisc(bundle) }
            .disabled(!(running || off) || controller.config.installMedia == nil)
        if !running {
            Button("Start from Disc") { model.start(bundle, fromDisc: true); openWindow(id: "vm", value: bundle.url.path) }
                .disabled(!off || controller.config.installMedia == nil)
        }
    }
}

extension VMConfig {
    var osVersionLabel: String { installedOS ?? VMImportSession.osLabel(guestOS) }
}

extension VirtualMachineController.RunState {
    var label: String {
        switch self {
        case .stopped: return String(localized: "Stopped")
        case .starting: return String(localized: "Starting…")
        case .running: return String(localized: "Running")
        case .paused: return String(localized: "Paused")
        case .suspending: return String(localized: "Suspending…")
        case .suspended: return String(localized: "Suspended")
        case .stopping: return String(localized: "Shutting down…")
        case .error: return String(localized: "Error")
        }
    }
    var color: Color {
        switch self {
        case .running: return .green
        case .paused, .suspended, .suspending: return .orange
        case .error: return .red
        case .starting, .stopping: return .yellow
        case .stopped: return .gray
        }
    }
}
