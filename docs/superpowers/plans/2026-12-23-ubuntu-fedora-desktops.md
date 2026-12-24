# Ubuntu and Fedora Desktops Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ubuntu 26.04 LTS and Fedora 45 with Xfce install as easily as Debian 13 does.

**Architecture:** `CloudImageInstaller.Distro` gets everything that differs between distributions. A small qcow2 reader in VitrineCore writes the raw disk. App, `vitrinectl` and MCP list the distributions from one place.

**Tech Stack:** Swift, Compression framework, cloud-init, Virtualization.framework.

**Spec:** `docs/superpowers/specs/2026-12-23-ubuntu-fedora-desktops-design.md`

## Global Constraints

- macOS 14+; must compile with Swift 6.2.4 (Xcode 26.3, CI) as well as 6.4: no long mixed literals or `+` chains the older type checker gives up on.
- No new dependency; QEMU is not needed for these VMs.
- Ids: `ubuntu-26.04`, `fedora-45`; names `Ubuntu 26.04 LTS (Xfce)`, `Fedora 45 (Xfce)`. URLs exactly as in the spec.
- Debian's user-data and command lines stay byte for byte the same.
- Text in the app in four languages (en, ja, zh-Hans, zh-Hant), and the four READMEs.
- Tests use a temporary `VITRINE_HOME`; never the user's VMs, preferences or Trash. No sudo on the Mac. No downloads beyond the two images (already downloaded), their checksum lists and what the guests' package managers fetch.
- No AI attribution and no personal data in commits.

## Review Focus

- A truncated or crafted qcow2 with a valid header: a clear error, no crash, no huge allocation, no half-written disk left behind.
- An interrupted first boot (package mirror slow or offline): the VM still boots, the account and SSH work, and the user can find out what is missing.
- User names, full names and passwords with quotes, `$`, backslashes or Chinese characters reach the guest unchanged in all three distributions.
- Ubuntu's image changes on the server between two installs: the cached copy is replaced, not refused.
- A Retina display: the desktop is readable in all three.

### Task 1: qcow2 to raw, and SHA-256

**Files:** Create `Sources/VitrineCore/Qcow2Image.swift`, `Tests/VitrineCoreTests/Qcow2ImageTests.swift`. Modify `Sources/VitrineVZ/CloudImageInstaller.swift`, `Tests/VitrineVZTests/ImageChecksumTests.swift`.

**Interfaces:** Produces
- `public enum Qcow2Image { public static func isQcow2(_ url: URL) -> Bool; public static func convert(_ source: URL, toRaw destination: URL, progress: ((Double) -> Void)? = nil) throws }`; destination must not exist, is sparse, has exactly the virtual size, and is removed on failure or cancellation.
- `CloudImageInstaller.Checksum` = `.sha256` or `.sha512`; `entry(in:for:_:)` reads `digest  name`, `digest *name` and `SHA256 (name) = digest`; `Distro.checksum: Checksum`.

- [ ] Failing tests for the converter with images built in the test: allocated, zero, unallocated and compressed clusters, a virtual size that is no multiple of the cluster size, version 2 and 3. Refused, each with a reason: backing file, encryption, external data file, corrupt bit, unknown incompatible bit, zstd, subclusters, tables or clusters outside the file, a virtual size over 64 TB, sizes that overflow, a compressed cluster that yields too much or too little, truncation at every table.
- [ ] Implement; tests pass.
- [ ] Failing tests for the three checksum formats, and that a line for another file, algorithm or length is never taken; implement; pass.
- [ ] Convert both real images and compare with `qemu-img convert -O raw` (installed on this Mac): same SHA-256. Record time and memory.
- [ ] Commit.

### Task 2: Ubuntu and Fedora install and boot

**Files:** Modify `CloudImageInstaller.swift`, `CloudInitTests.swift`, `Sources/vitrinectl/main.swift` (help text).

**Interfaces:** Consumes Task 1. Produces `CloudImageInstaller.ubuntu2604`, `.fedora45`, `.all` = Debian, Ubuntu, Fedora.

- [ ] First a test that pins Debian's present user-data byte for byte, for a normal and a Retina display and for headless.
- [ ] Find the user-data by installing real VMs, one at a time: Ubuntu `xubuntu-desktop-minimal` with LightDM, Fedora the group `xfce-desktop` with `base-x` and LightDM; administrator groups `sudo` and `wheel`; automatic login into the X11 session; clipboard helper; CJK fonts; the virtiofs mount under SELinux; no first-run wizard, no upgrade prompt; the lease can be found by MAC.
- [ ] Unit tests for both user-data; parse as YAML like the existing test.
- [ ] Check on each VM: login without a password prompt, `loginctl` says x11, network, SSH, agent installs and connects, `exec`, clipboard both ways with Chinese text, shared folder both ways, seamless mode's window list, display follows the size, shutdown and second boot, headless variant once.
- [ ] Commit.

### Task 3: App, MCP, documentation

**Files:** Modify `InstallationAssistantView.swift`, `Localizable.xcstrings`, `VMCreationJob.swift`, `MCPServer.swift`, `VMCreationJobTests.swift`, `scripts/tests/mcp-create-e2e.py`, `docs/mcp.md`, the four READMEs.

- [ ] `VMCreationJob.Kind` gains `ubuntu = "ubuntu-26.04"`, `fedora = "fedora-45"`; a test that every `CloudImageInstaller.all` id has a kind, and that the command lines are right.
- [ ] The assistant shows the three with a sensible default name (`Ubuntu-26.04`, `Fedora-45`), and changing the choice changes a default name but never one the user typed.
- [ ] Texts in four languages; the roadmap entry goes away and the limits of the spec go in.
- [ ] Commit.

### Task 4: Verification

- [ ] Debian installed once more from this build: same checks as Task 2.
- [ ] One of the new ones created through MCP, one through the app.
- [ ] `docs/verification.md`: what was run, figures, what wasn't. Full suite, commit.
