# VM Backup and Export Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: superpowers:subagent-driven-development.

**Goal:** Export a VM to one checked, optionally encrypted file, and restore it as a new VM.

**Architecture:** `VitrineCore/Backup` holds the format, the export and the restore, without UI. `vitrinectl`
and the app's import/export sheets call it. AppleArchive does compression and encryption.

**Spec:** docs/superpowers/specs/2026-12-23-vm-backup-export-design.md

## Global Constraints
- macOS 14 or later; no new dependency; no sudo. Build and test with `env -u LDFLAGS -u CPPFLAGS swift build|test`.
- The source VM is never changed. An existing file or VM is never replaced.
- A VM or file that failed, was cancelled or wasn't fully checked must not look finished.
- Restored files stay sparse: judge by allocated size, not only by content.
- A backup is untrusted input: no path outside the new package, no access to this Mac's files for its guest.
- Passwords never in arguments, logs, errors or files. Password at least 8 characters.
- 5 GB stays free on the library's disk, 500 MB on others.
- New app strings get ja, zh-Hans and zh-Hant; add only the new entries to `Localizable.xcstrings`.
- Tests use temporary folders, never the real library, and under 1 GB of real disk space.
- No AI attribution in commits.

## Review Focus
- Damage in an unencrypted file, at any byte: refused, and no VM left behind.
- The disk fills up during export or restore: stops early, cleans up.
- A crafted file: `../`, absolute or duplicate paths, offsets past the size, a file not in the manifest, huge sizes.
- Cancel or crash halfway: nothing half-made shows up as a VM or a backup.
- Restoring while the original exists: two VMs with one identity must not happen.

### Task 1: The file format
**Files:** create `Sources/VitrineCore/Backup/BackupArchive.swift`; test `Tests/VitrineCoreTests/BackupArchiveTests.swift`.
**Produces:**
- `struct BackupManifest: Codable, Equatable { version = 1, created: Date, vitrineVersion: String, vmID: UUID, name, guestOS, architecture, backend, installedOS: String?, files: [File] }`, `File { path: String, size: UInt64, dataBytes: UInt64 }`
- `enum BackupError: Error, LocalizedError, Equatable { notABackup, needsPassword, wrongPasswordOrDamaged, damaged(String), newerVersion(Int), passwordTooShort, noSpace(needed: UInt64), exists(String) }`
- `final class BackupCancellation: Sendable { cancel(); isCancelled; check() throws }` throwing `VitrineError.cancelled`
- `BackupArchive.write(manifest:, root: URL, to fd: Int32, password: String?, cancellation:, progress: (UInt64) -> Void, beforePiece: () throws -> Void) throws`
- `BackupArchive.isEncrypted(_ url: URL) throws -> Bool` (`notABackup` for anything else)
- `BackupArchive.readManifest(_ url:, password:) throws -> BackupManifest`
- `BackupArchive.read(_ url:, password:, into root: URL?, cancellation:, progress:, beforePiece:) throws -> BackupManifest`; `root` nil only checks.

Rules: walk data with `SEEK_DATA`/`SEEK_HOLE` where supported, otherwise read all; leave out 64 KiB blocks that
are all zeros. The reader checks everything against the manifest before writing a byte: safe relative path, listed once,
pieces in ascending order without overlap, inside the size, at most 4 MiB. Files are created with
`O_CREAT|O_EXCL|O_NOFOLLOW`, mode 0600. The digest comparison is constant time. A file that shrinks or
can't be read while exporting is an error, never zeros.

- [ ] Tests: round trip with and without a password for sparse (8 GB, 20 MB data), dense, empty and nested files, content and allocated size; `testAnyFlippedByteIsRefused` (200 random positions, plus header and tail); `testAnyCutIsRefused`; `testWrongPassword`; `testShortAndUnicodePassword` (NFC and NFD match); `testCraftedFiles` (each case in Review Focus, built with AppleArchive directly); `testNewerVersion`; `testCancel`; `testZeroBlocksStayHoles`.
- [ ] Implement, all pass, commit.

### Task 2: Export
**Files:** create `Sources/VitrineCore/Backup/VMBackup.swift`; modify `Snapshots.swift` only to share its file list; test `BackupExportTests.swift`.
**Produces:** `VMBackup.export(_ bundle: VMBundle, to url: URL, password: String?, vitrineVersion: String, cancellation:, progress: (Progress) -> Void) throws`; `Progress { stage: preparing|writing|checking, fraction: Double }`; `VMBackup.removeLeftovers()`.

- Under `withExclusiveLock`, refuse a saved state, then clone the files `VMCloner` copies, plus `machine-identifier.bin`, plus any file inside the package that the config refers to (check `boot` kernel and initrd). Clone into `.vitrine-export-<UUID>` in the library, holding an flock on a file in it; release the VM's lock after that. Without `clonefile`, hold the lock and read the package itself; never copy.
- Write to `.<name>.partial-<UUID>` beside the destination, mode 0600, `F_FULLFSYNC`, read back with `F_NOCACHE`, then rename without replacing (`RENAME_EXCL`; where unsupported, check and rename).
- Space rule before and at least every second during. `EFBIG` says that the disk's format can't hold files over 4 GB.
- `removeLeftovers` deletes `.vitrine-export-*` folders in the library whose flock is free; run at the start of an export and at app launch.
- [ ] Tests: `testRefusesRunningAndSuspended`, `testVMCanStartWhileExporting`, `testSourceUnchanged`, `testNeverReplaces`, `testFailureLeavesNothing` (write error, cancel, space), `testLeavesOutSnapshotsLogsAndToken`, `testLeftovers` (one in use, one free), `testIncludesEveryReferencedFile`, `testDamageWhileWritingIsFound` (test hook flips a byte before the check).
- [ ] Implement, all pass, commit.

### Task 3: Restore
**Files:** modify `VMBackup.swift`; test `BackupRestoreTests.swift`.
**Produces:** `VMBackup.restore(_ url: URL, name: String, password: String?, cancellation:, progress:) throws -> Restored`; `Restored { bundle: VMBundle, notes: [Note] }`; `enum Note { newIdentity, sharesLeftOut([String]), externalFilesLeftOut([String]) }`.

- Space first: data bytes of the manifest plus 5 GB. Then `VMBundle.create(at:config:populate:)`, so the VM stays hidden and locked until the digest matched and the config was checked.
- The config comes from the backup but is untrusted: go through **every** property of `VMConfig` and write the decision for each in a table in the report. Shares go; paths outside the package go, or the restore is refused when the VM can't work without them; writable disks must be plain files in the package.
- Same `id` in the library: new `id`, MAC address and machine identifier, and the DHCP host name kept, exactly as `VMCloner` does; share that code. Otherwise all stay.
- ASIF disks on macOS before 26: refuse with that reason.
- [ ] Tests: `testRoundTripKeepsEverything`, `testNewIdentityWhenOriginalExists`, `testKeepsIdentityOtherwise`, `testLeavesOutShares`, `testLeavesOutOutsideFiles`, `testEveryConfigPropertyWasConsidered` (Mirror over `VMConfig`, fails for a new property), `testDamageLeavesNoVM`, `testNameTaken`, `testSpace`, `testCancelLeavesNoVM`.
- [ ] Implement, all pass, commit.

### Task 4: vitrinectl
**Files:** modify `Sources/vitrinectl/main.swift`; test `scripts/tests/backup-cli.sh`.
- `export <name> <file.vitrinebackup> [--password-stdin]`; `import <file.vitrinebackup> [--name N] [--password-stdin]`. `--password` is refused for both with the reason. Default name: the manifest's, made unique as Clone does. Ctrl-C cancels cleanly. Prints progress, notes, and without a password a warning.
- The MCP server gets no tool for it; `testNoBackupTool` pins that.
- [ ] Script: round trip, wrong password, existing destination, Ctrl-C, in a temporary `VITRINE_HOME`. Commit.

### Task 5: The app
**Files:** create `VMExportSession.swift`, `ExportSheet.swift`; modify `VMImportSession.swift`, `ImportSheet.swift`, `ControlCenterView.swift`, `VitrineApp.swift`, `AppModel.swift`, `Localizable.xcstrings`; test `VMExportSessionTests.swift`, `VMImportSessionTests.swift`.
- "Export…" next to Clone, off while the VM runs or is suspended, with a tooltip saying why. Sheet: where to save (default name with the date), password twice or none with the warning, progress with stage, Cancel, Show in Finder.
- Import takes `.vitrinebackup` from the panel and by drop; asks for the password when needed and again after a wrong one; shows name, guest and size; afterwards the notes.
- Quitting during an export asks first, as for an import.
- [ ] Tests for both sessions' steps and strings in three languages. Commit.

### Task 6: Real VMs and docs
- [ ] Export and restore a real Linux VM (QEMU, sparse raw) and a macOS or Windows VM if the Mac has room: boot, compare checksums inside the guest, agent connects. Time and size in `docs/verification.md`.
- [ ] Every sheet looked at in the app in Traditional Chinese.
- [ ] README (four languages), `docs/mcp.md` one line, roadmap line updated. Full test suite. Commit.
