import SwiftUI
import VitrineCore

/// Shows the export sheet on the Control Center while an export is under way.
struct ExportHost: ViewModifier {
    @ObservedObject var session: VMExportSession

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { session.isActive }, set: { if !$0 { session.close() } })) {
            ExportSheet(session: session).interactiveDismissDisabled(session.isBusy)
        }
    }
}

struct ExportSheet: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: VMExportSession

    private var name: String { session.bundle?.name ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            switch session.step {
            case .setup:
                ExportSetupForm(session: session) { model.chooseExportDestination() }
            case .exporting:
                BackupProgressView(title: String(localized: "Exporting “\(name)”…"),
                                   label: BackupProgress.exportLabel(session.progress?.stage), fraction: session.progress?.fraction,
                                   stopping: session.cancelling ? String(localized: "Stopping and removing the unfinished backup…") : nil,
                                   note: session.canStartVM ? String(localized: "You can start “\(name)” again now, from Vitrine's icon in the menu bar.") : nil)
            case .finished(let url, let size):
                finished(url, size)
            case .failed(let message):
                FailureView(title: "Export failed", message: message)
            case nil:
                EmptyView()
            }
            Divider()
            footer
        }
        .frame(width: 560)
        .keepsItsHeight()
    }

    private func finished(_ url: URL, _ size: UInt64) -> some View {
        VStack(spacing: 12) {
            Label("Exported “\(name)”", systemImage: "checkmark.circle.fill")
                .font(.title3.weight(.semibold))
                .symbolRenderingMode(.multicolor)
            Text(verbatim: url.lastPathComponent).textSelection(.enabled).multilineTextAlignment(.center)
            Text(verbatim: formatBytes(size)).foregroundStyle(.secondary)
        }
        .padding(30)
        .frame(maxWidth: .infinity, minHeight: 200)
    }

    private var footer: some View {
        HStack {
            switch session.step {
            case .failed:
                Button("Back") { session.back() }
            case .finished(let url, _):
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            default:
                EmptyView()
            }
            Spacer()
            switch session.step {
            case .setup:
                Button("Cancel") { session.cancel() }.keyboardShortcut(.cancelAction)
                Button("Export") { session.start() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(!session.canStart)
            case .exporting:
                Button("Cancel") { session.cancel() }.keyboardShortcut(.cancelAction).disabled(session.cancelling)
            default:
                Button("Done") { session.close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
    }
}

private struct ExportSetupForm: View {
    @ObservedObject var session: VMExportSession
    let chooseDestination: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(systemName: "square.and.arrow.up.on.square").font(.system(size: 34, weight: .light)).frame(width: 44)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Export “\(session.bundle?.name ?? "")”").font(.title3.weight(.semibold)).lineLimit(1)
                    Text("One compressed file, from which the virtual machine can be restored on this or another Mac. Snapshots aren't included.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 6)
            Form {
                Section("Backup File") {
                    LabeledContent {
                        Button("Choose…", action: chooseDestination)
                            .accessibilityLabel("Choose where to save the backup")
                    } label: {
                        if let url = session.destination {
                            Text(verbatim: url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(verbatim: url.deletingLastPathComponent().path).lineLimit(1).truncationMode(.middle)
                        } else {
                            Text("No file chosen").foregroundStyle(.secondary)
                        }
                    }
                    if let problem = session.destinationProblem {
                        Text(problem).foregroundStyle(.red).font(.caption)
                    }
                }
                Section("Password") {
                    Picker("Protection", selection: $session.usesPassword) {
                        Text("With a password").tag(true)
                        Text("Without a password").tag(false)
                    }
                    .pickerStyle(.radioGroup)
                    if session.usesPassword { passwordFields } else { warning }
                }
            }
            .formStyle(.grouped)
        }
        .frame(height: 450)
    }

    @ViewBuilder private var passwordFields: some View {
        SecureField("Password", text: $session.password)
        SecureField("Repeat password", text: $session.repeated)
        switch session.passwordProblem {
        case .tooShort: Text(BackupText.message(for: BackupError.passwordTooShort)).foregroundStyle(.red).font(.caption)
        case .different: Text("The passwords aren't the same.").foregroundStyle(.red).font(.caption)
        case nil: EmptyView()
        }
        Text("A forgotten password can't be recovered. Without it nobody can restore the backup.")
            .font(.caption).foregroundStyle(.secondary)
    }

    private var warning: some View {
        IssueRow(line: .init(text: String(localized: "Anyone who gets the file can read:"),
                             detail: session.readable.map { "• " + BackupText.label(for: $0) }.joined(separator: "\n")),
                 severity: .warning)
    }
}

/// An export or a restore at work.
struct BackupProgressView: View {
    let title: String
    /// The stage.
    let label: String
    let fraction: Double?
    /// Shown instead of the stage once the user has cancelled.
    let stopping: String?
    var note: String? = nil

    var body: some View {
        VStack(spacing: 14) {
            Text(title).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            if let stopping {
                ProgressView().progressViewStyle(.linear).accessibilityLabel(stopping)
                Text(stopping).font(.callout).foregroundStyle(.secondary)
            } else {
                ProgressView(value: min(max(fraction ?? 0, 0), 1)).accessibilityLabel(label)
                Text(label).font(.callout).foregroundStyle(.secondary)
                if let note { Text(note).font(.callout).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true) }
            }
        }
        .padding(30)
        .frame(maxWidth: .infinity, minHeight: 200)
    }
}

struct FailureView: View {
    let title: LocalizedStringKey
    let message: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 44)).foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold))
            ScrollsWhenTall(maxHeight: 420) {
                Text(message).textSelection(.enabled).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
            }
            .frame(maxWidth: 500)
        }
        .padding(30)
        .frame(maxWidth: .infinity, minHeight: 200)
    }
}

extension View {
    /// For a sheet: SwiftUI offers it the height it has, from the step before, and no more than the window it is on
    /// allows. What can do with that (a scroll view, a text that can be cut) isn't given more.
    func keepsItsHeight() -> some View { fixedSize(horizontal: false, vertical: true) }
}

/// As tall as its content whatever height is offered; scrolls when that is more than `maxHeight`.
struct ScrollsWhenTall<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        Height(max: maxHeight) {
            // Without a mouse macOS hides the bars: nothing would say that there is more.
            ScrollView { content }.scrollBounceBehavior(.basedOnSize).scrollIndicatorsFlash(onAppear: true)
        }
    }

    private struct Height: Layout {
        let max: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            guard let scrollView = subviews.first else { return .zero }
            // The ideal height of a scroll view is that of its content.
            let ideal = scrollView.sizeThatFits(.init(width: proposal.width, height: nil))
            return .init(width: proposal.width ?? ideal.width, height: min(ideal.height, max))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
        }
    }
}
