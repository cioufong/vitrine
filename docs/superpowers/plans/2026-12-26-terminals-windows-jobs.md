# Terminals and Windows jobs: plan

**Spec:** `docs/superpowers/specs/2026-12-25-terminals-windows-jobs-design.md`. Executed inline, one commit a task, an independent review at the end.

**Wire (all optional, so old peers don't notice; Go fields in alphabetical order as Swift sorts keys)**
- `JobRequest`: `cols`, `rows` (Int), `input` (bytes), `terminal` (Bool), `waitForOutput` (Bool). New action `write`: input and/or a size.
- `JobInfo.terminal` (Bool). `JobResult.terminalState` (bytes): the private modes in force, only for a terminal read without an offset.
- Capability `terminals`.

**Files in a terminal's folder**: `input` (FIFO), `size` (JSON), `output.<16-digit start offset>` in parts of 8 MiB, the newest two kept.

- [ ] 1. Go, Unix: protocol fields; `store.go` for all platforms, `platform_unix.go`; terminals (`pty_linux.go`, `pty_darwin.go`, `terminal.go`). Tests: echo and exit code; a password prompt isn't in the output; Ctrl-C;
  size applied and applied again; input refused for a job and after the end; stop ends programs in process groups of their own; parts roll and offsets stay; modes found; wait for output.
- [ ] 2. macOS agent: the same, `Jobs.swift` split (`JobTerminal.swift`). The same tests.
- [ ] 3. Host: protocol, `VMControl.JobCall`, `AgentRemoteOps` (capability), `TerminalText` (strip for reading, filter queries from what is shown again), `vitrinectl terminal`, `job write`, MCP `start_job terminal`, `write_job`.
- [ ] 4. Go, Windows: `platform_windows.go` (lock without sharing, `%LOCALAPPDATA%\Vitrine\jobs`), supervisor copy `vitrine-job-<hash>.exe` (an update replaces the agent's own file and ends programs of its name),
  job object, Ctrl-Break, ConPTY, named pipe, output converted to UTF-8 as it is written.
- [ ] 5. Docs (`mcp.md`, README in four languages, help), agent versions, `verification.md`.
- [ ] 6. Guests: Ubuntu on both backends, macOS, Windows 11. Review. PR. After the merge: answer and close #38.
