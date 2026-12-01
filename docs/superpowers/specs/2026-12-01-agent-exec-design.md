# Command execution and file copy over the guest agent

Date: 2026-12-01 · Status: draft for approval · Branch: `feat/agent-exec`

## Intent

The MCP tools `exec`, `push_file` and `pull_file` reach the guest today over SSH/scp
(`AgentInstaller.run/push/pull`), with the account Vitrine's unattended installs create. That means
the guest must run an SSH server and Vitrine must hold that account. The roadmap item
"Command execution and file copy over the guest agent instead of SSH ... as the base for Packer and
Vagrant integrations" removes that dependency: Vitrine already has a guest agent on every guest
type, so commands and files should go through it.

This is the **basic** version: run one command, wait for it to finish, return its output; copy one
file or folder each way. A contributor (al0x99, issue #38) has offered to propose durable jobs and
reattachable terminals over the agent channel later; those build on this work and are out of scope.

## Goals

- `exec`, `push_file`, `pull_file` work through the agent on Linux, Windows **and macOS** guests,
  on both backends (Virtualization.framework and QEMU), with no SSH server in the guest.
- Existing setups keep working: when no agent with the new capability is connected (before login,
  old agent), the MCP tools fall back to SSH as today.
- `exec` returns exit code, stdout and stderr separately, and says whether it timed out or its
  output was cut.
- Each tool result says which path it took (agent or SSH).

## Non-goals

- Jobs that outlive a disconnect or an agent restart, reattachable or interactive terminals (PTY),
  streaming output while a command runs, stdin for exec. (Future work, see #38.)
- Running before a user logs in, or as a different user. The agents run in the logged-in desktop
  session; commands run as that user (Windows: the agent's elevated logon task, as today).
- Making the shared transfer folder writable or using it as a fast path for large files.
- Packer/Vagrant plugins themselves.
- A headless Linux agent (that is #38's PR); this feature works wherever the agent runs.

## Anti-goals (would be a failure even if it works)

- Any guest program other than the host being able to make the agent run commands or write files.
  In particular, **the new requests are refused on the legacy Windows TCP transport** (reachable by
  guest programs, token readable from SMBIOS); only vsock and virtio-serial carry them.
- A command run twice: when the agent path fails after the request was sent (timeout, disconnect,
  non-zero exit), the MCP tool reports that failure and **never** retries over SSH. Fallback only
  happens when the agent was never asked (not connected, or no capability).
- Large transfers starving the display: file chunks must not monopolize the channel that also
  carries frames and input.
- The host writing outside the path it was asked to, or a guest-supplied archive escaping the
  destination folder (absolute paths, `..`, symlinks pointing out) on either side.

## Decisions by Leo

- **On by default** for every VM whose agent supports it (no per-VM switch). The docs say so
  plainly: `control.sock` is only reachable by the Mac user, who can already type, click and take
  screenshots through it; on Windows commands run elevated as the logged-on user.
- **macOS guests: Full Disk Access.** The macOS agent detects whether it has Full Disk Access and
  takes part in the existing permission flow so commands and copies can reach protected folders
  (Desktop, Documents, Downloads, external volumes). See "macOS Full Disk Access" below.

## Constraints

- Wire protocol is defined twice and must stay byte-identical: `Sources/VitrineAgentProtocol/Protocol.swift`
  (host and macOS agent) and `guest/linux-agent/protocol` (Go, Linux and Windows agents), with
  golden tests. One message ≤ 64 MiB.
- The agent accepts one connection, owned by the process running the VM (Vitrine.app or
  `vitrinectl run`). `vitrinectl mcp` reaches it only through the owner's `control.sock`
  (`VMControl`, one JSON line per request, ≤ 1 MiB per line), the same route `text` uses.
- Owner side is `VirtualMachineController.handleControl` (used by both the app and the runner, for
  both backends).
- MCP path policy (`MCPPathPolicy`, `checkPath`, `pullFile`'s placement/confirmation) stays in
  `vitrinectl` and runs before anything is sent.
- Apache-2.0, clean-room; Go agent stays cgo-free, dependencies BSD/MIT only.
- CONTRIBUTING: tested on real guests; state host macOS version and guests in the PR.

## Approaches considered

1. **New request/response messages in the agent protocol, routed through `control.sock`**
   (chosen). Works for every guest and backend because it reuses the one channel that exists.
2. vitrinectl connects to the agent directly — not possible: the agent takes one connection and
   Virtualization.framework's vsock is only reachable from the owner process.
3. An SSH-like service inside the agent on its own port — re-implements SSH, adds a network
   surface. Rejected.

For file contents, two options were weighed:

- **A. Chunks over the agent protocol** (chosen by Leo). Same on all guests/backends; host decides
  where bytes land; needs chunking, folder packing and flow control; slower for big files
  (virtio-serial bandwidth, shared with frames).
- B. Stage files in the existing `transfer` share (as file drop does). Fast and mostly built, but
  the QEMU/Windows SMB transfer share is read-only, so pulling would require a writable share the
  guest can write into the host bundle; and the share must be mounted in the guest. Rejected for
  now; could become a fast path later.

## Design (decided)

### Capabilities

Agents that support the feature add `"exec"` and `"fileCopy"` to `Hello.capabilities`. (`"files"`
is already taken: it means file drop, and old agents announce it, so it must not gate the new
messages — an old agent would drop the connection on an unknown type.) Only when
connected over vsock or virtio-serial; an agent on the Windows TCP fallback does not announce them
and refuses the messages if sent.

### Protocol messages (new types, both implementations)

All carry a request `id` (string, host-chosen UUID) so several can be in flight.

- `execRequest` (host → guest, JSON): `id`, `command`, `timeoutSeconds`, `maxOutputBytes`.
  Shell: `cmd.exe /c` on Windows (matches today's SSH behaviour), `/bin/sh -c` on Linux and macOS.
  Working directory: the user's home.
- `execResult` (guest → host, JSON): `id`, `exitCode` (nil if killed/not started), `stdout`,
  `stderr` (Data/base64, each capped at `maxOutputBytes`), `stdoutTruncated`, `stderrTruncated`,
  `timedOut`, `error` (could not start, refused, …).
- `filePush` (host → guest, JSON): `id`, `path` (guest destination), `kind` (`file` | `tar`),
  `size`, `mode` (optional, POSIX bits for single files).
- `filePull` (host → guest, JSON): `id`, `path` (guest source). Guest answers with `fileHeader`
  (`id`, `kind`, `size`) then chunks.
- `fileChunk` (both directions, **packed binary** like frames): `id`, `seq`, `last` flag, bytes
  (≤ 1 MiB per chunk).
- `fileAck` (both directions, JSON): `id`, `seq` acknowledged — flow control.
- `fileResult` (guest → host for push; host → guest is not needed for pull beyond the final ack):
  `id`, `ok`, `error`.
- `cancel` (host → guest, JSON): `id` — stop an exec (kill it) or abort a transfer.

Message type numbers: a new 0x50–0x5F block, after the existing types.

### Flow control

At most 4 chunks unacknowledged per transfer; the sender waits for `fileAck` before sending more.
This bounds memory on both sides and leaves room on the channel for frames and input.

### Folders

A folder travels as a tar stream (`kind: tar`), produced and consumed in streaming fashion:
Go agents use `archive/tar`; the host and the macOS agent use `/usr/bin/tar` (bsdtar) via a pipe.
Extraction rejects absolute paths, `..` components, device/fifo entries, and symlinks whose target
leaves the destination; it does not follow symlinks while writing. Ownership is not restored.

### Destination semantics (match scp as `push_file`/`pull_file` behave today)

- Destination is an existing folder → the item is placed inside it under its own name.
- Otherwise the destination is the new path; its parent must exist.
- An existing file at the destination is overwritten; the write goes to a temporary name in the
  same folder and is renamed into place only after the last chunk (no half-written files).

### Exec lifecycle in the agent

- Runs the command in its own process group (Unix: `setpgid`; Windows: a job object) so timeout and
  `cancel` kill the whole tree.
- Default timeout 600 s (same as today's SSH exec), maximum 3600 s (set by the host). Output cap per stream: 256 KiB.
- At most 4 commands and 2 transfers at once per agent; more are answered with an error.
- When the session ends (host disconnects), running commands are killed and partial transfers are
  deleted. (Durable jobs are future work.)

### Host side

- `VMControl.Request.Op` gains `exec`, `pushFile`, `pullFile`, with fields `command`,
  `timeout`, `localPath`, `guestPath`; `Response` gains `exitCode`, `stdout`, `stderr` (strings,
  UTF-8 with replacement), truncation/timeout flags, and `via`.
- The 1 MiB control-line limit holds because output is capped at 256 KiB per stream.
- `VirtualMachineController` handles them: checks the agent is connected with the capability
  (otherwise answers with a distinct "agent unavailable" result the client recognizes), sends the
  request, waits for the result, enforces its own deadline slightly above the guest timeout, and
  sends `cancel` on deadline. Fails pending requests when the agent disconnects.
- For pushes the owner reads `localPath` itself (vitrinectl has already applied the path policy);
  for pulls it writes to a temporary file next to `localPath` and renames on success. The final
  placement/confirmation logic in `MCPServer.pullFile` keeps working on top of it.

### MCP and CLI

- `exec`, `push_file`, `pull_file` try the agent path first; on "agent unavailable" (no control
  socket, agent not connected, capability missing) they fall back to SSH exactly as today. Any
  other failure is reported as is, never retried over SSH.
- `exec` gains an optional `timeout` (seconds, default 600 as today, max 3600); it applies to the
  SSH fallback too, so both paths behave the same. *(Builder-check call: 120 s would have broken
  long commands that work today.)* Its text result lists exit
  code, stdout, stderr, flags and `via: agent|ssh`.
- `docs/mcp.md` and the MCP `instructions` text updated: SSH is no longer required when the agent
  runs.
- (Builder's call whether to also add `vitrinectl exec|push|pull` CLI commands; nice to have.)

### macOS Full Disk Access

- macOS has no API to prompt for Full Disk Access; the agent detects it (by probing a protected
  location, e.g. reading `~/Library/Safari` or the user TCC database) and reports it.
- The `requestPermissions` flow (host op, app menu item and banner, `agentLacksPermissions`)
  extends to Full Disk Access: the agent opens System Settings ▸ Privacy & Security ▸ Full Disk
  Access for the person at the guest screen, and restarts to re-announce once granted, as it does for
  Screen Recording and Accessibility today.
- How the host learns the state: a new hello capability such as `"fullDisk"`, alongside the existing
  ones (builder picks the name; it must not change the meaning of existing capabilities).
- Exec and file copy still work without it; anything touching a protected folder may then show a
  consent prompt in the guest and hang until the timeout. When an exec times out or a copy fails on
  a macOS guest without Full Disk Access, the result says so and points to `requestPermissions`.
- Whether the app's permission banner should also nag about Full Disk Access, or only the
  `requestPermissions` action covers it, is the builder's call; prefer not adding a new nag for users
  who only use Coherence.

### Agents

- Go agent (Linux and Windows): new handlers in `agent/`, using the existing worker/job patterns
  where they fit; exec and transfers must not block the read loop.
- Swift macOS agent: same handlers in `guest/macos-agent` (Process, FileHandle, /usr/bin/tar).
- Agent version bumps; old agents simply lack the capabilities, so the fallback covers them.

### Scope of "no SSH"

Only the routing of the three MCP tools (and the wording in the MCP instructions, `create_status`
and `start_vm` messages) changes. Unattended installs still set up OpenSSH and the guest account,
and the agent is still installed over SSH. *(Decided in conversation: basic version.)*

### Calls made during the builder check

- A control-socket owner too old to know the new ops counts as "agent unavailable" → SSH fallback.
- Pulls are written into vitrinectl's private staging folder, so `planDownload`'s per-item checks
  and confirmations still run before final placement.
- Relative guest paths are relative to the user's home; `~` is expanded by the agent.
- Commands get the agent's environment (the logged-in user's session environment).
- A non-zero exit is a normal result (exit code shown), not a tool error.
- If the MCP client goes away while a command runs, the owner's deadline still applies and it
  sends `cancel` when it expires.

## Testing

- Protocol: golden byte-for-byte tests for every new message, in Swift and Go.
- Go unit tests: exec (exit codes, timeout kill of child tree, truncation, concurrency limit),
  tar extraction safety (absolute, `..`, symlink escape), atomic placement, flow control.
- Swift unit tests: control ops with a scripted agent (`SyntheticGuest`/`AgentProbe` style),
  fallback decision (unavailable → SSH; failure → no retry).
- Real guests (recorded in `docs/verification.md`): Debian 13 (VZ), Windows 11 (QEMU,
  virtio-serial; confirm refusal over TCP), macOS (VZ) — exec, push and pull of a file and a folder,
  a 100 MB file while Coherence is on.

## Left to the builder

- Exact field names and type numbers within the 0x50 block; Swift/Go code structure.
- Chunk size and in-flight window may be tuned after measurement (keep memory bounded).
- Whether to add the CLI commands.
- How the Windows agent decodes console output (OEM code page vs UTF-8); at minimum match what SSH
  returns today.
