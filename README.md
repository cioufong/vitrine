# Vitrine

**English** · [繁體中文](README.zh-Hant.md) · [简体中文](README.zh-Hans.md) · [日本語](README.ja.md)

[![CI](https://github.com/cioufong/vitrine/actions/workflows/ci.yml/badge.svg)](https://github.com/cioufong/vitrine/actions/workflows/ci.yml)

**Free, open-source virtual machines for Apple Silicon that you and your AI agents can both drive —
macOS, Linux and Windows.**

Vitrine runs VMs on Apple's Virtualization.framework at native speed (macOS and Linux guests), and on
QEMU when Apple's framework can't (Windows 11, x86_64 emulation). Apache-2.0 licensed.

- **For AI agents**: `vitrinectl mcp` is a [Model Context Protocol](docs/mcp.md) server. An agent can
  create a Windows 11 or Linux VM with an unattended install (macOS too, on a macOS 27 host), then
  watch its screen, click, type in any language, run commands and copy files (through the guest agent, or SSH), and snapshot
  or clone it: a clean machine to test an app in, reproduce a bug on, or let an agent work in instead
  of on your Mac. Everything runs locally; nothing goes to a cloud service.
- **For you**: the integration features people pay for: guest apps as ordinary windows on your
  desktop (seamless mode), shared clipboard, shared folders, instant snapshots, suspend/resume and
  one-click installs.

![Windows 11 Notepad, File Explorer and Calculator as separate windows on a Mac, next to Vitrine's Control Center](docs/images/seamless-windows.png)

> Status: v0.3, under active development. See [what works](#what-works-today) (with dated test
> results in [docs/verification.md](docs/verification.md)) and the [roadmap](#roadmap).

### Download

Get `Vitrine-<version>.zip` from the [latest release](https://github.com/cioufong/vitrine/releases/latest),
unzip it and move `Vitrine.app` to Applications. The app is ad-hoc signed and not notarized yet, so
macOS blocks its first launch, and on macOS 15 and later right-click ▸ Open no longer gets past
that: open Vitrine once, then go to **System Settings ▸ Privacy & Security**, scroll down and click
**Open Anyway** (or run `xattr -dr com.apple.quarantine /Applications/Vitrine.app`). The app's
command-line tool and MCP server is `/Applications/Vitrine.app/Contents/MacOS/vitrinectl`.

Or install it with Homebrew, which also puts `vitrinectl` on your PATH; the first launch still has to be
allowed as above. Vitrine tells you when a new version is out (Settings ▸ General).

```bash
brew install --cask cioufong/tap/vitrine
```

### Let an agent drive it

```bash
./scripts/build-cli.sh                                        # → .build/release/vitrinectl
claude mcp add vitrine -- "$PWD/.build/release/vitrinectl" mcp  # or any MCP client, see docs/mcp.md
```

Then ask, for example: *“Create a Windows 11 VM called win-test, wait until it's set up, install
7-Zip in it and take a screenshot of it open.”* The agent uses `create_vm`, polls `create_status`,
and works the guest through `exec`, `screenshot`, `click` and `type_text`; no tool returns the
guest account's password, and the file tools refuse the VM bundle and other protected locations
unless you allow them (see the security note in [docs/mcp.md](docs/mcp.md#security)).

## Highlights

| Feature | Vitrine support and requirements |
|---|---|
| Price / license | Free, Apache-2.0 |
| AI agents (MCP) | Create (unattended Debian 13, Ubuntu 26.04, Fedora 45, Windows 11, macOS), clone, start/stop, screenshots, the text on the screen, click, type (US keyboard, or any characters through the guest agent), exec and file copy (guest agent or SSH), long commands that outlive the connection, terminals to come back to (`vitrinectl terminal`), snapshots, isolated sandboxes — [docs/mcp.md](docs/mcp.md) |
| Seamless guest windows | macOS, Linux/X11 and Windows guest agents |
| One-click macOS | macOS 27 provisioning + automatic agent installation |
| One-click Linux desktop | Debian 13, Ubuntu 26.04 LTS and Fedora 45 with Xfce, from cloud image + cloud-init |
| Windows 11 on Arm / x64 | QEMU + HVF / experimental TCG emulation |
| Old Macs (PowerPC) | Mac OS 9 and Mac OS X 10.4 and 10.5 from your own disc, on QEMU emulation: experimental, and not tested with those systems yet (only with Darwin 8, the open-source core of 10.4). No sound, shared clipboard or folders, or seamless mode |
| Snapshots | APFS clones of bundle-contained disks, optional memory state; see snapshot safety below |
| Backups | A VM that is shut down as one compressed `.vitrinebackup` file, with a password if you like; restored as a new VM on this or another Mac. See [backup and restore](#backup-and-restore) |
| Another folder or disk | A VM that is shut down can be kept in any folder or on an external APFS disk, and brought back. See [keeping a VM elsewhere](#keeping-a-vm-elsewhere) |
| Suspend / resume | VZ and QEMU, including Windows on Arm |
| Quit behavior | Suspends running VMs by default; reports failures instead of silently discarding state |
| Clipboard | macOS: text, RTF, HTML, images; Linux/Windows: text and PNG. Through the Vitrine agent the Mac clipboard reaches a VM only while its window (or one of its seamless windows) is focused, and the guest may set the Mac clipboard only then or within 2 s after; content password managers mark concealed or transient is never shared. VZ guests without a Vitrine agent installed by Vitrine use VZ's SPICE clipboard, which is shared at all times; it goes away at the first boot from disk (not a resume) after Vitrine installs its agent |
| Drag files into the VM | macOS and Windows guests; Linux guest file receiving remains on the roadmap |
| Shared folders | virtiofs for VZ guests; Samba for Windows guests |
| GPU | Metal for macOS guests. Arm (aarch64) Linux guests on QEMU can opt in to 3D: OpenGL (virgl) and Vulkan (Venus); no video encode/decode acceleration. A Linux VM on Virtualization.framework gets there with **Move to QEMU** (or `vitrinectl convert`), which takes a snapshot first. Windows 11 Arm guests on QEMU can opt in to 3D too (Experimental): D3D11 through DXMT, no D3D12. Install the 3D driver (utmapp's viogpu3d 0.6) in the running guest with Install 3D Driver or `vitrinectl drivers <vm> --3d`; turning 3D off removes it automatically. A Windows 3D VM's display follows the window size (the closest mode the driver offers) only with the Vitrine agent 0.5 or later. Turn it on in Configuration ▸ Hardware ▸ Graphics or with `vitrinectl set --3d on`; the runtime (about 28 MB) is downloaded on first use, the VM must be shut down to change it, and a 3D VM can't be suspended (closing its window shuts it down unless its close action is “Keep running in background” or “Ask what to do”; quitting Vitrine shuts it down). A 3D VM starts at its configured resolution, except on Windows: once the 3D driver is installed, a Windows 3D VM starts at 1024×768, and when the Vitrine agent 0.5 or later connects it switches to the driver mode closest to the window. For the display to follow the window size, install spice-vdagent in a Linux guest. Other guests use 2D displays |
| USB passthrough | QEMU host USB; VZ host USB needs macOS 27 and Apple's restricted entitlement |
| Guest apps in the Mac Dock | Agent app catalogs and Dock proxy launchers |
| VM window status bar | Guest CPU, memory, disk, uptime and IP from the agent; switches for the network cable, clipboard, display resizing, camera, Bluetooth and USB (View ▸ Show Status Bar, ⌘/) |
| Mac camera in the guest | Linux guests: the agent turns the Mac's camera into a v4l2loopback webcam while the status-bar switch is on; macOS guests: the agent's *Vitrine Camera* extension, with a team-signed agent; Windows 11 guests: a Media Foundation virtual camera ([docs/camera.md](docs/camera.md)) |
| Mac Bluetooth in the guest (experimental) | Linux guests get an emulated Bluetooth LE controller (`hci0`) whose scans, connections and GATT traffic go through the Mac's Bluetooth ([docs/bluetooth.md](docs/bluetooth.md)) |
| Isolation | One switch turns off all sharing with the Mac: clipboard, folders, dropped files, USB, camera, microphone, Bluetooth, seamless mode — [docs/networking.md](docs/networking.md#isolation) |
| Networking | NAT, host-only, named VM-to-VM networks, bridged (root helper), TCP/UDP port forwards; a VPN (WireGuard) or proxy (SOCKS5) of the VM's own, only allowed sites, or offline, through a gateway of its own — [docs/networking.md](docs/networking.md) |
| Disk format | ASIF (macOS 26+) or sparse raw |
| CLI | `vitrinectl` |

## What works today

Verified end-to-end on an M1 Max running macOS 27:

- **macOS guests**: IPSW download → install → first boot creates your account (no Setup Assistant),
  enables SSH, Vitrine installs its agent automatically; seamless mode with crisp 1:1 Retina windows,
  mouse, keyboard (incl. shortcuts and synthesized text), two-way clipboard; drag files from Finder onto
  the VM (they land on the guest Desktop); suspend/resume; APFS snapshots.
- **Linux guests (VZ)**: UEFI + ISO installs, direct kernel boot (gzip and EFI-zboot kernels unpacked
  automatically), one-click **Debian 13, Ubuntu 26.04 and Fedora 45 with Xfce** via cloud-init (user, SSH,
  desktop, autologin, virtiofs mount), Rosetta for x86_64 binaries, serial console log.
- **QEMU backend**: aarch64 on HVF and x86_64 emulation (TCG), UEFI, NVMe, USB installer media, TPM 2.0
  (swtpm) for Windows 11, in-app VNC display with raw scancodes, QMP control, suspend/resume via
  migration (USB audio is hot-unplugged around it so even Windows on Arm can suspend).
- **Windows 11 on Arm (QEMU + HVF)**: verified with the official 26H2 ISO (build 26300.9457) —
  fully unattended install (account, autologon, virtio drivers, OpenSSH, Vitrine agent), agent
  connects on first logon; keyboard incl. Unicode text, focus, window list, capture and two-way
  clipboard pass `vitrinectl agent probe`; suspend/resume (6 GB RAM image, ~50 s) and cold boot from
  the installed disk. Setup runs on ramfb; afterwards Windows uses virtio-gpu (viogpudo) at
  1920×1080, and Vitrine finishes setup by itself (ejects the media, deletes the password-bearing
  seed, boots again).
- **Windows 11 x64 (TCG emulation)** — experimental. The recorded 2026-10-18 acceptance run
  completed unattended setup in 1 h 53 min on an M1 Max, including SSH and the agent. Offline setup
  and seeded OpenSSH avoid the earlier OOBE/Windows Update stalls. Full x64 emulation remains much
  slower than Windows on Arm; see [the measured results](docs/benchmarks.md). These are recorded
  results for that configuration, not an acceptance test of every Windows ISO or host.
- **Verification**: which features were tested on fresh Debian, Windows 11 Arm and macOS installs,
  on which date and commit, with display latency and known issues — [docs/verification.md](docs/verification.md).
- **Everyday VM features**: disposable mode (every run starts from the same disk), APFS clones with
  their own MAC and DHCP host name, NAT / host-only / named VM-to-VM networks with fixed addresses /
  bridged (through a small root helper you install once; its code signature is checked before it runs as root) / no networking, with TCP and UDP port
  forwards on both backends ([docs/networking.md](docs/networking.md)),
  shared folders (virtiofs on VZ, 9p on QEMU Linux), serial consoles (`vitrinectl console`, scriptable),
  a QEMU GDB stub, file push/pull over SSH, backups to one file and restores from it, importing VMs from VMware, Parallels, VirtualBox, UTM and OVA/OVF packages (or a bare qcow2/VMDK/VHDX/VDI disk),
  `vitrine://start|show|suspend|stop?vm=NAME` URLs for automation, keeping the Mac awake while VMs
  run, and Secure Boot with Microsoft's keys for x86_64 QEMU guests (Debian's signed shim → GRUB
  verified; Windows with Secure Boot on not yet verified).
- **Languages**: the app is in English, Traditional Chinese, Simplified Chinese and Japanese and
  follows the language set in System Settings; adding one is described in
  [CONTRIBUTING.md](CONTRIBUTING.md#translations). The CLI is English.
- **AI agents (MCP)**: `vitrinectl mcp` lets an MCP client create VMs with unattended Debian,
  Ubuntu, Fedora, Windows 11 or macOS installs, clone them, start and stop them, see their screens or read the text on them (recognized on the Mac), type
  and click (as the VM's own keyboard and pointer, so also at login screens and in installers), run
  commands and copy files (through the guest agent when it is connected, otherwise over SSH), and take snapshots — see [docs/mcp.md](docs/mcp.md). Text a US
  keyboard can't type (accents, CJK, emoji) goes through the guest agent. Created end to end through
  MCP so far: headless Debian 13, Windows 11 Arm and macOS 27; Unicode typing checked byte for byte
  in a Debian Xfce terminal, Windows PowerShell and macOS Terminal (pasted through the guest
  clipboard while the agent may not type) ([verification](docs/verification.md)).
- **Guest agents**: macOS (Swift), Linux/X11 and Windows (one Go code base). Windows uses GDI capture
  and `SendInput`; its agent waits for virtio-serial by default. TCP is an explicit, weaker
  compatibility transport, not an automatic guest-agent fallback.

> **Resuming needs an unlocked Mac.** Virtualization.framework encrypts saved VM memory with a Secure
> Enclave key that macOS only releases while you're logged in and unlocked. A resume attempted while
> the screen is locked fails; Vitrine keeps the saved state and asks you to unlock and retry (or
> discard it with **Discard Suspended State** / `vitrinectl discard-state`).

## How seamless mode works

```
 guest (VM)                                           host (your Mac)
┌───────────────────────────┐  vsock (VZ) or     ┌──────────────────────────────────┐
│ Vitrine Agent              │  virtio-serial     │ AgentSession                     │
│  • one display stream     │ ─────────────────► │  • IOSurface framebuffer         │
│    (ScreenCaptureKit /    │  dirty rects       │ CoherenceController              │
│    X11 damage), no        │  window list       │  • one borderless NSWindow per   │
│    wallpaper/Dock/shadows │                    │    guest window, cropping the    │
│  • window geometry        │ ◄───────────────── │    shared surface (contentsRect) │
│  • input injection        │  pointer, keys,    │  • native host shadows & z-order │
│  • clipboard sync         │  focus, clipboard  │ DisplaySink keeps the guest at   │
└───────────────────────────┘                    │  host-screen resolution          │
                                                 └──────────────────────────────────┘
```

One capture stream feeds every window, so a frame update is one `memcpy` into a shared IOSurface no
matter how many guest windows are open. (The code calls this feature *Coherence*: `CoherenceController`,
`--coherence`.) The design and code are clean-room — no proprietary code was inspected or used.

## Requirements

- Apple Silicon Mac, macOS 14+ (macOS 27 recommended: automatic macOS account setup, ASIF disks)
- Xcode 16+ / Swift 6 to build
- For Windows / x86_64 guests: `brew install qemu swtpm`
- For old Macs (PowerPC): `brew install qemu`
- For Windows shared folders and host-to-guest file drops: `brew install samba`
- Linux seamless integration requires an X11 session; Wayland is not supported.

## Build & run

```bash
git clone https://github.com/cioufong/vitrine && cd vitrine
./scripts/build-app.sh          # → dist/Vitrine.app (ad-hoc signed with the virtualization entitlement)
open dist/Vitrine.app
```

Ad-hoc builds need no Apple account. VZ's own bridged networking, VZ USB passthrough and the macOS
guest camera need entitlements Apple grants to developer teams. To enable them, sign the build with
your own team: see [docs/signing.md](docs/signing.md).

Use **File → New…** (the Installation Assistant):

- **Download macOS** — newest version your Mac supports.
- **Debian 13**, **Ubuntu 26.04 LTS** or **Fedora 45 (Xfce)** — ready-made desktop, configured automatically.
- **Linux** — any arm64 installer ISO (Ubuntu, Fedora, Debian…).
- **Windows 11** — pick a Microsoft ISO; choose Arm64 (recommended — x64 apps run through Prism) or
  x64 (full emulation, experimental).
- **Old Mac (PowerPC)** — experimental: pick an image (.iso, .cdr or .toast) of your own Mac OS 9, or
  Mac OS X 10.4 or 10.5, disc. Use one that was sold on its own: discs that came with a Mac usually only
  install on that model. Vitrine can't ask such a system to shut down: choose Shut Down in its own menu.
  These systems get no security updates any more.

The first boot of a ready-made Linux desktop downloads its packages, so it needs a network. Here it took
about 3 minutes for Fedora, 7 for Ubuntu and 13 for Debian. If it was interrupted in Ubuntu or Fedora,
run `sudo vitrine-install-desktop` in the VM. These two come without a web browser. Fedora supports a
release for about 13 months, and the next one needs an update of Vitrine. GNOME isn't offered: its session
runs only on Wayland in Ubuntu and Fedora, and Vitrine's Linux agent needs X11 for seamless mode, the
clipboard and the display size.

For seamless mode in a macOS VM, click **Allow…** in the bar at the top of the VM window (or choose
*Actions ▸ Allow Vitrine Agent Control…*) once and allow both prompts inside the VM (Screen Recording
and Accessibility), then press **⌃⌘C** (or the toolbar button). A VM run by `vitrinectl run` asks
with `vitrinectl agent permissions <vm>`. The agent asks for nothing until you do, so a VM you only
drive from the host never shows them. Linux and Windows agents need no permission: press **⌃⌘C**, and
*Actions ▸ Exit Seamless Mode* (or ⌃⌘C again) brings the VM window back.

### Command line

```bash
./scripts/build-cli.sh                                   # .build/release/vitrinectl
vitrinectl create dev --user me --password '…'            # macOS VM
vitrinectl create-linux deb --distro debian-13 --user me --password '…'   # or ubuntu-26.04, fedora-45
vitrinectl create-linux alpine --iso alpine.iso           # any Linux ISO (VZ)
vitrinectl create-windows win --iso Win11_Arm64.iso --user me --password '…'   # unattended Windows 11
vitrinectl create-oldmac tiger --iso Tiger.cdr --system osx  # PowerPC Mac, from your own disc (experimental)
vitrinectl disc tiger --insert Disc2.cdr                  # change discs, also while it runs; run --from-disc starts from it
#   Setup answers in the ISO's own language (sources/lang.ini); --locale zh-TW picks one
vitrinectl set win --eject                                # after install: detach installer + seed media
vitrinectl agent probe win --editor Notepad               # end-to-end agent check (QEMU guests)
vitrinectl run dev [--gui] [--console]                    # Ctrl-C shuts down
vitrinectl suspend dev                                    # resume with `run` (works for app-run VMs too)
vitrinectl discard-state dev                              # drop saved memory, boot from disk next time
vitrinectl snapshot create dev clean-install
vitrinectl share add dev ~/Projects
vitrinectl exec dev 'uname -a'                            # run a command in the guest over SSH
vitrinectl agent install dev
vitrinectl agent camera dev                               # install the guest's virtual camera (Linux, Windows 11)
vitrinectl agent bluetooth dev                            # Linux guest: install the Bluetooth bridge (BlueZ, hci_uart)
vitrinectl agent permissions mac                          # macOS guest: ask there for the agent's seamless-mode permissions
vitrinectl screenshot win shot.png                        # any running VM
vitrinectl keys deb --combo ctrl+alt+t; vitrinectl click deb 640 400
vitrinectl mcp                                            # MCP server for AI agents (docs/mcp.md)
vitrinectl set deb --disposable on                        # throw away each run's changes
vitrinectl port add deb 2222:22                           # forward host 127.0.0.1:2222 to guest SSH
vitrinectl network create lab; vitrinectl set deb --network network:lab   # VM-to-VM network
vitrinectl set deb --network bridged:en0                  # own address on the LAN (docs/networking.md)
vitrinectl set deb --network allow:example.com,*.example.org   # only these sites; or: offline
vitrinectl set deb --isolated on                          # share nothing with the Mac: clipboard, folders, USB, camera…
vitrinectl set deb --network wireguard:~/tokyo.conf --time-zone Asia/Tokyo   # a VPN of its own; or: socks5:HOST:PORT
vitrinectl push deb ./notes /home/me/notes                # copy in (pull copies out)
vitrinectl console deb                                    # serial console; Ctrl-] detaches
vitrinectl export deb ~/Desktop/deb.vitrinebackup         # back up a VM that is shut down; asks for a password
vitrinectl import ~/Desktop/deb.vitrinebackup --name deb2 # restore it as a new VM
vitrinectl move deb --to /Volumes/T7/VMs                  # keep it on an external disk; --to library brings it back
vitrinectl import old.utm                                 # or .vmwarevm/.pvm/.vbox/.ova, or a .qcow2/.vmdk/.vhdx/.vdi disk
open 'vitrine://start?vm=deb'                             # start/show/suspend/stop from scripts
vitrinectl list
```

### Snapshot safety

Writable disks must be regular files referenced by safe paths inside the VM bundle. Snapshots and
clones reject external writable disks, parent traversal and symbolic-link aliases before making
changes. Move those disks into the bundle or attach them read-only first. External read-only media
are referenced rather than captured; keep them available at their original location. A suspended VM
can't be cloned (its disks are only consistent with its saved memory): shut it down first.

Restoring a snapshot checks its manifest, required disks and saved-memory metadata before replacing
VM state. Incomplete legacy snapshots are rejected. A saved state with writable hot-plug USB media
or a host USB device cannot be snapshotted safely; shut down or detach those devices before saving.
Shared host folders are outside the snapshot and are never rolled back.

If a restore is interrupted (Vitrine is killed, the Mac loses power), the next use of the VM puts its
files back as they were before the restore. When that can't be done safely, for example because a file
has changed since, Vitrine keeps the original files, reports their recovery directory, and blocks VM
startup and another restore until that workspace has been recovered. Never delete a retained
`.restore-*` directory before recovering the files it contains.

A `config.json` written by an older Vitrine loads with defaults for the settings added since. One
that can't be read (damaged, or from a newer Vitrine, e.g. with a network mode this build doesn't
know) is left as it is and still listed, marked unreadable with the reason, in the app and in
`vitrinectl list`.

### Backup and restore

A backup is one compressed file, made from a VM that is shut down (not suspended):

- In the app, choose **Export…** in the VM's menu in the Control Center, then a file and a password. To restore,
  choose **File ▸ Import…**, or open the `.vitrinebackup` file in the Finder.
- On the command line, use `vitrinectl export <vm> <file>` and `vitrinectl import <file> [--name NAME]`. Both ask
  for the password in a terminal; scripts pass it with `--password-stdin`. A script without that gets a backup
  that isn't protected, and only a warning.

If your VMs are on an APFS disk with more than 5 GB free, Vitrine first clones the files, so the VM can start again
while the backup is written. Otherwise the VM stays locked until the file is written. The file is read back and checked
before it gets its name, and an existing file is never replaced. At least 5 GB stay free on the disk with your VMs.
A killed export or a power cut can leave a hidden `.<name>.partial-…` file in the backup's folder; an export to that
folder an hour or more later removes it, or you can delete it yourself.

**The password** is optional and has at least 8 characters. It can't be recovered: without it nobody can restore the
backup. Without a password, anyone who gets the file can read everything on the VM's disks and the password of the
guest's account, if Vitrine keeps one. Every backup also names the folders of this Mac that the VM shares and the
files it uses outside its package; with a password, only those who know it can read that.

**Not in a backup**: snapshots, a suspended VM's memory, the contents of shared folders, and files outside the VM's
package, such as an installer ISO. Only full backups exist; every export writes the whole VM.

**A restore always makes a new VM** and never replaces one. If the original is still in your library, the new one gets
its own identity (id, MAC address, machine identifier), as a clone does, and the guest may take it for a different
computer and, if its network settings name the old MAC address, have no network until they are changed; otherwise it
keeps the old one. Some settings aren't taken over, and Vitrine lists them after the restore:
shared folders, files outside the package, named and bridged networks, port forwards open to more than this Mac, the
microphone, starting with Vitrine, connecting new USB devices without asking, and the GDB port. A named network
becomes the shared network (NAT), or no network if the old one isn't known to have had internet; without a network all
port forwards are left out. CPUs and memory are reduced to what the Mac has.

**Restore backups only from people you trust.** The VM runs whatever is in the file. If it had clipboard sharing on,
that stays on: while its window is in front, the guest can read what you copy on this Mac, until you turn off
“Share clipboard” under Configuration ▸ Options. 3D acceleration stays on too if it was, and gives the guest access
to more of this Mac's graphics software until you turn it off under Configuration ▸ Hardware ▸ Graphics.

What was checked with a real VM, and what wasn't, is in [docs/verification.md](docs/verification.md).

### Keeping a VM elsewhere

A VM that is shut down can be kept in another folder or on an external disk: choose **Move To…** in its menu in the
Control Center, or run `vitrinectl move <vm> --to <folder>`. **Move Back to Library…**, or `--to library`, brings it back.
It keeps its name, identity, snapshots and settings, and is used as before, also by AI agents, which can't move VMs.

- **The disk** has to be APFS and connected to this Mac. Network folders, folders synced with a cloud and disks in other formats
  are refused. Disk Utility formats a disk as APFS, which erases it.
- **The original goes to the Trash** of its disk once the copy has been written and read back in full. On another disk it takes up
  its space until you empty the Trash. A move that is cancelled, killed or cut short by a power cut leaves the VM where it was,
  or finishes; Vitrine clears up the next time it runs.
- **When the disk isn't connected**, the VM is shown dimmed with the disk's name. If you disconnect the disk while the VM runs, Vitrine
  turns the VM off within seconds, and what it hadn't saved is lost: shut it down and eject the disk first.
- **Whoever has the disk** can read the VM on it and the password of its account, unless the disk is encrypted. Vitrine says so
  before it moves a VM to one that isn't.
- **A disk that is gone for good**: *Remove from Library…* in the VM's menu, or `vitrinectl forget <vm>`, takes the VM out of the library
  without touching any disk. To get it back, move its `.vitrinevm` folder into the library in the Finder. To use it on another Mac,
  do the same there. If the disk went before a move to it was over, the original is still there and takes the VM's place in the library again.

### Tests

```bash
swift test                     # unit tests (protocol, framebuffer, seamless-window pipeline, QEMU args, …),
                               # agent probe against scripted guests, macOS input injection recorded, not posted
python3 scripts/tests/lifecycle-integrity.py "$(swift build -c release --show-bin-path)/vitrinectl"
                               # disposable CLI bundles + synthetic QMP fault recovery; build release first
./scripts/smoke-linux.sh       # boots Alpine on Virtualization.framework
./scripts/smoke-qemu.sh        # boots Alpine on QEMU/HVF, suspends and resumes
ARCH=x86_64 ./scripts/smoke-qemu.sh   # same, with x86_64 emulation
./scripts/tests/ninep-share-e2e.sh     # QEMU Linux: serial-console login, 9p shared folder, GDB stub
./scripts/tests/network-qemu-e2e.sh    # QEMU Linux: port forward, internet under NAT, none in host-only
./scripts/tests/secureboot-e2e.sh      # x86_64 QEMU: unsigned loader refused, Debian's signed shim boots
./scripts/tests/automation-qemu-e2e.sh # QEMU: screenshot, typing and clicks over QMP
python3 scripts/tests/mcp-e2e.py "$(swift build --show-bin-path)/vitrinectl" <vm>  # MCP against a running desktop VM
python3 scripts/tests/mcp-create-e2e.py "$(swift build --show-bin-path)/vitrinectl" <new-vm>  # MCP create, clone, snapshots
python3 scripts/tests/mcp-unicode-e2e.py "$(swift build --show-bin-path)/vitrinectl" <vm> [linux|windows|macos]  # non-US typing
open dist/Vitrine.app --args --coherence-demo   # seamless mode against a synthetic guest
```

The cloud-init YAML test requires Python 3 and PyYAML (CI pins 6.0.3). GUI integration tests need an
active display and skip explicitly without one. Socket, Samba and ISO-mount integration tests need
the corresponding local permissions/tools; run them in a normal local shell if a sandbox blocks
those resources. The CLI lifecycle runner and the agent probe tests use only temporary fake-data VMs
and scripted agents; they never boot guests.

## Project layout

| Path | What |
|---|---|
| `Sources/VitrineCore` | VM config, bundles, ASIF/raw disks, APFS snapshots & clones, kernel unpacking, guest network lookup |
| `Sources/VitrineVZ` | Virtualization.framework backend, macOS installer, cloud-image Linux installer, agent installer, VM controller |
| `Sources/VitrineQEMU` | QEMU backend: argument builder, QMP, VNC client + display view, swtpm, Windows creation |
| `Sources/VitrineAgentProtocol` | Host⇄guest wire protocol, channel, clipboard sync |
| `Sources/VitrineAgentHost` | Agent session, IOSurface framebuffer, seamless windows, camera capture, emulated Bluetooth LE controller |
| `Sources/VitrineNet` | vmnet interfaces and frame sockets shared by both backends and the bridge helper |
| `Sources/vitrine-bridged` | Root LaunchDaemon that serves bridged networking (installed on request) |
| `Sources/VitrineApp` | SwiftUI app (Control Center, Installation Assistant, Configuration); UI strings in `Resources/Localizable.xcstrings` |
| `Sources/vitrinectl` | CLI |
| `guest/macos-agent` | macOS guest agent (`VitrineAgent.app`) |
| `guest/macos-camera-extension` | *Vitrine Camera* CoreMediaIO extension for macOS guests (inside `VitrineAgent.app`) |
| `guest/linux-agent` | Linux (X11) and Windows (Win32) guest agent, Go; `btbridge` is the root Bluetooth bridge |
| `guest/windows-camera` | *Vitrine Camera* Media Foundation media source for Windows 11 guests (C++, built with zig) |
| `docs/` | Research notes, benchmarks, verification matrix, networking, camera, Bluetooth, signing, MCP, Linux GPU roadmap |

## Roadmap

- Windows x64 emulation: improve speed and repeat acceptance on more host/ISO configurations;
  install-once templates and applying install.wim on the host remain possible future work.
- Windows: a resolution that matches the window or seamless screen exactly. With 3D on, Windows picks the
  closest of the driver's standard modes (640×480 … 5120×2160); any other size needs a custom-mode driver,
  and without 3D the resolution doesn't follow yet. Faster installer media than USB mass storage; Windows acceptance runs with Secure Boot on.
- Secure Boot on Arm guests (Homebrew's QEMU ships no Arm firmware with Secure Boot) and a populated
  revocation list (dbx; currently empty).
- Apple's Scalable Matrix Extension (SME) in Linux and Windows guests on M4 and later Macs, for local
  AI inference and other matrix-heavy work. Whether Virtualization.framework and QEMU can expose it
  still needs to be checked.
- Guest menu bar in seamless mode; dragging files from guest to host.
- Networking: a bridged run through the installed root helper on more Macs.
- Broader USB passthrough acceptance testing; VZ physical USB and VZ's own bridged networking need
  restricted entitlements, so they work only in builds signed by a team ([docs/signing.md](docs/signing.md)).
- The Windows guest camera tested on Windows 11; the macOS guest camera tested end to end with a
  team-signed agent.
- Bluetooth: guest-side advertising and peripheral role, L2CAP channels, more devices tested.
- Encrypted VM disks: encrypting the virtual disks themselves, so a stopped VM's disks can't be read and it
  can't start until you unlock it. An encrypted APFS container per VM was tried and dropped: a full Mac disk
  could destroy it ([#4](https://github.com/cioufong/vitrine/issues/4)).
- Linux guests: receiving files dropped on the VM window (macOS and Windows guests already do).
- AI agents (MCP): read the controls on a guest screen from its accessibility tree (AT-SPI on Linux,
  UI Automation on Windows).
- Record and replay: capture a sequence of clicks and keystrokes in a guest and replay it as a script.
- Distribution: Developer ID signing and notarization, then updates installed from the app.
- Linux guests: seamless mode on Wayland sessions (today it needs X11); RTF and HTML in the clipboard,
  which macOS guests already have.
- Backups: incremental and scheduled ones, and exporting snapshots (a whole VM can be exported today).
- Old Macs ([#39](https://github.com/cioufong/vitrine/issues/39)): tests with real Mac OS 9 and Mac OS X
  discs, sound, and their apps in windows of their own.
- Export to other formats, the reverse of the importers.
- Templates for every guest type, not only Windows: install once, create many.
- Start VMs at login, and scheduled start and stop.
- Per-VM resource limits and alerts for CPU, memory and disk; the status bar only shows usage today.

## License

Apache License 2.0. See [LICENSE](LICENSE). QEMU (GPL) is used only as a separate program and is not
distributed with or linked into Vitrine. Bundled guest agents include third-party Go packages under BSD
licenses; see [THIRD_PARTY_NOTICES](THIRD_PARTY_NOTICES).

Vitrine is an independent project. It is not affiliated with, endorsed by or sponsored by Apple,
Parallels, Microsoft or the UTM project; product names are trademarks of their owners and are used
only to describe compatibility.
