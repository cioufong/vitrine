import SwiftUI
import VitrineCore

extension VMBundle {
    /// The VM's folder is gone: deleted, moved, or on a volume that isn't mounted.
    var isMissing: Bool { isMovedAway || !FileManager.default.fileExists(atPath: url.path) }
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
            .task {
                // A window that macOS is still restoring can ignore a dismissal, and one with an alert on it does until
                // the user has read that, so repeat it. Once the window has closed, SwiftUI cancels this task (not
                // always at once) and repeats do nothing.
                var tries = 0
                while bundle.isMissing, !Task.isCancelled {
                    dismissWindow(id: windowID, value: bundle.url.path)
                    tries += 1
                    try? await Task.sleep(for: .milliseconds(tries < 40 ? 250 : 1000))
                }
            }
    }
}
