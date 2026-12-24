# Commands that outlive the connection

**Why:** `exec` waits for its command and stops it when anything between the Mac and the guest breaks: the MCP client
restarts, Vitrine is closed and opened, the agent is updated, a desktop login replaces the headless agent. Builds and
downloads take longer than that, and `exec` ends after an hour at most.

## Decided

- A **job** is a command the guest keeps running by itself. Starting one returns an ID at once. Its state and output are
  files in the guest, so any later connection can read them.
- MCP: `start_job`, `read_job`, `stop_job`, `list_jobs`. Terminal: `vitrinectl job start|read|stop|list`.
- `exec` stays as it is.
- Only through the agent, over vsock or virtio-serial, for agents that announce `jobs`. No SSH fallback: nothing there
  would keep the state.
- Linux and macOS guests now. Windows says that it can't yet: its agent runs in a scheduled task whose end takes child
  processes with it, and that can't be tried without a Windows VM.
- No time limit; `stop_job` ends a job. Not in this version: input for a running command, terminals, restarting jobs
  after the guest restarted.

## Approaches

1. **A supervisor process per job, state in files (chosen).** The agent's own binary, started as `job-run FOLDER`, runs the
   command, writes its output and its end. The agent only reads files, so it can be replaced at any time.
2. The agent keeps the jobs and hands them to its successor: a crash loses them, and exit codes only reach the parent.
3. Shell scripts with `nohup` over `exec`: no agent update needed, but no reliable exit code, stop or "is it still running".

## Details

- Folder `~/.local/state/vitrine/jobs/ID` (macOS: `~/Library/Application Support/Vitrine/jobs/ID`), mode 0700: `job.json`
  (command, start), `output` (stdout and stderr together, in order), `end.json` (exit code or reason, time), `lock`, `stop`.
- The supervisor holds a lock on `lock` while it lives. So: `end.json` there: ended. Lock held: running. Neither: interrupted
  (the guest crashed, or the supervisor was killed). The lock file appears already locked, so that a free one always means this. No process IDs that another process could have by then.
- Linux: `systemd-run --user` gives the job its own unit, as systemd ends everything in the agent's when that restarts.
  Without systemd, and on macOS, a new session is enough.
- The Mac chooses the ID, so a job whose start was cut off can be found with `list_jobs`; nothing is started twice.
- Stopping creates `stop`; the supervisor sends SIGTERM to the process group and SIGKILL to what is left after five seconds. It does
  the same when it is told to end itself (SIGTERM, as when the guest shuts down), so the command ends with it (unless the supervisor is killed outright).
- A command that fills the disk: a reserved file makes room for `end.json`, and the supervisor tries for ten minutes.
- `output` keeps the first 64 MiB; the rest is dropped and the result says so. The command never blocks on it.
- `read_job` returns up to 64 KiB from `offset` and the offset for the next call, or the last 16 KiB without one. `wait`
  (at most 50 s) waits for the command to end.
- 16 jobs at once. Starting one removes ended jobs older than seven days and all but the newest 50.
- Protocol: `jobRequest` 0x59 and `jobResult` 0x5A, JSON. Older agents never see them.
- Jobs belong to the guest account whose agent started them; another account's agent doesn't show them.

## Tested by

Unit tests on both sides, then Fedora on Virtualization.framework and QEMU: a job survives the agent's restart, a login and
logout at the desktop, and Vitrine's end and restart with the VM (suspend); it is reported as stopped after a restart of the guest.
