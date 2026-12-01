# Agent Exec and File Copy Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** MCP `exec`, `push_file` and `pull_file` run through Vitrine's guest agent (Linux, Windows, macOS guests; VZ and QEMU), falling back to SSH only when no capable agent was reachable.

**Architecture:** Nine new agent protocol messages (0x50–0x58), mirrored byte-for-byte in Swift (`VitrineAgentProtocol`) and Go (`guest/linux-agent/protocol`). A shared Swift transfer engine (chunking, flow control, safe tar extraction) is used by the host and the macOS agent; the Go agent has its own in a new `remote` package. The VM owner (`VirtualMachineController`) serves three new `control.sock` ops through a host-side `AgentRemoteOps`; `vitrinectl mcp` calls those ops first and falls back to `AgentInstaller` (SSH) only on "agent unavailable".

**Tech Stack:** Swift 6 package (XCTest), Go (no cgo; `archive/tar`, `golang.org/x/sys`), `/usr/bin/tar` (bsdtar) for creating archives on macOS.

**Spec:** `docs/superpowers/specs/2026-12-01-agent-exec-design.md`

## Global Constraints

- Wire format identical in Swift and Go; every new message has a golden test on both sides with the same bytes. JSON keys alphabetical in Go struct tags (matches Swift `.sortedKeys`).
- One message ≤ 64 MiB; chunk payload ≤ 1 MiB (`FileChunk.maxData = 1 << 20`); at most 4 unacknowledged chunks per transfer.
- Capabilities `"exec"` and `"fileCopy"` (macOS also `"fullDisk"` when it has Full Disk Access). Never reuse `"files"` (file drop).
- Agents announce `exec`/`fileCopy` and accept the new messages **only over vsock or virtio-serial**, never over TCP or Unix-socket listeners.
- Exec: `cmd.exe /c <command>` on Windows, `/bin/sh -c <command>` elsewhere; working dir = user home; default timeout 600 s, maximum 3600 s; output cap 256 KiB per stream (`maxOutputBytes = 262_144`).
- Limits per agent: 4 concurrent execs, 2 concurrent transfers; beyond that answer with an error result.
- Host disconnect: agent kills running commands (whole process tree) and deletes partial transfers.
- Destination semantics: existing folder → place inside under the source's name; otherwise the path itself (parent must exist); existing file overwritten via temp file + rename after the last chunk.
- Tar extraction rejects absolute paths, `..`, entries other than regular file/directory/symlink, and symlinks whose target resolves outside the destination; never writes through a symlink.
- SSH fallback only when the agent was never asked (no control socket, owner too old, agent not connected, capability missing). Any failure after the request was sent is reported, never retried over SSH.
- Feature on by default for every VM; no per-VM switch.
- Go agent: `go vet ./... && go test ./...` in `guest/linux-agent`; no new modules (if `go.mod` changes, run `./scripts/make-notices.sh`).
- No AI attribution in commits.

## Review Focus

1. **Exec that spawns a background child** (`sleep 999 &` then exit, or a Windows `start`): timeout/cancel/disconnect must kill the whole tree and the result must return when the shell exits — owned by Task 3 (`TestExecKillsProcessTree`, `TestExecReturnsWhenShellExitsWithBackgroundChild`).
2. **Guest path with `~`, relative path, spaces or non-ASCII names** (e.g. `~/下載/a b.txt`) on push and pull — Task 4 (`TestResolveGuestPath`) and Task 8 (`testResolveGuestPathMacOS`).
3. **Host disconnect mid-transfer** (VM window closed, agent restart): no `.vitrine-partial-*` file left in the guest, host call throws promptly instead of hanging until its deadline — Task 4 (`TestPartialRemovedOnTeardown`) and Task 5 (`testDisconnectFailsPendingOps`).
4. **Empty file and empty folder**, and a file of exactly `maxData` bytes (boundary: last chunk empty vs full) — Task 4 (`TestPushBoundarySizes`) and Task 5 (`testPushPullBoundarySizes`).
5. **Owner too old to know the new ops** (Vitrine.app not updated, new vitrinectl): must fall back to SSH, not fail — Task 7 (`testOldOwnerCountsAsUnavailable`).

---

### Task 1: Swift protocol messages

**Files:**
- Modify: `Sources/VitrineAgentProtocol/Protocol.swift`
- Test: `Tests/VitrineAgentHostTests/RemoteOpsProtocolTests.swift` (create)

**Interfaces:**
- Produces (all `Codable, Equatable, Sendable` unless binary):
  - `MessageType`: `execRequest = 0x50`, `execResult = 0x51`, `filePush = 0x52`, `filePull = 0x53`, `fileHeader = 0x54`, `fileChunk = 0x55`, `fileAck = 0x56`, `fileResult = 0x57`, `remoteCancel = 0x58`.
  - `struct ExecRequest { id: UInt32; command: String; timeoutSeconds: Int; maxOutputBytes: Int }`
  - `struct ExecResult { id: UInt32; exitCode: Int?; stdout: Data; stderr: Data; stdoutTruncated: Bool; stderrTruncated: Bool; timedOut: Bool; error: String? }`
  - `struct FilePush { id: UInt32; path: String; name: String; kind: FileKind; size: Int64; mode: UInt32? }` — `size` −1 when unknown (tar).
  - `enum FileKind: String, Codable { case file, tar }`
  - `struct FilePull { id: UInt32; path: String }`
  - `struct FileHeader { id: UInt32; name: String; kind: FileKind; size: Int64; mode: UInt32? }`
  - `struct FileChunk: Equatable, Sendable { static let maxData = 1 << 20; id: UInt32; seq: UInt32; last: Bool; data: Data }` — **binary**: `u32 id · u32 seq · u8 flags (bit0 = last) · data`, little-endian.
  - `struct FileAck { id: UInt32; seq: UInt32 }`
  - `struct FileResult { id: UInt32; ok: Bool; error: String? }`
  - `struct RemoteCancel { id: UInt32 }`
  - `AgentMessage` cases `.execRequest(ExecRequest)`, `.execResult(ExecResult)`, `.filePush(FilePush)`, `.filePull(FilePull)`, `.fileHeader(FileHeader)`, `.fileChunk(FileChunk)`, `.fileAck(FileAck)`, `.fileResult(FileResult)`, `.remoteCancel(RemoteCancel)`.

- [ ] **Step 1: Write failing tests** `testRemoteOpsRoundTrip` (every new message encodes and decodes to itself), `testFileChunkWireFormat` (`FileChunk(id: 7, seq: 2, last: true, data: [0xAA, 0xBB])` encodes to exactly `0E 00 00 00 55 07 00 00 00 02 00 00 00 01 AA BB`), `testFileChunkRejectsOversize` (decoding a chunk with `maxData + 1` bytes throws), and `testRemoteOpsGoldenJSON` asserting the exact JSON payload bytes of one `ExecRequest(id: 1, command: "echo hi", timeoutSeconds: 600, maxOutputBytes: 262144)` and one `ExecResult(id: 1, exitCode: 0, stdout: "hi\n", stderr: "", …false, error: nil)`; print these bytes once and reuse them in Task 2.
- [ ] **Step 2:** `swift test --filter RemoteOpsProtocolTests` → FAIL (types undefined).
- [ ] **Step 3:** Add the types, `MessageType` cases, encode/decode (JSON for all but `fileChunk`), `AgentSession.handle`'s host-to-guest-only list, and the macOS agent's ignore list in `GuestAgent.handle` so everything compiles.
- [ ] **Step 4:** `swift test --filter RemoteOpsProtocolTests` → PASS; `swift build` → OK.
- [ ] **Step 5:** Commit `Agent protocol: exec and file copy messages (Swift)`.

### Task 2: Go protocol messages

**Files:**
- Modify: `guest/linux-agent/protocol/types.go`, `guest/linux-agent/protocol/codec.go`
- Test: `guest/linux-agent/protocol/protocol_test.go`

**Interfaces:**
- Consumes: the golden bytes printed in Task 1.
- Produces: `TypeExecRequest … TypeRemoteCancel` (0x50–0x58); structs `ExecRequest`, `ExecResult`, `FilePush`, `FilePull`, `FileHeader`, `FileChunk{ID, Seq uint32; Last bool; Data []byte}`, `FileAck`, `FileResult`, `RemoteCancel` with fields matching Task 1 (Go `[]byte` for Swift `Data`, `*int` for `exitCode`, `*string` for `error`, `*uint32` for `mode`); `FileKindFile = "file"`, `FileKindTar = "tar"`; `MaxFileChunk = 1 << 20`.

- [ ] **Step 1:** Add `TestGoldenRemoteOps` with the Swift bytes from Task 1 (JSON and the `FileChunk` binary), and a round-trip test for every new type.
- [ ] **Step 2:** `cd guest/linux-agent && go test ./protocol/` → FAIL.
- [ ] **Step 3:** Implement types and codec cases (binary chunk like frames; reject data > `MaxFileChunk`).
- [ ] **Step 4:** `go vet ./... && go test ./protocol/` → PASS.
- [ ] **Step 5:** Commit `Agent protocol: exec and file copy messages (Go)`.

### Task 3: Go agent — exec

**Files:**
- Create: `guest/linux-agent/remote/exec.go`, `remote/exec_unix.go`, `remote/exec_windows.go`, `remote/exec_test.go`
- Create: `guest/linux-agent/agent/remote.go`, `agent/remote_test.go`
- Modify: `agent/agent.go` (handle cases, capabilities, teardown), `cmd/vitrine-agent/main.go` (set `RemoteOps`)

**Interfaces:**
- Produces:
  - `remote.Exec(ctx context.Context, req protocol.ExecRequest) protocol.ExecResult` — `ctx` cancel = cancel/teardown; timeout from `req.TimeoutSeconds` (clamped to 1…3600); sets `TimedOut`; caps each stream at `req.MaxOutputBytes` (clamped to ≤ 262144) and sets the truncated flags; non-zero exit is a normal result.
  - `agent.Agent.RemoteOps bool` — set by `vsockOrSerial`, `serialLoop` callers and the Windows virtio-serial default; false for `--tcp`/`--unix`. When false, `capabilities()` omits `exec`/`fileCopy` and the session answers any remote-op request with a result whose `error` is `"not available over this transport"`.
  - `session.remote *remoteOps` with `startExec`, `cancel(id uint32)`, `closeAll()` (called from `teardown`).

- [ ] **Step 1: Tests** in `remote/exec_test.go` (Unix; Windows variants guarded by build tags): `TestExecExitCodeAndStreams` (`printf out; printf err >&2; exit 3` → exit 3, stdout `out`, stderr `err`), `TestExecTimeout` (`sleep 30`, timeout 1 → `TimedOut`, nil exit code, returns < 3 s), `TestExecTruncates` (`yes | head -c 300000` → stdout 262144 bytes, truncated true), `TestExecKillsProcessTree` (child writes its pid to a file then `sleep 60`; after timeout the pid is gone), `TestExecReturnsWhenShellExitsWithBackgroundChild` (`sleep 60 & echo started` returns within 2 s with `started`), `TestExecStartFailure` (missing shell path injected via a package var → `Error` set). In `agent/remote_test.go`: `TestRemoteOpsRefusedWithoutTrustedTransport` (capabilities lack `exec`; request answered with the transport error) and `TestExecLimit` (5th concurrent exec answered with an error), `TestTeardownKillsRunningExec`.
- [ ] **Step 2:** `go test ./remote/ ./agent/` → FAIL.
- [ ] **Step 3:** Implement. Unix: `SysProcAttr{Setpgid: true}`, kill `-pgid` on timeout/cancel; don't wait for pipes held open by orphaned children (read pipes in goroutines, close them once the shell exits plus a 1 s grace). Windows: `SysProcAttr.CmdLine = "cmd.exe /c " + command`, assign the process to a job object with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, terminate the job on timeout/cancel. Exec runs off the read loop in its own goroutine; result sent with `conn.Send`.
- [ ] **Step 4:** `go vet ./... && go test ./...` → PASS; `GOOS=windows GOARCH=arm64 go vet ./...` and `GOOS=windows GOARCH=amd64 go build ./cmd/vitrine-agent` → OK.
- [ ] **Step 5:** Commit `Go agent: run commands for the host`.

### Task 4: Go agent — file copy

**Files:**
- Create: `guest/linux-agent/remote/files.go`, `remote/tarsafe.go`, `remote/paths.go`, `remote/files_test.go`, `remote/tarsafe_test.go`
- Modify: `agent/remote.go`, `agent/agent.go`

**Interfaces:**
- Consumes: Task 2 types; Task 3's `session.remote`, limits and `RemoteOps` gating.
- Produces:
  - `remote.ResolveGuestPath(p, home string) (string, error)` — `~` and `~/…` expand to `home`; relative paths are relative to `home`; result cleaned.
  - `remote.Destination(resolved, name string) (final string, err error)` — existing dir → `resolved/name`; else `resolved` with existing parent.
  - `remote.NewReceiver(push protocol.FilePush, home string) (*Receiver, error)`; `(*Receiver).Write(c protocol.FileChunk) (done bool, err error)` (in-order seq or error); `(*Receiver).Abort()`. Temp name `.vitrine-partial-<id>-<random>` in the destination's folder; `file` kind renamed into place on the last chunk (applying `mode` if set); `tar` kind extracted via `ExtractTar` into a temp folder, then its single top-level entry renamed to the final path.
  - `remote.ExtractTar(r io.Reader, dir string) error` — enforces the Global Constraints extraction rules.
  - `remote.NewSender(pull protocol.FilePull, home string) (header protocol.FileHeader, next func() (protocol.FileChunk, error), close func(), err error)` — files streamed as-is; folders streamed as tar (regular files, dirs, symlinks; no ownership).
  - Flow control in `agent/remote.go`: sender waits until `seq - lastAcked < 4`; receiver acks every chunk; guest sends `FileResult` after a push completes or fails.

- [ ] **Step 1: Tests:** `TestResolveGuestPath` (`~`, `~/x`, `x`, `/abs`, `~/下載/a b.txt`), `TestDestinationSemantics` (into existing dir; new path; missing parent → error), `TestPushFileAtomic` (target does not exist until last chunk; overwrite keeps old content until then), `TestPushBoundarySizes` (0 bytes, exactly `MaxFileChunk`, `MaxFileChunk+1`), `TestPushFolderRoundTrip` (sender → receiver reproduces tree incl. empty dir and an internal symlink), `TestExtractTarRejects` (absolute path, `../x`, symlink to `/etc` then file through it, device entry — each an error, nothing written outside), `TestPartialRemovedOnTeardown`, `TestOutOfOrderChunkFails`, `TestTransferLimit` (3rd concurrent transfer refused), `TestPullFlowControl` (sender stops after 4 un-acked chunks).
- [ ] **Step 2:** `go test ./remote/ ./agent/` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** `go vet ./... && go test ./...` → PASS (plus the Windows cross-builds from Task 3).
- [ ] **Step 5:** Commit `Go agent: copy files and folders to and from the host`.

### Task 5: Swift transfer engine and host `AgentRemoteOps`

**Files:**
- Create: `Sources/VitrineAgentProtocol/FileTransfer.swift` (sender/receiver, destination rules, `TarExtractor`), `Sources/VitrineAgentHost/AgentRemoteOps.swift`
- Modify: `Sources/VitrineAgentHost/AgentSession.swift` (add `public var onRemoteOp: ((AgentMessage) -> Void)?`, called for `execResult`, `fileHeader`, `fileChunk`, `fileAck`, `fileResult`)
- Test: `Tests/VitrineAgentHostTests/FileTransferTests.swift`, `Tests/VitrineAgentHostTests/AgentRemoteOpsTests.swift`

**Interfaces:**
- Consumes: Task 1 types.
- Produces:
  - `public struct TarExtractor { public static func extract(_ tarFile: URL, into dir: URL) throws }` — minimal ustar/pax/GNU-longname reader enforcing the extraction rules (no `/usr/bin/tar` for extraction).
  - `public final class FileSender` — `init(item: URL, id: UInt32) throws` (folders via `/usr/bin/tar -cf - --no-mac-metadata -C <parent> <name>` piped), `var header: (name: String, kind: FileKind, size: Int64, mode: UInt32?)`, `func nextChunk() throws -> FileChunk?`, `func close()`.
  - `public final class FileReceiver` — `init(id: UInt32, name: String, kind: FileKind, mode: UInt32?, destination: URL) throws` (destination = final path already resolved), `func write(_ chunk: FileChunk) throws -> Bool` (true when complete), `func abort()`; same temp/rename rules as Task 4.
  - `public enum FileDestination { static func resolve(_ path: URL, name: String) throws -> URL }` — same semantics as `remote.Destination`.
  - `@MainActor public final class AgentRemoteOps` (`init(session: AgentSession)`; installs `onRemoteOp`):
    - `func exec(_ command: String, timeout: TimeInterval) async throws -> ExecResult`
    - `func push(_ local: URL, to guestPath: String) async throws`
    - `func pull(_ guestPath: String, into folder: URL) async throws -> URL` (returns the received item inside `folder`)
    - `func failAll(_ error: Error)` (called when the session closes)
    - Errors: `public enum RemoteOpsError: Error { case unavailable(String); case guest(String); case timedOut; case disconnected }`; `.unavailable` is thrown **only before anything is sent** (session not ready, capability missing).
    - Owner deadline: exec → `timeout + 15 s`, then sends `RemoteCancel` and throws `.timedOut`; transfers → 3600 s.

- [ ] **Step 1: Tests:** `FileTransferTests`: `testTarExtractorRejects` (same four cases as Go, using tar fixtures generated in the test with Go-compatible headers written by a tiny test helper), `testFolderRoundTripThroughTar` (`FileSender` → `FileReceiver`), `testReceiverAtomicOverwrite`, `testPushPullBoundarySizes`. `AgentRemoteOpsTests` against a scripted guest on a socketpair (pattern of `SyntheticGuest`): `testExecReturnsGuestResult`, `testUnavailableWithoutCapability` (nothing sent), `testDisconnectFailsPendingOps` (throws `.disconnected` immediately), `testExecDeadlineSendsCancel`, `testPushRespectsAckWindow` (guest withholds acks → host stops at 4 chunks), `testPullWritesIntoFolder`.
- [ ] **Step 2:** `swift test --filter "FileTransferTests|AgentRemoteOpsTests"` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same filter → PASS; full `swift test` → PASS.
- [ ] **Step 5:** Commit `Host: exec and file copy over the agent`.

### Task 6: Owner `control.sock` ops

**Files:**
- Modify: `Sources/VitrineCore/VMControl.swift`, `Sources/VitrineVZ/VirtualMachineController+USB.swift` (`handleControl`), `Sources/VitrineVZ/VirtualMachineController.swift` (create/destroy `AgentRemoteOps` with the session; `failAll` on close)
- Create: `Sources/VitrineVZ/VirtualMachineController+Remote.swift`
- Test: `Tests/VitrineVZTests/VMControlTests.swift`

**Interfaces:**
- Consumes: Task 5 `AgentRemoteOps`, `RemoteOpsError`.
- Produces:
  - `VMControl.Request.Op`: `exec`, `pushFile`, `pullFile`. Request fields: `command: String?`, `timeout: Int?`, `localPath: String?`, `guestPath: String?`.
  - `VMControl.Response` fields: `exitCode: Int?`, `stdout: String?`, `stderr: String?` (UTF-8, invalid bytes replaced), `stdoutTruncated: Bool?`, `stderrTruncated: Bool?`, `timedOut: Bool?`, `agentUnavailable: Bool?`, `hint: String?`; pull returns the received item in `paths`.
  - `VMControl.remoteTimeout(forExec seconds: Int) -> TimeInterval` = `seconds + 30` (client read timeout).
  - Controller: `func handleRemote(_ request: VMControl.Request) async -> VMControl.Response`; `RemoteOpsError.unavailable` → `ok: false, agentUnavailable: true`.

- [ ] **Step 1: Tests:** `testExecOpRoundTripsThroughOwner` (scripted guest), `testRemoteOpsWithoutAgentAreUnavailable`, `testPullOpWritesIntoGivenFolder`, `testResponseFitsControlLine` (two 256 KiB streams of worst-case bytes encode to < 1 MiB).
- [ ] **Step 2:** `swift test --filter VMControlTests` → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** Same → PASS.
- [ ] **Step 5:** Commit `Control socket: exec, push and pull through the agent`.

### Task 7: MCP routing, fallback and docs

**Files:**
- Create: `Sources/vitrinectl/RemoteRouting.swift`
- Modify: `Sources/vitrinectl/MCPServer.swift` (tools `exec`, `push_file`, `pull_file`, `instructions`, `create_status`/`start_vm` wording), `docs/mcp.md`, `README.md` + `README.zh-Hant.md` + `README.zh-Hans.md` + `README.ja.md` (roadmap line removed, feature listed)
- Test: `Tests/VitrineVZTests/RemoteRoutingTests.swift` (or the existing vitrinectl test target if one exists)

**Interfaces:**
- Consumes: Task 6 ops and response fields.
- Produces:
  - `enum RemoteRouting { enum Path { case agent, ssh } ; static func shouldFallBack(_ response: VMControl.Response?, error: Error?) -> Bool }` — true only for: no control socket (`VMControl.send` connect failure), `agentUnavailable == true`, or an owner that failed to decode the request (old owner; the error text from `JSONDecoder`/unknown `op`). Everything else false.
  - `exec` tool: new optional `timeout` (number, default 600, max 3600; also passed to the SSH path). Text result: first line `via agent` / `via SSH`, then `exit code N` (or `timed out`), then `stdout:` and `stderr:` sections, with `(truncated)` marks and the `hint` if present.
  - `push_file`/`pull_file` results end with `(via agent)` / `(via SSH)`. `pull_file` passes its existing staging folder as `localPath`, then runs the existing `planDownload`/`place` unchanged.

- [ ] **Step 1: Tests:** `testFallsBackWhenNoControlSocket`, `testFallsBackWhenAgentUnavailable`, `testOldOwnerCountsAsUnavailable` (owner replies to an unknown op with its decode-failure error), `testNoFallbackAfterAgentFailure` (`timedOut`, non-zero exit, `guest` error → false), `testExecResultFormatting`.
- [ ] **Step 2:** run the tests → FAIL.
- [ ] **Step 3:** Implement; update docs: SSH not required when the agent runs; feature is on for every VM with a current agent; `control.sock` is reachable only by the Mac user; Windows commands run elevated as the logged-on user; macOS guests need Full Disk Access for protected folders.
- [ ] **Step 4:** `swift test` → PASS.
- [ ] **Step 5:** Commit `MCP: exec and file copy through the agent, SSH as fallback`.

### Task 8: macOS agent — exec and file copy

**Files:**
- Create: `guest/macos-agent/Sources/RemoteOps.swift`
- Modify: `guest/macos-agent/Sources/GuestAgent.swift` (capabilities, dispatch, `detach` cleanup), `guest/macos-agent/Sources/Listener.swift` only if needed to confirm vsock-only
- Test: `Tests/MacInputInjectorRegression/` is input-specific; create `Tests/MacAgentRemoteOpsTests/MacAgentRemoteOpsTests.swift` and a matching `.testTarget` in `Package.swift` depending on `vitrine-agent` and `VitrineAgentProtocol`

**Interfaces:**
- Consumes: Task 1 types; Task 5 `FileSender`, `FileReceiver`, `FileDestination`.
- Produces: `final class MacRemoteOps` with `exec(_ req: ExecRequest, send: @escaping (AgentMessage) -> Void)`, `push(_:)`, `chunk(_:)`, `ack(_:)`, `pull(_:)`, `cancel(_ id: UInt32)`, `closeAll()`; `static func resolveGuestPath(_ p: String) -> URL` (same rules as Go `ResolveGuestPath`).

- [ ] **Step 1: Tests:** `testExecExitCodeAndStreams`, `testExecTimeoutKillsTree` (Process launched with its own process group via `posix_spawnattr_setpgroup`-equivalent; kill `-pgid`), `testResolveGuestPathMacOS`, `testExecLimit`.
- [ ] **Step 2:** `swift test --filter MacAgentRemoteOpsTests` → FAIL.
- [ ] **Step 3:** Implement; add `"exec"`, `"fileCopy"` to the hello capabilities (the macOS agent listens only on vsock).
- [ ] **Step 4:** Same → PASS; `swift build` → OK.
- [ ] **Step 5:** Commit `macOS agent: run commands and copy files for the host`.

### Task 9: macOS Full Disk Access

**Files:**
- Modify: `guest/macos-agent/Sources/GuestAgent.swift` (`requestPermissions`, capabilities), `Sources/VitrineVZ/VirtualMachineController.swift` (`agentLacksFullDiskAccess`), `Sources/VitrineVZ/VirtualMachineController+USB.swift` (`.requestPermissions` case), `Sources/VitrineVZ/VirtualMachineController+Remote.swift` (hint)
- Create: `guest/macos-agent/Sources/FullDiskAccess.swift`
- Test: `Tests/VitrineVZTests/FullDiskAccessHintTests.swift`

**Interfaces:**
- Produces:
  - `enum FullDiskAccess { static var isGranted: Bool }` — probe: `open(~/Library/Application Support/com.apple.TCC/TCC.db, O_RDONLY)` succeeds.
  - Capability `"fullDisk"` when granted.
  - `requestPermissions` also covers Full Disk Access: when missing, open `x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles` (after Screen Recording/Accessibility if those are missing too) and restart to re-announce when it changes (existing 1 s polling timer).
  - `VirtualMachineController.agentLacksFullDiskAccess: Bool` (macOS guest, agent has `exec`, lacks `fullDisk`). `agentLacksPermissions` and the app's banner stay unchanged (no new nag for Coherence-only users).
  - `.requestPermissions` handling: proceeds when `agentLacksPermissions || agentLacksFullDiskAccess`.
  - Remote result `hint` when `agentLacksFullDiskAccess` and the exec timed out or a transfer failed: `"Vitrine Agent doesn't have Full Disk Access in this macOS guest, so protected folders (Desktop, Documents, Downloads, external volumes) may wait for a prompt in the guest. Ask the person at the guest to allow it: vitrinectl agent permissions <name> (or the Request Permissions menu item)."` — use the real CLI/menu names found in `main.swift`/`VitrineApp.swift`.

- [ ] **Step 1: Tests:** `testHintOnlyForMacGuestsWithoutFullDisk`, `testRequestPermissionsProceedsWhenOnlyFullDiskMissing`.
- [ ] **Step 2:** run → FAIL.
- [ ] **Step 3:** Implement.
- [ ] **Step 4:** `swift test` → PASS.
- [ ] **Step 5:** Commit `macOS agent: Full Disk Access for commands and copies`.

### Task 10: Versions, real-guest verification, docs

**Files:**
- Modify: agent version constants (Go `agent.Version`, macOS `GuestAgent.version`), `docs/verification.md`

- [ ] **Step 1:** Bump both agent versions; rebuild agents and app (`./scripts/build-cli.sh` and the app/agent build scripts in `scripts/`).
- [ ] **Step 2:** Real guests (record host macOS version and guest builds): Debian 13 (VZ), Windows 11 arm64 (QEMU, virtio-serial), macOS (VZ). For each via MCP: `exec` (`uname -a` / `ver`, a non-zero exit, a timeout), `push_file` and `pull_file` of a file and of a folder, a 100 MB file while Coherence is on (display stays responsive), and that results say `via agent`. Windows: start the agent with `--tcp` and confirm it announces no `exec`/`fileCopy`. macOS: copy into `~/Desktop` with and without Full Disk Access (hint shown without it). Old agent / agent stopped → `via SSH`.
- [ ] **Step 3:** Write the results into `docs/verification.md` (dated).
- [ ] **Step 4:** `swift test` and `cd guest/linux-agent && go vet ./... && go test ./...` → PASS.
- [ ] **Step 5:** Commit `Verification: exec and file copy over the agent`.
