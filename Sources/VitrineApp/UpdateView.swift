import SwiftUI
import VitrineCore

/// "Check for Updates…": the result of the last check, with the new version's release notes.
struct UpdateView: View {
    @ObservedObject var checker = UpdateChecker.shared
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch checker.state {
            case .idle, .checking:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Checking for updates…")
                }
            case .upToDate:
                Text("Vitrine is up to date").font(.headline)
                if let v = checker.current { Text("Version \(v.description) is the latest version.").foregroundStyle(.secondary) }
                buttons { closeButton }
            case .failed(let reason):
                Text("Couldn't check for updates").font(.headline)
                Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                buttons {
                    closeButton
                    Button("Try Again") { Task { await checker.check() } }.keyboardShortcut(.defaultAction)
                }
            case .available(let release):
                available(release)
            }
        }
        .padding(20)
        .frame(width: 520, alignment: .leading)
        // Left open at quit, the window comes back before anything was checked.
        .task { if checker.state == .idle { await checker.check() } }
    }

    @ViewBuilder private func available(_ release: Release) -> some View {
        Text("Vitrine \(release.version.description) is available").font(.headline)
        if let v = checker.current { Text("You have version \(v.description).").foregroundStyle(.secondary) }
        ScrollView {
            Text(ReleaseNotes.styled(release.notes)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        }
        .frame(height: 280)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
        if let command = UpdateChecker.homebrewCommand() {
            Text("This copy was installed with Homebrew. To update it, quit Vitrine and run:")
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: command).font(.system(.body, design: .monospaced)).textSelection(.enabled)
        }
        buttons {
            Button("Skip This Version") { checker.skip(release); close() }
            Button("Later") { checker.later(); close() }
            Button("Download…") { openURL(release.page); close() }.keyboardShortcut(.defaultAction)
        }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack { Spacer(); content() }
    }
    private var closeButton: some View { Button("Close") { close() }.keyboardShortcut(.cancelAction) }
    private func close() { dismissWindow(id: "update") }
}

/// Points out a new version at the top of the Control Center.
struct UpdateBanner: View {
    @ObservedObject var checker = UpdateChecker.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let release = checker.banner {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                Text("Vitrine \(release.version.description) is available").lineLimit(1)
                Spacer(minLength: 0)
                Button("Details…") { openWindow(id: "update") }
                Button { checker.later() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless).help("Later")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.bar)
        }
    }
}

/// Release notes as styled text: headings, bullets and inline Markdown, which is what they use.
/// (AttributedString's full Markdown keeps blocks only as attributes that Text ignores.)
enum ReleaseNotes {
    static func styled(_ markdown: String) -> AttributedString {
        var out = AttributedString()
        for (i, line) in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n").enumerated() {
            if i > 0 { out += AttributedString("\n") }
            let indent = line.prefix(while: { $0 == " " })
            var text = line.dropFirst(indent.count)
            let level = text.prefix(while: { $0 == "#" }).count
            let heading = (1...6).contains(level) && text.dropFirst(level).first == " "
            if heading { text = text.dropFirst(level + 1) }
            let bullet = text.hasPrefix("- ") || text.hasPrefix("* ")
            if bullet { text = text.dropFirst(2) }
            var part = (try? AttributedString(markdown: String(text), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(String(text))
            if heading { part.font = .headline }
            out += AttributedString(indent + (bullet ? "•  " : "")) + part
        }
        return out
    }
}
