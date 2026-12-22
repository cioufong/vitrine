# Update check and Homebrew cask

**Why:** users can't tell that a new version exists. New QEMU VMs broke with Homebrew's QEMU 11.2 and the
fix (0.4.1) reached only those who looked at the releases page.

## Decided

- Vitrine asks GitHub's public API for the latest release at most once a day, whether or not the request
  succeeds. The request carries no user, VM or version information. On by default; a switch in Settings.
- A newer version shows a banner in the Control Center and, in its own window, the version and release
  notes, with Download (opens the release page), Skip This Version and Later. "Check for Updates…" in the
  app menu checks right away, whatever the switch says, and also reports a skipped version.
- Nothing is downloaded or installed. The page to open is built from the version number, never taken from
  the response.
- A tap, `cioufong/homebrew-tap`, with the cask `vitrine`. A copy installed by it is told the
  `brew upgrade` command. The cask leaves macOS's quarantine flag alone and says how to allow the first launch.

## Approaches

1. **Notify and link (chosen).** Works with an ad-hoc signed app.
2. Sparkle, or replacing the app in place: every update could be blocked by Gatekeeper again until the
   app is Developer ID signed and notarized.
3. homebrew-cask instead of a tap: it takes only apps that pass Gatekeeper.

## Steps

1. `VitrineCore/ReleaseCheck.swift`: `ReleaseVersion` (parse, compare), `Release.parse(_:)`,
   `ReleaseCheck.isDue(last:now:)`; preferences. Tests in `ReleaseCheckTests`.
2. `VitrineApp/UpdateChecker.swift` (state, fetch) and `UpdateView.swift` (window, banner); menu, Settings,
   strings in all four languages. Tests in `UpdateCheckerTests` with an injected fetch.
3. The tap, checked with `brew audit` and a real install; README.
