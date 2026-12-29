import AppKit
import VitrineCore
import VitrineVZ

/// Old Macs: shutting down, which only the guest itself can do, and the disc drive.
extension AppModel {
    /// Tells how to shut down (or restart) a guest that Vitrine can't ask, with its window in front.
    /// - Parameter problem: why the VM couldn't be suspended instead.
    func explainShutDownInGuest(_ bundle: VMBundle, restart: Bool = false, problem: String? = nil) {
        guard let c = controller(for: bundle) else { return }
        let path = bundle.url.path
        Task { @MainActor in
            // Not from inside the closing of its window, which may be what asked for this.
            await Task.yield()
            if c.state == .paused { // or its menu wouldn't open
                do { try await c.resume() } catch { report(error, "Could not resume") }
            }
            if let w = displayWindows[path], w.isMiniaturized { w.deminiaturize(nil) } else if displayWindows[path]?.isVisible != true { openVMWindow?(path) }
            for _ in 0..<40 where displayWindows[path]?.isVisible != true { try? await Task.sleep(nanoseconds: 50_000_000) }
            guard c.state == .running else { return } // it stopped meanwhile
            displayWindows[path]?.makeKeyAndOrderFront(nil)
            alert = .init(title: OldMacText.title(bundle.name, restart: restart),
                          message: OldMacText.advice(c.config.oldMacSystem ?? .osx, restart: restart, problem: problem))
        }
    }

    /// Before an old Mac is turned off by force, which it has no better way for.
    func confirmForceStop(_ bundle: VMBundle) -> Bool {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = String(localized: "Force “\(bundle.name)” off?")
        a.informativeText = String(localized: "This is like pulling the power cord: what isn't saved is lost, and the disk of the virtual machine can be damaged. If it still responds, choose Shut Down in its own menu instead.")
        a.addButton(withTitle: String(localized: "Cancel"))
        a.addButton(withTitle: String(localized: "Force Stop")).hasDestructiveAction = true
        return a.runModal() == .alertSecondButtonReturn
    }

    /// Asks for a disc image and puts it in the drive.
    func chooseDisc(_ bundle: VMBundle) {
        guard let c = controller(for: bundle), let disc = Self.askForDisc() else { return }
        Task { do { try await c.changeDisc(to: disc) } catch { report(error, "Could not change the disc") } }
    }

    func ejectDisc(_ bundle: VMBundle) {
        guard let c = controller(for: bundle) else { return }
        Task { do { try await c.changeDisc(to: nil) } catch { report(error, "Could not eject") } }
    }

    /// Any file can be chosen: what is wrong with an image that can't be used is said then.
    static func askForDisc() -> URL? {
        let panel = NSOpenPanel()
        panel.message = String(localized: "Choose the image of a Mac disc (.iso, .cdr or .toast).")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}

enum OldMacText {
    static func title(_ name: String, restart: Bool, bundle: Bundle = .main) -> String {
        restart ? String(localized: "Restart “\(name)” from its own menu", bundle: bundle)
            : String(localized: "Shut “\(name)” down from its own menu", bundle: bundle)
    }

    static func advice(_ system: VMConfig.OldMacSystem, restart: Bool, problem: String? = nil, bundle: Bundle = .main) -> String {
        let how = switch (system, restart) {
        case (.os9, false): String(localized: "Choose Shut Down in the Special menu inside the virtual machine. It then stops by itself.", bundle: bundle)
        case (.osx, false): String(localized: "Choose Shut Down in the Apple menu inside the virtual machine. It then stops by itself.", bundle: bundle)
        case (.os9, true): String(localized: "Choose Restart in the Special menu inside the virtual machine.", bundle: bundle)
        case (.osx, true): String(localized: "Choose Restart in the Apple menu inside the virtual machine.", bundle: bundle)
        }
        let force = String(localized: "If it no longer responds, use Force Stop. That is like pulling the power cord: what isn't saved is lost, and the disk of the virtual machine can be damaged.", bundle: bundle)
        return [problem.map { String(localized: "It can't be suspended now: \($0)", bundle: bundle) }, how, force].compactMap { $0 }.joined(separator: "\n\n")
    }

    /// For what needs the VM off, not suspended.
    static func suspended(_ system: VMConfig.OldMacSystem, bundle: Bundle = .main) -> String {
        switch system {
        case .os9: String(localized: "The virtual machine is suspended. Resume it and choose Shut Down in the Special menu inside it first.", bundle: bundle)
        case .osx: String(localized: "The virtual machine is suspended. Resume it and choose Shut Down in the Apple menu inside it first.", bundle: bundle)
        }
    }

    static func message(for refusal: OldMacDisc.Refusal, bundle: Bundle = .main) -> String {
        let name = refusal.url.lastPathComponent
        return switch refusal.reason {
        case .missing: String(localized: "\(refusal.url.path) doesn't exist.", bundle: bundle)
        case .unreadable: String(localized: "\(name) can't be read.", bundle: bundle)
        case .empty: String(localized: "\(name) is empty.", bundle: bundle)
        case .dmg: String(localized: "\(name) is a .dmg image, which an old Mac's drive can't use. Convert it in Terminal first:\n\n\(refusal.conversion)", bundle: bundle)
        case .rawCopy: String(localized: "\(name) is a raw copy of a CD (as in .bin and .cue files). Make an .iso or .cdr image of it first.", bundle: bundle)
        case .notAMacDisc: String(localized: "\(name) doesn't look like the image of a Mac disc.", bundle: bundle)
        }
    }

    static func memory(_ mib: UInt64) -> String {
        mib % 1024 == 0 ? String(localized: "\(Int(mib >> 10)) GB") : String(localized: "\(Int(mib)) MB")
    }

    /// Shown where an old Mac is created and where its network is chosen.
    static var securityNote: String { String(localized: "These systems get no security updates any more. Don't use them for anything confidential on the internet.") }
}

extension VMConfig.OldMacSystem {
    var memoryChoices: [UInt64] { [128, 256, 384, 512, 768, 1024, 1536, 2048].filter(memoryLimits.contains) }
}
