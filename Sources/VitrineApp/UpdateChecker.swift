import Foundation
import VitrineCore

/// Finds out whether a newer Vitrine has been released. It only tells: nothing is downloaded or installed.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    enum State: Equatable {
        case idle, checking, upToDate
        case available(Release)
        case failed(String)
    }

    @Published private(set) var state = State.idle
    /// A newer version to point out in the Control Center (not one the user skipped).
    @Published private(set) var banner: Release?

    /// Nil when not run from the app bundle (`swift run`): then only the menu item checks.
    let current: ReleaseVersion?
    private let fetch: () async throws -> Data
    private var timer: Timer?

    init(current: ReleaseVersion? = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).flatMap(ReleaseVersion.init),
         fetch: @escaping () async throws -> Data = UpdateChecker.fetchLatest) {
        self.current = current
        self.fetch = fetch
    }

    /// Checks now if a check is due, then keeps looking while Vitrine stays open for days.
    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.checkIfDue() }
        }
        Task { await checkIfDue() }
    }

    func checkIfDue(now: Date = Date()) async {
        guard VitrinePreferences.checkForUpdates, current != nil,
              ReleaseCheck.isDue(last: VitrinePreferences.lastUpdateCheck, now: now) else { return }
        await check(now: now)
    }

    func check(now: Date = Date()) async {
        guard state != .checking else { return }
        state = .checking
        VitrinePreferences.lastUpdateCheck = now
        do {
            let latest = try Release.parse(try await fetch())
            if let current, latest.version <= current {
                state = .upToDate
                banner = nil
            } else {
                state = .available(latest)
                banner = VitrinePreferences.skippedVersion == latest.version.description ? nil : latest
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func skip(_ release: Release) {
        VitrinePreferences.skippedVersion = release.version.description
        banner = nil
    }

    /// Hides the banner until the next check finds the version again.
    func later() { banner = nil }

    /// The command that updates a copy installed by the Homebrew cask.
    static func homebrewCommand(app: URL = Bundle.main.bundleURL, prefix: String = "/opt/homebrew") -> String? {
        guard app.path == "/Applications/Vitrine.app",
              FileManager.default.fileExists(atPath: prefix + "/Caskroom/vitrine") else { return nil }
        return "brew upgrade --cask vitrine"
    }

    nonisolated static func fetchLatest() async throws -> Data {
        var request = URLRequest(url: Release.latestURL, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // URLSession's own User-Agent names the app's build and the macOS version.
        request.setValue("Vitrine", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }
}
