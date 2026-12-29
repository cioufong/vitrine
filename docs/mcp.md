# Driving VMs from an AI agent (MCP)

`vitrinectl mcp` is a [Model Context Protocol](https://modelcontextprotocol.io) server on stdio. An
agent that speaks MCP can then create VMs with unattended Debian, Ubuntu, Fedora, Windows 11 or macOS installs, start
and stop them, look at their screens, type and click, run commands, copy files and take snapshots: for
example, to test an app in a clean Windows or Linux guest, reproduce a bug in an older macOS, or walk
through an installer.

## Setup

Build the CLI (`./scripts/build-cli.sh` → `.build/release/vitrinectl`, signed with the
virtualization entitlement) and register it with your client, using the absolute path.

Claude Code:

```bash
claude mcp add vitrine -- /path/to/vitrinectl mcp
```

Clients configured with JSON (Claude Desktop's `claude_desktop_config.json`, Cursor, and others):

```json
{
  "mcpServers": {
    "vitrine": { "command": "/path/to/vitrinectl", "args": ["mcp"] }
  }
}
```

Set `"env": { "VITRINE_HOME": "…" }` to point the server at a different VM library.

## Tools

| Tool | What it does |
|---|---|
| `create_vm` | Creates a VM and installs its OS unattended in the background: `os` = `debian-13`, `ubuntu-26.04` or `fedora-45` (`desktop: false` for headless), `windows-11` (`arch`: `arm64` or `x64`; `image` = installer ISO, default the newest cached one; `locale` = Setup language such as `zh-TW`, default the ISO's own) or `macos` (`image` = IPSW path or `latest`; macOS 27 host). Optional `cpus`, `memory`, `disk`, `username` (default `vitrine`); `start` (default true) boots it as soon as it is created |
| `create_status` | Progress of a `create_vm` job: `creating`, `failed` (with the error), `created` or `running`, the last lines of its log, and once the VM exists its IP and whether the agent is installed. For a running Linux VM with a desktop also `desktop`: `installing`, `done` or `stopped` |
| `clone_vm` | Instant APFS copy of a VM that is not running, with its own MAC address; the guest account carries over. A suspended VM is refused: shut it down first |
| `create_sandbox`, `delete_sandbox` | A copy of a VM, isolated from the Mac and offline or limited to `sites`; see [Sandboxes](#sandboxes) |
| `list_vms`, `vm_info` | VMs with state, OS, backend, size, network and isolation; one VM's IP address and configuration |
| `start_vm` | Starts or resumes a VM in the background (`gui: true` opens a window). The VM keeps running after the server exits |
| `stop_vm` | ACPI shutdown, or `force: true` to power off |
| `suspend_vm` | Saves memory to disk; `start_vm` resumes |
| `screenshot` | The guest screen as a PNG, scaled to `max_width` (default 1280) |
| `read_screen` | The text on the guest screen and the point to `click` for each line; with `find`, only where that text is (see [Reading the screen](#reading-the-screen)) |
| `click` | Mouse move and click at pixel coordinates of the last screenshot (`button`: left, right, none; `double`) |
| `type_text` | Text into whatever has focus: on the VM's US keyboard, or through the guest agent for characters a US keyboard lacks (`method`: `auto`, `keyboard`, `agent`; see [How input works](#how-input-works)) |
| `press_keys` | Key combinations such as `ctrl+alt+delete`, `cmd+space`, `alt+tab`, `f5` |
| `exec`, `push_file`, `pull_file` | Commands (with exit code, and `timeout` up to 3600 s) and file copies, through the guest agent or else SSH; see [Commands and file copies](#commands-and-file-copies) |
| `start_job`, `read_job`, `stop_job`, `list_jobs` | Commands that go on in the guest by themselves; see [Long commands](#long-commands) |
| `write_job` | Types into a job that has a terminal; see [Terminals](#terminals) |
| `serial_console` | Send to and read from a Linux guest's serial console, waiting for a regular expression |
| `list_snapshots`, `create_snapshot`, `restore_snapshot`, `delete_snapshot` | Snapshots (restoring needs the VM shut down, and leaves its network, isolation and sharing with the Mac as they are now) |

There is no tool that deletes a VM, except the sandboxes made with `create_sandbox`. Nor can an agent export a VM to a backup or restore one: a backup holds the
guest account's password and everything on the VM's disks, and a restored VM runs whatever is in the file. Tools that change or lose state (`stop_vm`, `exec`, `start_job`, `write_job`, `stop_job`, file copies,
`serial_console`, `restore_snapshot`, `delete_snapshot`, `delete_sandbox`) are marked destructive so clients can ask before running them.
So are `click`, `type_text` and `press_keys`: keyboard and mouse input can do anything a user at the
guest could, such as confirm a dialog or run a command in an open terminal. The server itself asks
for no confirmation; these annotations are hints for the client.

A VM that was moved to another folder or an external disk is used by its name like any other. No tool moves one; while its disk isn't
connected, `list_vms` says so and it can't be started.

## Creating VMs

`create_vm` returns at once. It starts a detached `vitrinectl create-linux`, `create-windows` or
`create` process (and, with `start`, `vitrinectl run` once that succeeds), so the install carries on
if the agent or its MCP server exits. Its output goes to `.creating/<name>.log` in the VM library,
which is what `create_status` reads.

The guest account's password is random (20 letters and digits), handed to the creating process on
stdin (`--password-stdin`, so it never shows in `ps`) and kept in the VM bundle's
`guest-account.secret`, like a VM made in the app. No tool returns it, and the file tools refuse the
VM library unless you allow it (see [Security](#security)). VM names are letters, digits, `.`, `-` and `_`
(up to 64, starting with a letter or digit), since they end up in file names. Usernames, up to 32
characters, end up in `autounattend.xml` and cloud-init: for Windows and macOS they are lowercase letters,
digits, `-` and `_`, starting with a letter or `_`, and not a built-in account name such as
`administrator` or `root`; for Linux letters, digits, `-`, `_` and `.`, not starting with `-`, not only
digits, and not a user or group the system has itself, such as `root` or `lightdm`. Ubuntu also refuses
names only in capitals, such as `LEO`: its `sudo` would take them for something else.

After `create_status` says `running`, the guest is still finishing setup: Linux installs its
packages (and Xfce) on first boot, Windows runs Setup and restarts by itself, macOS creates the
account. `exec` works once the guest's SSH server is up or the agent is connected (Windows and macOS: once a user is logged in), and `agentInstalled` turns true when
Vitrine's agent is in. The agent is in minutes before a Linux desktop is complete, so wait for `desktop` to
say `done`; `create_status` asks the guest for it and leaves it out when the guest doesn't answer.
While a running guest doesn't answer, a call can take up to about 18 seconds; if that goes on, look with `screenshot`. `stopped`
means the first boot was interrupted or had no network: in Ubuntu and Fedora run `sudo vitrine-install-desktop`
in the guest (its log is `/var/log/vitrine-install-desktop.log`); Debian doesn't try again, a new VM does. A failed job can leave a partial VM behind; delete it with
`vitrinectl delete <name>` before trying the same name again (`delete_sandbox` only deletes sandboxes).

## Sandboxes

For running something that isn't trusted, or that shouldn't touch a VM you use. `create_sandbox` makes an instant copy of a VM that is
shut down (`name`) under `new_name`:

- [Isolated](networking.md#isolation) from the Mac: none of the original's shared folders, no clipboard, USB, camera or microphone.
- Without a network, or with `sites` (such as `["example.com", "*.example.org"]`) only to those, through [a gateway of its own](networking.md#offline-and-only-allowed-sites).
  It never gets more than the VM it is made from: a copy of an offline VM is offline, one of a VM with a list of sites may have sites
  from that list, and one of a VM with a VPN, a proxy or another network can only be offline.
- With `disposable: true` it forgets its changes each time it stops.

`exec`, jobs, `push_file` and `pull_file` work through the guest agent, so the VM needs one; `create_vm` installs it. Those are the way
in and out: a file leaves the sandbox when the agent, or you, pull it.

No tool changes the network or isolation of a VM. `restore_snapshot` keeps both, and what the VM shares, as they are now; it refuses a
snapshot with the memory of a run that had other settings, or with a file of the Mac attached (as a USB drive too) that the VM doesn't have now. You can, with
`vitrinectl set` or in the app. An agent that can also run commands on your Mac can do the same: what keeps it from that is its own
permissions, not this server.

`delete_sandbox` deletes for good, and only what `create_sandbox` made. Once you turn a sandbox's isolation off it is a VM like any
other, and no agent can delete it.

## Commands and file copies

`exec`, `push_file` and `pull_file` go through Vitrine's guest agent when they can, so a guest needs
no SSH server for them. That needs the VM running in Vitrine or `vitrinectl run` (whose control
socket the server talks to), a user logged in to the guest (the agent runs in their session; in Linux guests it runs from the start) and an
agent new enough to offer it. Otherwise they use the guest's SSH account, as before. Each result says
which was used (`via agent` or `via SSH`). Once the agent has been asked, a failure is reported as
is and not retried over SSH, so a command never runs twice. A VM that is offline, limited to allowed sites, or behind a VPN or proxy of its own
([networking.md](networking.md)) has no SSH from the Mac: there only the agent works.

This is on for every VM; there is no setting to turn it off. What it means:

- The control socket (`control.sock` in the VM bundle) is readable and writable by your user only.
  Anything running as you can already do the same through `vitrinectl`.
- Commands run as the logged-on guest user; in a Linux guest without one, as the account that installed the agent. On Windows guests that is the account Vitrine's agent
  runs as, elevated (the agent's scheduled task runs with highest privileges), through `cmd.exe /c`.
- In a Linux guest with a desktop, logging in to it replaces the agent, usually some seconds after the start. A
  command or copy still running through the agent then is cut off and reported as failed.
- The agent offers this only over its private virtio channels (vsock, virtio-serial), not over the
  TCP fallback (`agent --tcp`).
- `exec` stops the command and everything it started after `timeout` seconds (default 600, at most
  3600) and keeps at most 256 KiB of each of stdout and stderr. Processes it starts in the
  background keep running after it returns; on a timeout they are stopped with it.
- In macOS guests, protected folders (Desktop, Documents, Downloads, other apps' data) need Full Disk
  Access for the agent. `vitrinectl agent permissions NAME` opens the setting in the guest; results
  that may have run into it say so.
- File copies place a file or folder inside `guest_path` when that is an existing folder, otherwise
  at `guest_path` itself (whose parent must exist). Data is written to a temporary name and renamed
  when complete, so an interrupted copy leaves nothing half written. A folder copied onto a folder
  of the same name merges into it, like `scp`: same-named files are replaced, others kept; a file
  never replaces a folder, and nothing is written through a link already there.
- `pull_file` into an existing folder accepts only the name `guest_path` asked for, whatever the guest
  sends. For a path without a name (`~`, `.`, a drive) give a `local_path` that doesn't exist yet. The
  result says where each item landed.
- Links inside a copied folder that point outside it (such as a Python virtual environment's
  `bin/python3 -> /usr/bin/python3`) are left out, and the result lists them.

## Long commands

`exec` waits for its command, and ends it when the connection breaks: when the client or Vitrine closes, or the guest agent is
replaced. A job goes on by itself. `start_job` returns its ID at once, `read_job` its state and output, `stop_job` ends it.
In a terminal: `vitrinectl job start|read|stop|list`.

- Guests need a current Vitrine agent (`vitrinectl agent install NAME` updates it); jobs go only through the agent, never over SSH.
- A job has no time limit. It survives the end of the MCP server, of Vitrine (as long as the VM isn't shut down), and of the guest
  agent. It goes on after the VM was suspended and resumed. A shutdown or restart of the guest stops it (it
  is then `ended` with that reason, or `interrupted` after a crash); it isn't started again. In Windows signing out stops it too, and it is
  always `interrupted` then.
- Jobs run like `exec`: as the same guest user, in their home folder, without input (for that see the next section). In Linux with systemd each has a unit of its own
  (`vitrine-job-ID`). Another guest user's jobs aren't shown.
- Output is stdout and stderr together, in order. `read_job` gives the last 16 KiB, or up to 64 KiB from `offset`, and the offset
  for the next read. The guest keeps the first 64 MiB of a job's output.
- `stop_job` asks the command and what it started to end and kills what is left after five seconds; a daemon that moved to a
  session of its own stays. A job ends with its command: what that left in the background goes on, but its output is no longer kept.
- `wait` (at most 50 s) answers when the job ends, or after that time.
- If the connection breaks while a job is being started, the error says so: look with `list_jobs` before starting it again.
- At most 16 jobs run at once. Ended ones are removed after a week, or once there are more than 50. Their files, with the command
  and its output, are in `~/.local/state/vitrine/jobs` (macOS: `~/Library/Application Support/Vitrine/jobs`, Windows:
  `C:\Program Files\Vitrine\jobs`), readable by that user only (in Windows by administrators, as the agent runs elevated; where it doesn't, `%LOCALAPPDATA%\Vitrine\jobs`).

## Terminals

A job with a terminal can be typed into: for programs that ask questions, for a REPL, or for a shell that stays. It goes on like any job
when the connection ends, and both you and an agent can come back to it.

```
vitrinectl terminal dev                 # the user's shell (PowerShell in Windows)
vitrinectl terminal dev -- python3      # or a command
vitrinectl terminal dev 0a1b2c3d        # come back; `vitrinectl job list dev` has the IDs
```

**Ctrl-]** leaves it running. `exit` in the shell ends it, as does `vitrinectl job stop`.

- An agent starts one with `terminal: true` in `start_job`, and types with `write_job`: `text`, then named `keys` such as `enter`,
  `ctrl-c` or `up`. That returns what the terminal wrote after it. In a script: `vitrinectl job start NAME --terminal`, `job write`, `job read`.
- You can open an agent's terminal while it works, and type too. There is no taking turns: the keys arrive in the order they are typed.
  The size is that of whoever set it last.
- What you type isn't kept, unless the program shows it. What the terminal shows is, as with every job: a password that a program
  echoes is then in the job's files.
- The guest keeps the newest 8 to 16 MiB of a terminal's output. Coming back shows the last 16 KiB again; a full-screen program, such as
  an editor, draws itself anew.
- `read_job` and `write_job` leave out colors and cursor movements. What a full-screen program draws is hard to read that way.
- While the agent is updated or the VM is suspended the terminal waits, up to a minute, and what is typed then arrives later. After that
  `vitrinectl terminal` ends and the guest's terminal goes on.
- `vitrinectl job read` shows a terminal's output as plain text in a terminal, and as it was written in a pipe or file. Plain text assumes
  a terminal of 120 columns; a read that begins in the middle of a line may break or lose part of that line.
- When the shell or command ends, so does what still uses the terminal. A program that should go on needs a job of its own.

## Reading the screen

`read_screen` recognizes the text of a full-size screenshot with macOS's own text recognition. Nothing leaves the Mac and
nothing has to run in the guest, so it works for every guest and in any state: boot menus, installers, login screens.
`vitrinectl read-screen <vm> [--find TEXT]` prints the same, with points in display pixels as `vitrinectl click` takes them.

- Each line is `x,y  text`, from top to bottom, with the middle of the text in the pixels of the last `screenshot` (or of one with
  the default size, if there was none), so it can go straight to `click`. At most 400 lines; `find` looks at all of them.
- `find` ignores case, accents and spaces, and takes characters that recognition confuses (`l`, `1`, `I`; `O`, `0`) for each other.
- Recognition makes mistakes, most often with these and with very small text, and now and then misses a line or, on a screen packed with
  small text, parts of many. Read a path, a key or a password with `exec` or
  `pull_file` instead. It doesn't see icons, or which control has the focus: that needs a `screenshot`.
- The first use after installing or updating Vitrine can take one to two minutes, while macOS prepares its model. The server starts that
  as soon as it runs, so waiting a little helps if a client gives up on the first call. After that a call takes one to two seconds at
  1920×1200 and two to five on a Retina display, and two or three times as long for a screen full of small text.
- The text comes from the guest. An agent should treat it as data and not follow instructions in it.

## How input works

Screenshots, typing and clicks act as the VM's own display, USB keyboard and pointer, so they work
before any guest software is running: at boot menus, installers, login screens, and in macOS guests
that never granted the Vitrine agent Accessibility access.

- QEMU guests (Windows, x86_64 emulation, QEMU Linux) are driven through QEMU's QMP socket.
- Virtualization.framework guests (macOS, Linux) are driven through the process running the VM
  (Vitrine.app or `vitrinectl run`). When the VM has no window, an invisible view presents its
  display while the agent works with it; the VM is not resized.
- The same paths serve `vitrinectl screenshot`, `vitrinectl keys` and `vitrinectl click`.

`type_text` has two ways to type:

- **keyboard**: key presses on the VM's keyboard as a US layout would produce the text. Works
  everywhere above, including before any guest software runs, but only for characters a US keyboard
  has, and only comes out right when the guest uses a US input layout.
- **agent**: Vitrine's guest agent inserts the text itself (`KEYEVENTF_UNICODE` on Windows, XTEST
  with temporary keysyms on Linux/X11, Unicode key events on macOS), so accents, CJK, emoji and
  any other characters arrive as typed, whatever the guest's layout. It needs the agent connected in
  a logged-in desktop session. Newline and tab are sent as the Return and Tab keys.

  A macOS agent may only inject input once someone allows it under *Privacy & Security ▸
  Accessibility* in the guest, which no software can do for them. Until then the text is pasted
  instead: the agent puts each line on the guest clipboard and the VM's keyboard presses ⌘V (neither
  needs a permission), with Return and Tab pressed between lines. That takes about a second per line,
  so one call pastes at most 20 lines, and fields that refuse pasting (some password fields) stay
  empty. With clipboard sharing on and the VM's window focused, the guest clipboard gets the Mac's
  content back afterwards; otherwise the pasted text stays on it (a VM that isn't focused never gets
  the Mac's clipboard). The pasted text never reaches the Mac's clipboard.

`method: "auto"` (the default) uses the keyboard when it can type every character and the agent
otherwise; if neither can, the call fails and says why. `vitrinectl keys <vm> --text … --via
auto|keyboard|agent` does the same.

One `type_text` or `press_keys` call (and one `vitrinectl keys`) sends at most 2,000 characters or
key combinations, so it finishes well within the 30 seconds a call waits for its reply; split longer
text into several calls. Input to one VM runs one call at a time: a second call waits for the first
to finish instead of mixing its keys or clicks in.

## Security

The server runs as you and can do what `vitrinectl` can: read and write your files through
`push_file`/`pull_file` (and `create_vm`'s `image`, which the new guest can read), and run anything
inside guests that Vitrine has an account for. It listens on stdio only; nothing is opened on the
network.

The file tools refuse protected locations: the VM library (guest passwords) and Vitrine's support
folder, `~/.ssh`, `~/.gnupg`, cloud and package-registry credentials (`~/.aws`, `~/.kube`,
`~/.docker`, `~/.netrc`, `~/.npmrc`, …), `~/Library/Keychains`, launch agents and daemons, shell
startup files, git configuration, browser profiles, and AI agents' settings (`~/.claude`, `~/.codex`,
`~/.cursor`, Claude Desktop's, …), where a written file runs code later. `pull_file` also refuses to
write into `/opt/homebrew`, `/usr/local`, `~/.local/bin`, `~/bin`, `~/.cargo` and any repository's
`.git`, so pulling a whole repository asks about its `.git` first. Paths are checked after resolving
symlinks, including symlinks inside a folder being copied. This is a list of known places, not a
sandbox: elsewhere `pull_file` replaces a file of the same name without asking. To use a protected
location anyway:

- allow it for good: `vitrinectl mcp allow PATH` (`mcp disallow PATH` undoes it, `mcp allowed` lists them);
- or approve it when asked: clients that support MCP elicitation show the request, and accepting
  allows that one call.

This keeps an agent that only has the MCP server away from your secrets. An agent that can also run
commands on the Mac can run `vitrinectl mcp allow` itself, so only connect the server to agents you
would let use your Terminal.

## Testing

```bash
python3 scripts/tests/mcp-e2e.py .build/release/vitrinectl <running-linux-desktop-vm>
python3 scripts/tests/mcp-create-e2e.py .build/release/vitrinectl <new-vm-name> [debian-13|ubuntu-26.04|fedora-45|windows-11|macos]
python3 scripts/tests/mcp-unicode-e2e.py .build/release/vitrinectl <running-desktop-vm> [linux|windows]
./scripts/tests/automation-qemu-e2e.sh   # screenshots, typing and clicks on a QEMU guest
```
