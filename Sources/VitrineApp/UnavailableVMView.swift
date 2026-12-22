import SwiftUI
import VitrineCore

extension VMBundle {
    /// The VM's folder is gone: deleted, moved, or on a volume that isn't mounted.
    var isMissing: Bool { !FileManager.default.fileExists(atPath: url.path) }
}

/// What a VM's window shows when the VM can't be opened. The window closes itself if the VM no
/// longer exists: it was deleted with the window open, or macOS brought the window back at launch.
struct UnavailableVMView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    let bundle: VMBundle
    let windowID: String
    let message: LocalizedStringKey

    var body: some View {
        Text(message).padding()
            .onAppear {
                guard bundle.isMissing else { return }
                // Once the scene is set up: a window being restored can't be dismissed yet.
                DispatchQueue.main.async { dismissWindow(id: windowID, value: bundle.url.path) }
            }
    }
}
