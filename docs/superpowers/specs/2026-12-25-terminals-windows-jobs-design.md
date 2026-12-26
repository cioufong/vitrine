# Terminals to come back to, and jobs in Windows

**Why:** the last two pieces of issue #38. A job goes on without a connection, but takes no input, so a question, a REPL or
an editor needs SSH, which ends with the connection. Windows guests have no jobs at all.

## Decided

- A **terminal is a job with a pseudo-terminal**: same supervisor, ID, folder, limits, `stop` and `list`. Nothing in the agent
  has to live for it to go on.
- Terminal: `vitrinectl terminal <vm> [-- command]` opens one (the user's shell without a command), `vitrinectl terminal <vm> <id>` comes back
  to it. Ctrl-] leaves it running, as in `vitrinectl console`; the shell's own `exit` ends it.
- MCP: `start_job` takes `terminal: true`; one new tool, `write_job`, types text and named keys. `read_job` returns a terminal's output
  without its escape sequences.
- Through the agent only, over vsock or virtio-serial, with a capability `terminals`. Linux, macOS and Windows guests.
- Windows guests get jobs, with the same commands and answers.
- Not in this version: a terminal tab in the app, sharing one keyboard between two people in an orderly way (both can type), and
  drawing the screen again exactly as it was (see below).

## Approaches

1. **Extend the job supervisor (chosen).** Input reaches it through a pipe of its own; output goes to files as now.
2. The agent holds the terminals: they end when it is updated or a desktop login replaces it, which jobs were made to survive.
3. `tmux`/`screen` in the guest: must be installed, not in Windows, another thing for users to learn.

## Details

- **Input**: a FIFO `input` in the job's folder (Windows: a named pipe that only the same user may open). Never a file, as passwords are typed there.
- **Size**: the request carries rows and columns; the supervisor applies them. On coming back the size is set anew, which makes full-screen programs draw again.
- **Output** of a terminal keeps the newest 8 to 16 MiB in two parts, instead of the first 64 MiB. Offsets go on counting; one that is gone moves to the oldest kept.
- **Coming back** shows the last 16 KiB again. A shell looks as before; a full-screen program draws itself.
- **Following**: a read may wait until there is output past its offset, not only until the end.
- **Windows folder**: next to the agent, where only administrators can write; a label on one in the user's folder could be got around with a link.
- **Windows supervisor**: must not end with the agent's scheduled task. To try in a real guest, in this order: breaking away from the task's job object, then a
  scheduled task per job. The command runs in a job object. Stop sends Ctrl-C and ends what is left after five seconds. The lock is a file opened without sharing.
  Terminals use ConPTY. Output of a job that isn't UTF-8 is converted from the system's code page as it is written, so that offsets stay right.
- Older agents and hosts don't see any of it: new fields are optional, and the host asks only agents with the capability.

## Tested by

Unit tests on both sides. In Ubuntu (both backends), macOS and Windows 11 guests: a shell, a password prompt, a full-screen editor, Ctrl-C, a new size; leaving and coming
back; the agent updated, Vitrine ended, and the VM suspended while it runs; Windows jobs as listed for the other guests in `verification.md`.
