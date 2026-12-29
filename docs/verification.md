# Verification

What was tested on real guests, when, and on which commit. Every cell names the commit the tested
build came from; a cell is only as current as that commit. Host for all of it: MacBook Pro M1 Max
(64 GB, macOS 27.0.1), under heavy unrelated load (load average 240–380, swap nearly full), which
lowers the display and latency numbers below.

Legend: **PASS** works as documented · **N/A** not available for this guest (see note) ·
**known** works with a documented limitation · **—** not tested in this round.

## VMs in other folders and on external disks (2026-12-29)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.3. Branch `feat/vm-location`, debug build, throwaway library on a disk image of its
own; other APFS disk images stood in for external disks. Fedora 45 with Xfce, on QEMU with 3D, and on
Virtualization.framework where it says so.

| Check | Result |
|---|---|
| `vitrinectl move` to another disk (5.4 GB) and back, with two snapshots (8.1 GB) | PASS: 33 s and about a minute; starts there and at home, files of the guest and snapshots still there, the original in the Trash of its disk |
| To another folder of the same disk | PASS: 0.3 s |
| Restore a snapshot of the moved VM, start it | PASS |
| Disk pulled out (`hdiutil detach -force`) while the VM runs, on QEMU and on Virtualization.framework | PASS: turned off within 2 s, the reason is given, nothing is written where the disk was; starts again when the disk is back |
| Disk not connected: `list`, `run`, `delete`; a byte-for-byte copy of the disk connected too | PASS: they name the disk, and refuse while there are two |
| `forget` | PASS: the VM leaves the library, the disk isn't touched |
| Disk too small; disk filled up by something else during the copy; running VM | PASS: refused, or "the disk is full", and the VM stays where it was |
| Refused: in the library, in a VM, in a Trash, ExFAT, a disk that can only be read | PASS |
| App: *Move To…*, the question, progress, stopping, *Move Back to Library…*, dimmed VM when the disk is away and its menu, the alert when the disk is pulled out | PASS after a fix: the VM's empty window stayed open when the alert was read after more than 10 s |
| To the top folder of a disk; the VM's name typed in capitals; a clone of a VM on another disk, and stopping it | PASS after a fix: the top folder was refused |
| Windows 11 (26300.9457, QEMU, TPM): cloned to another disk, moved to a third (13.2 GB, 2 min 12 s), started there, disk pulled out, started again, moved back (2 min 18 s), started | PASS after a fix: the copy took 18 GB, as APFS fills short gaps in a file; now 14.1 GB, as the original |
| What Windows wrote before the disk was pulled out | As after a power cut: there when it was 25 s old, empty when it was a few seconds old; the file system is clean |
| Killed after each step of a move, four kinds of move; a disk that is gone when it is time to clear up | PASS (automated, `VMMoveTests`) |

Not run: a macOS guest, and a real external disk.

## 0.5.0 round (2026-12-24)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. Each feature since 0.4.2 was tested on its own branch, see
the sections below; this round is what ran on the version to be released.

| Check | Result |
|---|---|
| Swift test suites | 1134 tests, 0 failures, 2 skipped (they need the Virtualization.framework entitlement) |
| `scripts/tests/lifecycle-integrity.py` and `scripts/tests/backup-cli.sh`, debug build | 14 of 14, and PASS |
| Fedora 45 made with `create-linux`, moved to QEMU, 3D on | PASS, see the next section |
| 3D with 3 GB of memory | Fixed: since 0.4.0, 3D stopped QEMU at start unless the VM had 1, 2, 4 or at least 8 GB |
| Windows and macOS guests | not run in this round; last tested for 0.4.2 or with the feature concerned |

## Linux VM moved to QEMU (2026-12-24)

Copies of an Ubuntu 26.04 VM (cloud image) made on Virtualization.framework, moved with `vitrinectl convert`:

| Check | Result |
|---|---|
| Raw disk: starts on QEMU, network and guest agent work, disk still `vda`, adapter still `enp0s1` | PASS |
| Started from the boot entry taken over from the old variables (`BootCurrent` 0003, "ubuntu") | PASS |
| Without the loader at the fallback path (`EFI/BOOT` renamed), as Debian installs: starts; with an empty variable store instead: "No bootable option or device was found" | PASS |
| Sparse disk (ASIF, 16 GB with 1.4 GB in it): copied in 8 s to a raw image of the same size on disk, starts | PASS |
| `set --3d on`: the guest's virtio-gpu reports `+virgl` and a host memory window, `/dev/dri/renderD128` is there | PASS |
| Fedora 45 (cloud image, SELinux enforcing) with 3 GB of memory, moved, 3D on: starts from its own boot entry, disk still `vda`, adapter still `enp0s1`, `/dev/dri/renderD128` is there | PASS, after a fix: 3D stopped QEMU at start unless the VM had 1, 2, 4 or at least 8 GB |
| Programs in that Fedora VM (Mesa 26.3.2, no desktop), `scripts/smoke-3d.sh`: OpenGL, Vulkan, glmark2 | PASS: `virgl (Apple M1 Max)`, `Virtio-GPU Venus (Apple M1 Max)`, 1509 (glmark2-es2-drm, 5 benchmarks) |
| All 16 GB of the raw copy compared with the sparse original | identical |
| Ctrl-C while the sparse disk is copied: nothing left behind, no snapshot, image not attached | PASS |
| Killed (SIGKILL) while it is copied: the VM starts on Virtualization.framework, and the unfinished copy is removed then | PASS |
| The button in Configuration ▸ Hardware ▸ Graphics, its question, and the VM afterwards | PASS |
| Snapshot restored: a Virtualization.framework VM again, with its sparse disk and `/mnt/vitrine` | PASS |

Before the conversion kept them, the same disk was `nvme0n1` and the adapter `enp0s5`. Not tried: Debian
itself and direct kernel boot. 3D in a moved VM with a desktop: see the next section.

## Fixes after 0.6.0 (2026-12-28)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. Branch `fix/060-field-test`, debug build, throwaway library, agent 0.8.1. Fedora 45 with
Xfce made with `create-linux`, on Virtualization.framework and then moved to QEMU with 3D on (kernel 7.2.11, spice-vdagent 0.23.0).

| Check | Before | After |
|---|---|---|
| `vitrinectl agent install` through a link to the app's `vitrinectl` in another folder, as Homebrew makes one | the agent's files weren't found | PASS |
| `vitrinectl keys --text` with Chinese text, then Return at once | Return landed inside the text | PASS: 10 of 10 lines in order, each Return after a 3 s pause; 0 of 8 with QEMU's keyboard allowed to sleep |
| 300 Chinese characters, before the review's changes; 150 after them | | PASS: complete and in order, 15 s and 6 s |
| First key to a VM without a window | lost | PASS |
| 3D desktop started with `run --gui` | black in 2 of the 3 series it was tried in, after 2 to 6 starts, and it stayed black | PASS: the display never froze in 26 starts. In 2 of them Xfce left its wallpaper black, with the panel and icons drawn; in one of those it was back after a resize |
| 3D desktop resized with `vitrinectl display` | frozen for 23 s with the agent's repair alone | PASS: 4 sizes, twice, new content within 3 to 4 s with the check's own waits |
| The same without the Vitrine agent running in the guest | | PASS: 4 sizes, each at once |

The black display: spice-vdagent, told a new size before the guest has a mode for it, makes one whose clock is in kHz where X takes Hz. Linux 6.19
and later time virtio-gpu's updates by it, and they stop. Vitrine now has QEMU offer the mode first and tells spice-vdagent half a second later; the agent
leaves such a mode if the guest gets into one all the same, which can take 20 s. Return came late because systemd lets QEMU's USB keyboard sleep
after 2 s; the agent's udev rules now keep it awake, so a VM needs its agent updated for that. Not tested: other desktops and distributions.

## Fixes after 0.6.1 (2026-12-29)

Same Mac. Branch `fix/after-061`, debug build, throwaway library, agent 0.8.1, VMs made with `create-linux`. On QEMU with 3D on unless a row
says otherwise.

| Check | Before | After |
|---|---|---|
| Fedora 45 with Xfce, started with `run --gui`, a screenshot 27 s later | black wallpaper in 4 of 44 starts, three VMs; back after `pkill glycin-jxl` | PASS: the wallpaper was there in all 42 starts, three VMs |
| The new wallpaper file at the first start, on Virtualization.framework | | PASS: the same picture, `fedora.jpg` in the root window's properties |
| Ubuntu 26.04 without a desktop, `glmark2-es2-drm` on the display | `Failed to set crtc: -22` for each frame | the same; 995 with `--visual-config "red=8:green=8:blue=8:alpha=0"` |

The black wallpaper is a program that hangs, not a display that stopped. When Xfce starts, xfdesktop 4.20.2 begins to read its wallpaper, drops that
within some 30 ms because the window manager has come up, and starts again. What it had read by then goes to the decoder, and glycin 2.2.6's for JPEG XL, the
format of Fedora 45's wallpaper, never returns from an incomplete file: one byte less than the whole is enough, every time. An incomplete JPEG returns at once.
It has nothing to do with 3D or the display size. New Fedora VMs get the same picture as a JPEG.

`glmark2-es2-drm` 2023.01 takes a pixel format with transparency (AR24) in Ubuntu, and virtio-gpu's display accepts only the one without (XR24). It is
glmark2's choice, not a fault of Vitrine; `scripts/smoke-3d.sh` renders off-screen first and isn't affected.

## Networks, isolation, sandboxes and backups with macOS (2026-12-25)

macOS 27.3.1 (26C91) installed with `create --ipsw` and an account (6 vCPU, 8 GB, 60 GB disk), agent 0.5.0, on a MacBook Pro M1 Max with macOS 27.2.1.
Debug build of `vitrinectl` at main after 0.5.0 (`2d0b1bf`). The WireGuard and SOCKS5 servers were the test's own, on the same Mac, and the keys were in a keychain made for the test.

| Check | Result |
|---|---|
| First start: account, SSH and agent without a click in Setup Assistant | PASS: SSH after 23 s, then the desktop with the agent |
| Only `example.com` allowed | PASS: it opens; `github.com`, `www.example.com`, `http://1.1.1.1`, the router and the Mac's LAN address don't, nor ping and IPv6; a DNS query to 8.8.8.8 gets "no such name" |
| Suspended and resumed, and a snapshot with memory restored, with one allowed site | PASS: it answers at once, others are still refused |
| Gateway killed | nothing connects any more, no other gateway starts, the VM's log says so |
| Offline, also after suspend and resume | nothing reachable |
| WireGuard | PASS: sites, DNS and UDP (network time); the Mac's and the VPN's private addresses are refused; no socket but WireGuard's. Server frozen and continued: online again by itself. Suspend and resume: PASS |
| A clone, which has no key | doesn't start, and says why |
| SOCKS5 with a password | PASS for TCP and DNS; connections to the proxy only |
| Isolated, on the shared network | PASS: “My Shared Files” is there but empty and can't be written to, also after `share add` while it runs; `drop` and `usb attach` refused |
| Sandbox through `vitrinectl mcp`, one site, disposable | PASS: that site only, a file is gone after a restart, `delete_sandbox` refuses the original. Agent after 23 and 39 s |
| `exec` with stderr and Chinese output, `push` and `pull` of a folder with Chinese names, over SSH and through the agent | PASS |
| Jobs: output and exit code; one that goes on through suspend and resume; one running at shutdown | PASS; the last is reported as interrupted |
| Not isolated: `drop`, `usb attach` of a FAT image, `share add` while it runs | PASS |
| `read-screen` | reads the menu bar, a notification and most widgets, with some characters wrong; more than two minutes the first time |
| `export` without a password, `import` as a new VM while the original is there | PASS: 25.45 GB in 57 s, restored in 66 s; it starts, a file written before is there, the MAC address is new and the network works for SSH |

Not tested: the clipboard, camera, microphone and Bluetooth of an isolated VM, the app's windows, and seamless mode.

## Networks, isolation and sandboxes with Windows (2026-12-24)

Windows 11 Pro on Arm, build 26300.9457 from the zh-TW ISO, installed with `create-windows` (6 vCPU, 8 GB), agent 0.7.0, QEMU 11.2.0, macOS 27.2.1.
Debug build of `vitrinectl` at 0.5.0; for the VPN and proxy rows it kept its secrets in a keychain made for the test. The WireGuard and SOCKS5 servers were the test's own, on the same Mac.

| Check | Result |
|---|---|
| Only `example.com` allowed | PASS: it opens; `github.com`, `www.example.com`, `http://1.1.1.1`, the Mac's LAN address, the router, 10.0.2.2 and 10.0.2.4 don't; a DNS query to 8.8.8.8 gets "no such name" |
| Suspended and resumed with allowed sites | PASS after a fix. Before it, the allowed site was refused until Windows forgot its address (up to a minute): the new gateway didn't know what the old one had answered |
| Gateway killed | nothing connects any more, no other gateway starts, the VM's log says so |
| Offline | nothing reachable |
| WireGuard | PASS: sites, DNS and UDP; the Mac's and the VPN's private addresses are refused; no socket but WireGuard's. Server stopped: no connection. Server frozen and continued: online again by itself. Suspend and resume: PASS |
| SOCKS5 with a password | PASS for TCP; connections to the proxy only. UDP gets no answer, but the program waits for its own timeout instead of hearing "refused" at once |
| Time zones `Asia/Tokyo`, `America/New_York`, back to the Mac's | PASS |
| Isolated, on the shared network | PASS: no shared folder (`Z:` is there without isolation) and nothing on 10.0.2.4; `drop` and `usb attach` refused; a folder shared while it runs isn't seen. Services on the Mac's 127.0.0.1 answer at 10.0.2.2, as documented |
| Sandbox through `vitrinectl mcp`, one site, disposable | PASS: that site only, no share, a file is gone after a restart, `delete_sandbox` refuses the original. Agent after about 40 s, once more than 70 s |
| `exec` with exit code and stderr, `push` and `pull` of a folder with Chinese names | PASS |
| `exec`: Chinese output of Windows' own commands | PASS after a fix, through agent 0.7.1 and over SSH. Before it, their text in the system's code page (950) was taken for UTF-8 |
| `read-screen` | reads the desktop and taskbar, with a few characters wrong |

The fix of the first was also tried with Ubuntu 26.04 on Virtualization.framework, suspended and resumed again and again with one allowed site. That showed another fault,
also fixed: a guest that connected before it asked for a name got no answer from the new gateway, which concerned VPNs and proxies too.
In both guests the allowed site also answered at once, and others didn't, after a snapshot with memory was restored and resumed.
A gateway that was frozen (`SIGSTOP`) could block Force Stop for good; a test covers that now.

Windows shows such a VM as without internet when only some sites are allowed, because its own test site isn't. Once, on the first start after the change from allowed sites back to the
shared network, SSH took about three minutes to answer; two later starts took 13 and 18 s, and the cause wasn't found.

Not tested: the clipboard, camera, microphone and Bluetooth of an isolated VM, the app's windows, and x64 Windows.

## Isolation and sandboxes (2026-12-24)

Ubuntu 26.04, driven through `vitrinectl mcp`: a sandbox of `g1` (Virtualization.framework) and one of `g2` (QEMU), each made from a VM with a
shared folder and the shared network, with `sites: ["example.com"]` and `disposable: true`. Both gave the same results.

| Check | Result |
|---|---|
| `https://example.com` | PASS |
| `https://github.com`, `http://1.1.1.1` | refused |
| The original's shared folder, mounted by hand in the guest as root | not there |
| `vitrinectl drop`, `usb attach` | refused |
| `vitrinectl share add` while it runs | the guest still sees nothing |
| `set --isolated off`, `delete_sandbox` while it runs | refused |
| `exec` | PASS, through the agent |
| A file written, then stopped and started | gone |
| `delete_sandbox` on the original | refused |

Not tested on real guests: Windows and macOS, and the clipboard, camera, microphone and Bluetooth (unit tests only).

## A VPN or proxy of a VM's own (2026-12-24)

Ubuntu 26.04, with a WireGuard server and a SOCKS5 proxy written for the test, on the same Mac: `g1` on Virtualization.framework
through WireGuard, `g2` on QEMU through SOCKS5 with a password.

| Check | Result |
|---|---|
| Sites by name and by address, DNS | PASS on both; every connection and query was seen by the VPN's or proxy's server |
| UDP (network time) | PASS through WireGuard; refused at once through SOCKS5, as intended |
| The Mac's LAN address, the VPN's own private address | refused on both |
| Sockets of the gateway (`lsof`) | WireGuard's UDP socket only; connections to the proxy only |
| Server killed during a download | the VM is offline; for the next 25 s the gateway had no socket but WireGuard's, and new connections failed |
| Server stopped for some seconds | online again afterwards without a restart |
| 400 short connections in a row | PASS. Before the fix 1 % got no answer: a port used again within a minute |
| Time zones `Asia/Tokyo`, `America/New_York` | PASS, set in the guest |
| A clone, which has no key | doesn't start, and says why |

Not tested: a commercial VPN service, Windows and macOS guests, and a capture of the Mac's network (needs an administrator).

## Offline VMs and allowed sites (2026-12-24)

Ubuntu 26.04 (server image, agent 0.7.0) on macOS 27.2, once on Virtualization.framework and once on QEMU, allowed `example.com` and
`*.ubuntu.com`. Both gave the same results.

| Check | Result |
|---|---|
| HTTPS to `example.com`, HTTP to `ports.ubuntu.com` | PASS |
| `github.com`, `www.example.com` (not listed), `http://1.1.1.1` | refused |
| DNS query for `github.com` sent to 8.8.8.8 | answered by the gateway: no such name |
| The Mac's LAN address, the router, ping to 1.1.1.1, IPv6 | not reachable |
| Internet sockets of the VM's own processes (`lsof`) | none; only the gateway has any |
| Gateway killed during a download | the download stops, nothing connects any more, no other gateway starts, the VM's log says so |
| Offline | nothing reachable but the gateway's own address; DNS says no such name |
| Offline start | agent after 14 s. Before the gateway offered a DNS server, 129 s: Ubuntu waits two minutes for one |
| Suspend and resume while offline | PASS, still offline |
| `exec` with exit code and stderr, `push`, `pull` | PASS, through the agent |
| Speed | see [networking.md](networking.md#offline-and-only-allowed-sites) |

Not tested: Windows and macOS guests in these modes, and a packet capture on the Mac (it needs an administrator).

## Commands that outlive the connection (2026-12-24)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. Branch `feat/command-jobs`, debug build of `vitrinectl`, throwaway
library, Fedora 45 with Xfce, agent 0.7.0. All rows on Virtualization.framework and on QEMU.

| A job | Result |
|---|---|
| goes on while the agent is updated (`vitrinectl agent install`), and ends with its own exit code | PASS |
| goes on after the VM was suspended and resumed | PASS |
| goes on when the desktop session ends and the other agent takes over | PASS |
| whose process the kernel ends for lack of memory: the command goes on and decides | PASS |
| that fills the guest's disk: exit code still reported | PASS |
| while the guest restarts: asked to end, reported as stopped | PASS |
| started, read from an offset, waited for, stopped and listed through `vitrinectl mcp` | PASS |

The first two rows ran before the review's fixes, the others after them but before its last two (a job that is starting, a shutdown with a full disk), which have unit tests or were checked by reading. Not run in a VM: macOS guests (the agent's own program was
tested on the Mac itself), Ubuntu and Debian, a guest without systemd, a hung user bus, a real out-of-memory guest (the unit's limit was
lowered instead), an older Vitrine as the VM's owner. Windows guests: see the next section.

## Terminals to come back to, and jobs in Windows (2026-12-26)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. Branch `feat/windows-jobs-terminals`, debug build of `vitrinectl`, throwaway
library, agent 0.8.0. Ubuntu 26.04 without a desktop, first on Virtualization.framework and then moved to QEMU, Windows 11 Pro 26H2 on Arm (build 26300.9457, Traditional
Chinese) on QEMU. `vitrinectl terminal` ran in a real pseudo-terminal, driven by a script.

| A terminal | Ubuntu (bash) | Windows (PowerShell) |
|---|---|---|
| a key until it shows (median) | 6 ms | 15 to 19 ms |
| size at the start and after a change, Chinese text, Ctrl-C, exit code | PASS | PASS |
| a password that is asked for isn't in the output (`read -s`, `Read-Host -AsSecureString`) | PASS | PASS |
| `vi`, and `su` asking for a password | PASS | not tried |
| left with Ctrl-], opened again: the same shell, with what it had shown | PASS | PASS |
| open twice at the same time | PASS | PASS |
| 3000 characters pasted at once | PASS | PASS |
| open while the agent is updated | goes on after 2 s | after 2 s |
| open while the VM is suspended and resumed | goes on after 2 s | after 3 to 4 s |
| its window closed; left with Ctrl-] as the kitty keyboard protocol sends it | PASS | PASS |
| `sudo sleep` in it stopped with `job stop` | PASS | |
| `write_job` through `vitrinectl mcp` | PASS | PASS |

| A job in Windows | Result |
|---|---|
| exit code, both output streams, Chinese output of `cmd` | PASS |
| Chinese text in UTF-8 and in code page 950, written five bytes at a time with pauses | PASS |
| goes on while the agent is updated, and after a suspend and resume | PASS |
| stopped: `ping`, and PowerShell, with what they started | PASS, 1 to 4 s |
| 16 at once, a 17th is refused | PASS |
| 75 MB of output | the first 64 MiB are kept |
| after a restart of the guest | `interrupted` |
| a program of the same user that isn't elevated: read the folder of jobs or make one there, open a terminal's input | denied |

On QEMU a guest whose agent is replaced by the same version, not a newer one, is only noticed after 30 s.

Then, on the same guest:

| Windows | Result |
|---|---|
| disk with 15 MB left: a job that writes 40 MB goes on, ends with its own exit code; the output says that some was dropped | PASS |
| disk with 0 bytes left: jobs, a terminal and `exec` start; a job's end is recorded; jobs work once there is room | PASS |
| signing out: a terminal says it was stopped by Windows, other jobs that they were interrupted; an attached `vitrinectl terminal` ends after 33 s | PASS |
| signed in again: jobs start | PASS |
| x64 build of the agent, under Windows' own x64 emulation: the terminal's rows but suspend, a job's exit code, streams, Chinese text and stop, an update of the agent, the permissions | PASS |
| a user who isn't an administrator, after `install.ps1`: the agent runs, but Windows lets only administrators open its channel to the Mac, so it isn't connected at all | as before |
| the jobs' code as that user, in a program of its own: start, read, stop, a terminal | PASS |

The agent that the unattended setup installs starts only for the account it made. Signing in as another user showed that `vitrinectl agent
install` left the agent's file with the permissions of the home folder it came from: other users couldn't run it, and programs that
aren't elevated could have changed it. An update now gives it those of its folder (checked with `icacls`).

macOS 27.3.1 (26C91) guest on Virtualization.framework, agent 0.6.0, zsh:

| macOS | Result |
|---|---|
| a key until it shows (median) | 27 to 44 ms |
| the terminal's rows above, with `vi` and `su`; `sudo sleep` stopped; `write_job` through MCP | PASS after a fix: Ctrl-C did nothing in zsh (below) |
| open or a job running while the agent is updated; while the VM is suspended and resumed | go on after 2 s; 3 s |
| exit code, both streams, Chinese in pieces, stop (also of a command that ignores it), 16 at once, 75 MB of output | PASS |
| the jobs' folder on a full 30 MB volume: running jobs end with their own codes; a new one is refused with the reason | PASS |
| signing out (`launchctl bootout`, signed in again by itself) | jobs and terminals go on |
| after a restart of the guest | `interrupted`; new jobs start |

A terminal that `posix_spawn` opens isn't its session's until the program takes it, which `sh` does and `zsh` doesn't: Ctrl-C, Ctrl-Z and
`/dev/tty` didn't work in a macOS guest's default shell. The agent's tests had only pressed Ctrl-C under `sh`; there is one for the shell now.

After the review's last fixes only the terminal rows, the Chinese text and the permissions ran again; suspend and the other rows of
Windows jobs ran just before them.

Not run: Windows 11 on an x64 processor.

## Reading the screen as text (2026-12-24)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. Branch `feat/read-screen`, debug build of `vitrinectl`, throwaway
Fedora 45 VMs with the Xfce desktop at 1920×1200, on Virtualization.framework (`f1`) and QEMU (`q1`).

| Check | f1 | q1 |
| --- | --- | --- |
| `read_screen` over MCP: panel, desktop icons, menu entries, terminal text | PASS, 1.4 to 1.7 s a call | PASS, 1.3 to 1.7 s |
| `find` "Applications", `click` there, `find` "Terminal Emulator", `click` there, type a command, `find` its output | PASS | PASS |
| The points follow the last `screenshot` (`max_width` 800 after the default) | PASS | PASS |
| Chinese in the terminal: 系統設定 網路連線 確定 取消 read exactly, `find` 網路連線 gives its middle | PASS | PASS |
| A screen without text (black or white while the desktop installs): says so | PASS | PASS |
| Before any system runs: the UEFI messages and boot menu of an empty QEMU VM, in 8×19-pixel letters | — | PASS, every entry (`PXEv4` as `PXE04`) |

Gaps: for one real screen Vision found nothing at all in one of the parts, each time again; the others had its text. `read_screen` therefore reads
the whole screen once more to fill such gaps. Once, while a new build loaded the model, Vision failed with `CRImageReaderError`; it
didn't happen again, and a failed part is now tried twice. With the real recognition on drawn screens, compared line by line
(`l` and `1`, `O` and `0` taken as the same):

| Drawn | Result |
| --- | --- |
| Windows with 11 to 15-point text in English and Chinese at random places, 1280×800 to 3024×1964, 1,097 lines | no line lost, 7 % of the characters misread, one stray extra line |
| Random words and long paths, lines of all lengths, 13 to 26 pixels, 1280×800 to 5120×2880, 900 lines | 22 lines with more than three wrong characters |
| The same, every line as wide as the screen, 900 lines | 231 such lines, nearly all of them 13 or 16 pixels high: part of the line missing or misread |

Misread: window and menu icons come out as stray characters (`*`, `®`, `>_`), the clock as `2026:12-24`, `l` as `1` in `wc -l`, and
`[` as `I`. Small text on a large screen: a unit test draws 13-pixel text on 2560×1600, with a line wider than one part. Not run: a
Retina guest, Windows and macOS guests, and a text console: the Fedora and Ubuntu cloud images draw none on the display (no `/dev/fb0`).

## Linux agent without a desktop (2026-12-23)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. Branch `feat/headless-linux-agent`, debug build of `vitrinectl`, throwaway
library, agent 0.6.0. Commands and copies through `vitrinectl mcp`, which says whether the agent or SSH was used.

| Check | Virtualization.framework | QEMU |
|---|---|---|
| Ubuntu 26.04 without a desktop: agent connects, `exec` as the account, a file there and back | PASS | PASS |
| The same after a restart with nobody logged in | PASS, on a host-only network after 2 minutes, which Ubuntu waits for its network | PASS |
| Address on a host-only network (`vitrinectl ip`) | PASS | — |
| Fedora 45: without a desktop first, the full agent once Xfce is installed | PASS | — |
| Fedora 45 started with its desktop: the full agent | PASS | PASS |
| Logging out of Xfce: back to the agent without a desktop | PASS | PASS |
| Logging in again | PASS | — |
| A command running while the user logs out | — | PASS: reported as failed at once |
| Another account's desktop: its agent talks to the host, and the first account's again after it logs out | PASS | — |
| The same with the other account's services staying after its logout (linger) | PASS | — |
| Installed again by another account: that one's agent starts with the guest, the first one's doesn't | PASS | — |
| Update from agent 0.5.1 with `vitrinectl agent install` | PASS | — |

The QEMU guests were copies of the disks of the others. Not tried: Debian, distributions other than these, a Wayland desktop.

## Ubuntu and Fedora desktops round (2026-12-23)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1, with other work running on the Mac. Branch
`feat/ubuntu-fedora-desktops`, debug build of `vitrinectl`, throwaway library, one VM at a time, 4 GB of memory, 32 GB disk, agent
0.5.1, everything on Virtualization.framework. Ubuntu 26.04.1 LTS, Fedora 45 (Cloud 1.4) and Debian 13.8, each with Xfce, each installed
from nothing and left alone until it was done. Account `John.Doe`; in Fedora and Debian also a full name with Chinese, quotes, `$HOME` and
backslashes.

- The branch changed during the round. Its commits aren't named here because it is merged as one. The undisturbed Ubuntu was created through
  MCP with the script as it was before its last fix, which changed one line (the group of the Xfce settings); the undisturbed Fedora with
  `vitrinectl` right after that fix; Debian and the runs that were cut or had no network once Debian's text size and power button were
  fixed too, which changed only Debian's settings.
- `vitrinectl` can't set a Retina display while creating, and Debian's cached image was older than the published list. For
  Retina, for Debian and for the unreachable mirrors a separate build had a temporary patch of the installer (pixels per inch, no
  checksum for the cached image, mirrors pointed at 127.0.0.1). It was not committed.

| Check | Ubuntu 26.04 | Fedora 45 | Debian 13 |
|---|---|---|---|
| Time from the start of the VM until the desktop is ready | 377 s (from `create_vm`) | 165 s | 772 s |
| Space of the VM on the Mac; used in the guest | 4.7 GB; 4.4 GB | 2.7 GB; 1.9 GB | 5.3 GB; 4.7 GB |
| Automatic login, X11 session, `sudo`, network, no failed service | PASS | PASS | PASS |
| `sudo vitrine-install-desktop` by hand in the first seconds | PASS: refused with a reason (exit 75); the first boot's own run went on | PASS: the same | N/A: cloud-init installs the desktop |
| The notes at login and on the console are gone afterwards; the command then says "installed already" | PASS | PASS | N/A |
| Shared folder both ways, Chinese folder name | PASS | PASS | PASS |
| Agent installed by Vitrine itself, `exec` as the account | PASS, over the agent | PASS, over SSH | PASS, over SSH |
| Clipboard both ways, Chinese and emoji; window list, resize and focus (a test program speaking the agent's protocol in the guest) | PASS | PASS | PASS |
| Retina (3024×1890): Xfce at 2× with text of normal size, the agent reports scale 2 | PASS (in the VM with the power cuts; Xfce's settings, not the agent's report) | PASS | PASS, also seen on a screenshot |
| `stop` 5, 7 and 10 s after the desktop appeared, and after 3 minutes | PASS: off within 8 s each time, logind shuts down | PASS: within 7 s | PASS: within 7 s |
| `systemd-inhibit`: Xfce's power manager leaves the power button to logind | PASS | PASS | PASS |
| Second boot: desktop, share, agent, settings | PASS | PASS | PASS |
| SELinux | N/A | PASS: enforcing, no denial from Vitrine's settings. One of `plymouthd` about `/var`, which Vitrine doesn't touch | N/A |
| Power cut before the install started | PASS: the next boot installs the desktop by itself | PASS: the same | — |
| Power cut in the middle of the packages, then `sudo vitrine-install-desktop` | PASS: automatic login, 2×, power button and share are there; `dpkg-query` works after the cut | PASS: the same; `rpm -qa` works after the cut | N/A |
| The same command while the desktop is in use | PASS: the session goes on, it asks for a restart, and wrong Xfce settings are right at once and after the restart | PASS: the same | N/A |
| Mirrors out of reach during the first boot | PASS: stops with apt's reason, the note stays, a later run installs the desktop. Lost for 8 s only: goes on by itself | — | — |
| Package lists locked for 45 s by another program | PASS: says once that it waits, then goes on | N/A | N/A |
| Headless | — | PASS: `mcp-create-e2e.py`, `exec` answers after 18 s | PASS: ready after 48 s, 2.6 GB |

Debian's text was four times too large on Retina displays in VMs made with 0.4.2 and earlier, and `stop` cut its power after half a minute. Both are fixed for
newly created VMs only. Existing Debian VMs keep their settings; with the old text size (192 dpi, set by hand in the new VM) the agent
still reports scale 2.

Checked afterwards (once `create_status` told the desktop's state and the agent the right window names, through `vitrinectl mcp`, two VMs at a time):

- MCP's `create_status`, polled every one to two seconds, in Ubuntu and Fedora: `installing` from the first SSH login on and `done` at the end, nothing
  else in between; after a restart no answer first, then `done`; mirrors out of reach and (Ubuntu) a power cut among the packages: `stopped`, then
  `installing` during `sudo vitrine-install-desktop` and `done`. No `desktop` field in a headless Fedora.
- Fedora: Thunar's windows are called "Thunar File Manager" (they were "Bulk Rename"). Read with a test program that uses the agent's own code.

**Known**:

- When Xfce's power settings were changed in the running session, `stop` right after a repair still cut the power after 30 to 35 s: the
  running power manager keeps the old values until the restart. With the settings Vitrine writes it stopped cleanly.
- Debian's network icon in the panel shows "disconnected" although the network works, because NetworkManager doesn't manage it there.
- `create_status` says "done" for a Debian desktop from the guest's packages and `/etc/fstab`. That was only tested with stand-ins, not in a
  real Debian guest.

| Suite | State | Result |
|---|---|---|
| `swift test --no-parallel` | the branch's final code | 1036 passed, 0 failed, 2 skipped (they start a real Virtualization.framework VM and need its entitlement) |
| `go test`, `go vet` (Linux and Windows guest agents) | the same, with the fix of the window names | 10 packages ok |

**In the app's window** (test build from before the fix of the window names, Fedora):

- Assistant: all seven choices fit, the buttons stay visible at the smallest height (488 pt), the suggested name and the memory follow the
  choice, and a name typed by hand is kept.
- A VM created with the Create button had its desktop, automatic login and the agent after about 2.5 minutes; `stop` took 1.9 s.
- The display followed the window from 896×388 to 784×388 and 1920×988. With windows open, Xfce's auto-hiding dock stayed at its old place
  until they were closed.
- Seamless windows: Terminal and Thunar each had their own window, with a Chinese title shown correctly. Thunar was still called
  "Bulk Rename" in this build. Leaving seamless mode was not tried.

**Not tested**:

- Debian from the image published today; the cached one was used.
- Fedora without a network with this version of the script, and a guest with its network adapter off (only the mirrors were unreachable).
- macOS 14 and 15 as the host. Swift 6.2.4, which CI uses, was not tried here.

## Backup and restore round (2026-12-23)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1, Homebrew QEMU 11.2.0, with other builds running on
the Mac. `vitrinectl`, release build of 6b3e0d6 (branch `feat/vm-backup-export`), throwaway library, one VM at a time.
Guest: the Debian 13 arm64 spike image imported onto the QEMU backend, 4 vCPU, 4 GB, agent 0.5.0, in a Weston session with
Xwayland. In it: 4 × 100 MB of random data, a 2 GB sparse file and 4,001 small files, with their SHA-256. The 25.8 GB disk takes
2.95 GB on the Mac. Sizes are decimal.

The guest was prepared by hand before the export, so not everything below is what a plain import gives:

- The image's network settings (netplan, written by cloud-init) matched the adapter by its MAC address. They were changed
  to match the interface name. **A guest whose network settings name its MAC address has no network after a restore with
  a new identity, until those settings are changed in the guest.** That follows from how netplan works; a restore with
  the image's own settings was not run. The restore says so in its notes (since 53a6e6c, where the text was seen).
- In the VM's `config.json`, `backend: qemu` and the image's old MAC address were set by hand (the import had chosen
  Virtualization.framework and a new address).
- The file with the guest account's password was put into the VM's package by hand; Vitrine writes one only for the guests
  it installs itself.

| Check | Result |
|---|---|
| Export with a password | PASS: 10.3 s, 1.44 GB |
| Export without one, the VM started again at once | PASS: 6.5 s, 1.43 GB. The VM ran 0.7 s after the export began, while it was still writing. The disk restored from that backup is bit for bit the disk before the export; the original's had changed since |
| Restore next to the original | PASS: 4.2 s. Named `lin-2`, new id and MAC address. With the network settings prepared as above, it boots, SSH after 12 s, the agent connects, `vitrinectl exec` works, all 4,006 checksums are right, the forced `e2fsck` at its first boot finds nothing to repair |
| Restore after the original was deleted (from the backup with a password) | PASS: 7.8 s. Same name, id and MAC address; disk and firmware variables bit for bit the same, the file with the guest account's password (put there by hand) is back. Boots, agent, checksums and `e2fsck` as above |
| Space of the restored disk | PASS: 2.93 GB, the original 2.95 GB (blocks of zeros are left out) |
| What isn't taken over | PASS: the shared folder and a port forward on 0.0.0.0 are left out and named; the forward on 127.0.0.1 and clipboard sharing stay and are pointed out |
| One bit flipped in the middle; cut at 90 % (each with and without a password) | PASS: all four refused with a reason, exit 1, and the library stayed empty |
| Wrong password; no password | PASS: both refused with a reason, exit 1. That the library stays empty was checked again with the release build of 53a6e6c and the backup of a VM that has a 5 MB disk and never boots |
| Export onto an existing file | PASS: refused |
| Backup over 4 GB to a FAT32 disk image (4 disks of 1.2 GB random data) | PASS: stops at the format's limit after 11 s with "can't hold files over 4 GB; choose a disk formatted as APFS or ExFAT"; nothing is left on it |
| The same to an ExFAT disk image, and restored from it | PASS: 4.83 GB in 15.9 s, restored in 8.4 s, all disks bit for bit the same. macOS adds its small `._` file next to the backup there |
| `scripts/tests/backup-cli.sh` | PASS |
| Swift test suites | At 075840b, after the last changes: 934 tests run one after another, 0 failures, 2 skipped (they start a real Virtualization.framework VM and need its entitlement) |

**Not tested**:

- With a real VM: an export without clones (the VMs not on APFS, or 5 GB or less free), where the VM stays locked until the
  file is written; and cancelling an export or a restore. `scripts/tests/backup-cli.sh` and the unit tests do both with
  small disks and no guest.
- macOS guests: no installer (IPSW) on this Mac then; tested since, see the top of this file.
- Guests on Virtualization.framework, and x86_64 guests.
- macOS 14 and 15 as the host, and restoring on a different Mac.
- Backups on network shares and in iCloud Drive.
- The app's sheets with these VMs: this round used the command line.

### Windows 11 on Arm

Same Mac, QEMU 11.2.0, swtpm 0.10.2. Two scratch VMs, one after the other, from the zh-TW Windows 11 ISO, build 26300.9457, installed with `create-windows`, agent 0.5.0, 4 vCPU, 64 GB disk:
the first with 8 GB of memory (`vitrinectl` of 1f3ca0b), the second with 4 GB (379156a). In each: one random file (300 MB, 50 MB), 400 small files with Chinese names and an empty one, with their SHA-256, and an
RSA key in the Microsoft Platform Crypto Provider. Shut down from Windows. A restored VM is compared with a normal boot before the export.

For the restore next to the original the Mac had too little room for two disks and a backup. So the second VM was made smaller (most Store apps, Edge and the recovery image removed, Windows Update off, page file limited to 1 GB), and the original's disk image was
deleted after the export, with the rest of its package left in place. Before the first boot it was put back by hand as an APFS clone of the restored disk; its SHA-256 is that of the disk that was exported.

| Check | Result |
|---|---|
| Export with a password | PASS: 56 s, 13.15 GB from a disk that takes 14.52 GB (probably because Windows had compressed its system files itself, CompactOS; not measured); the original's files are unchanged. The smaller VM: 43 s, 8.59 GB from 9.85 GB |
| Restore after the original was deleted | PASS: 42 s. Same name, id and MAC address; disk, firmware variables, TPM state and configuration bit for bit the same. The disk takes 14.44 GB |
| First boot of that VM | PASS: the agent connects after 24 s, as before the export; all 402 files are right, `chkdsk C: /scan` finds nothing, the event log has no new kind of error, network and HTTPS work, MachineGuid is the same |
| Restore next to the original | PASS: 30 s. New id and MAC address, and a note says so; disk, firmware variables and TPM state bit for bit the same. The rest of the original's package wasn't changed |
| First boot of the VM with the new identity | PASS: agent after 31 s, all 402 files right, `chkdsk` clean, no new kind of error. The network works at once with the new MAC address (DHCP); Windows sees no new adapter and no new network. Computer name and MachineGuid stay those of the original |
| Original and restored VM at the same time | PASS: both agents connect, each VM has its own files, HTTPS works in both, no address conflict. Both have 10.0.2.15, because each has a NAT network of its own |
| TPM | PASS: the key made before the export opens and gives the same signature in both restored VMs, also with the new identity and while the original runs. `Get-Tpm` fails with 0x80284001 and the TPM driver logs event 15, as before the export (see the 0.4.2 round) |
| Wrong password | PASS: refused, exit 1, no VM |

**Not tested** with Windows:

- Original and restored VM on one network (named or bridged). They have the same computer name there, until one is renamed in Windows.
- An activated Windows (these never were), so also not whether a new identity costs the activation; and BitLocker (off).
- Secure Boot: Arm guests have none. x64 guests weren't tried.
- A backup without a password, and starting the VM while the export is still writing (both done with Linux).

## 0.4.2 round (2026-12-22)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1. The only change since 0.4.1 is #46 (windows of VMs that
no longer exist). Run on its branch, before the version bump, with throwaway VMs that have no guest installed.

| Check | Result |
|---|---|
| Swift test suites | 790 tests, 0 failures |
| `scripts/tests/lifecycle-integrity.py`, debug build | 14 of 14 |
| Quit with VM and Configuration windows open, delete the VMs, relaunch (windows restored by macOS) | PASS: all 72 windows closed over 12 rounds, half launched in the background; in 2 rounds macOS ignored the first dismissal and the second closed the windows. With a single dismissal, 3 of 9 rounds left windows open |
| VM removed in the app (the function behind Remove…), or its folder deleted outside it, with its windows open | PASS (3 rounds and 1), before the dismissal was repeated; not run again after |
| VM with a damaged configuration | its windows stay open with the message, as intended |
| Guests, QEMU and 3D | Windows only, see below |

### Windows 11 on Arm with QEMU 11.2.0

Same Mac, Homebrew QEMU 11.2.0, swtpm 0.10.2_1, libtpms 0.10.3; debug build of a3bc370 (the same source as v0.4.2).
A scratch VM from the zh-TW Windows 11 ISO, build 26300.9457: 6 vCPU, 8 GB, 64 GB disk.

| Check | Result |
|---|---|
| Unattended `create-windows` and first run | PASS: the agent connected after 12 min; Vitrine ejected the ISOs and restarted into a 1920×1080 desktop |
| MCP `pull_file` through the agent | PASS: a 50 MB file (same SHA-256), a Chinese file name with a space, a folder with an empty file and a subfolder; a missing file is an error, and `~/.ssh` is refused with nothing written. `push_file` back in: PASS. The SSH path was not tried |
| TPM: RSA key in the Microsoft Platform Crypto Provider | PASS: created, signs and verifies; still there with the same signature after a restart, a suspend and resume, and a boot on the 3D runtime |
| TPM: `Get-Tpm`, BitLocker with a TPM protector | **FAIL**: `Get-Tpm` gives 0x80284001, `Enable-BitLocker -TpmProtector` 0x80310002, and the TPM driver logs event 15 (0xC0000034) over and over, though Windows also logs the TPM as provisioned. Windows reports no physical presence interface: Vitrine passes `ppi=off`, because with `ppi=on` QEMU 11.2 aborts on HVF (`HV_BAD_ARGUMENT`). That this is the cause is likely, not proven. The VM has no Secure Boot either. Not compared with an older QEMU |
| Suspend and resume | PASS: 3.3 GB of state written in 28 s; same boot time and Notepad still open after the resume, clock right |
| 3D on (runtime 0.1.1, its own QEMU 10.0.12), driver install, WebGL in Edge | PASS: ANGLE on the VirtIO GPU 3D controller, Direct3D11 |
| 3D off again | PASS: driver removed, then "Red Hat VirtIO GPU DOD controller" at 1920×1080 on QEMU 11.2 |

## 0.4.1 round (2026-12-22)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1, Homebrew QEMU 11.2.0, 3D runtime 0.1.1. Run on
the #45 branch (f537cc0, before the version bump; the snapshot `kill -9` runs on ee8eaf9).

| Check | Result |
|---|---|
| Swift test suites | 789 tests, 0 failures; the 2 that start a real Virtualization.framework VM skip without its entitlement and passed in a test runner signed with it (at 43b080e) |
| `scripts/tests/lifecycle-integrity.py`, release build | 14 of 14 |
| `go vet`, `go test` and the four cross builds (Linux/Windows agent) | ok |
| New Arm VM on QEMU 11.2.0: Debian 13 generic image, 2 vCPU, 2 GB | PASS: login prompt, and again after a restart with the same variable store |
| The same with 3D on (runtime 0.1.1) | PASS: login prompt; the 3D workloads were not run again |
| New x86_64 VM on QEMU 11.2.0, blank ISO, with and without Secure Boot | PASS as far as it goes: the firmware reaches its boot menu, and its variables (PK, KEK and db with Secure Boot) survive a restart. Nothing was booted, so enforcement was not tested |
| `kill -9` during snapshot restores | 191 kills left 101 unfinished restores; every one was recovered, no VM damaged |
| Windows guests and swtpm on QEMU 11.2.0; `pull_file` against a real guest | not tested |

## 0.4.0 round (2026-12-08)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1, 3D runtime 0.1.1. Run on main after
#43 (242b143) with the version bump on top. The features themselves were tested on their pull
requests before they were merged: #40 (agent exec and file copy), #41 (Setup language), #42 (3D on
Linux) and #43 (Windows 3D), see the sections below.

| Check | Result |
|---|---|
| `swift test` | 740 tests, 0 failures |
| `go vet` and `go test` (Linux/Windows agent) | all packages ok |
| `scripts/build-app.sh debug` | builds `Vitrine.app` 0.4.0 with the Windows agent (arm64 and amd64) bundled |
| Linux 3D after #40 and #43 merged: `scripts/smoke-3d.sh`, a fresh import of the spike desktop image (Debian 13 XFCE, 4 vCPU, 4 GB, 2560×1600) on QEMU with 3D on, guest commands over SSH | PASS: OpenGL `virgl (Apple M1 Max)`, Vulkan `Virtio-GPU Venus (Apple M1 Max)`, glmark2 (es2-drm subset) 520; the script's stop shut the VM down cleanly. Left idle past the guest's 600 s blank and DPMS timeouts afterwards ("Monitor is Off" at 17 min), the VM stayed up |
| QEMU abort on a 3D VM | **observed once, not reproduced**: on the first boot of the import (its NIC had a new MAC, so the image's MAC-bound network config left it without a network and the smoke test could not reach it) QEMU aborted with `qemu_memfd_alloc(): failed to allocate shared memory: No such file or directory` (status 6), about when the failed smoke test stopped the VM, 10 min after the start. On macOS that path creates a temporary file in `TMPDIR` (QEMU has no memfd there) to back a new display surface and aborts if it fails; `ENOENT` is what `mkstemp` returns when the folder is missing, yet `TMPDIR` (`/var/folders/…/T/`) was not recreated. The Mac's free space swung between about 26 and 63 GB that afternoon (other work), and the free space at the moment of the abort is unknown. Not reproduced by: the same no-network run with the failed smoke test and its stop (free space never below 54 GB), three more boot-and-stop cycles, forcing DPMS off and on, activating the screen saver, locking the screen, and idling past the guest's 600 s blank and DPMS timeouts |

## 3D acceleration round (2026-12-02)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1, runtime 0.1.0, and 0.1.1 where a row says so (UTM-fork QEMU 10.0.12,
virglrenderer, ANGLE, MoltenVK, DXMT). Guest: Debian 13 arm64, 4 vCPU, 4 GB, 1280×800, imported from the
spike image onto the QEMU backend with `display.acceleration3D` on. Run by `scripts/smoke-3d.sh`
(guest commands over SSH: the imported VM has no stored guest account for `vitrinectl exec`), on the
commit after e24fed7 that adds the script.

| Check | Result |
|---|---|
| OpenGL, `eglinfo -B` (GBM/surfaceless; no X display in the guest) | PASS: `virgl (Apple M1 Max)`, OpenGL 4.1 Core, ES 3.0 |
| Vulkan, `vulkaninfo --summary` | PASS: `Virtio-GPU Venus (Apple M1 Max)` |
| `glmark2-es2-drm`, 5 benchmarks (build, texture, shading, bump, refract), score > 50 | PASS: 431 and 467 in two runs |
| Suspend a 3D VM | PASS after the final-review fixes (same imported spike disk, runtime 0.1.0): `vitrinectl suspend` returned at once (0.02 s, exit 1) with `can't suspend …: VMs with 3D acceleration can't save their state; shut it down instead`; the VM stayed running and `vitrinectl stop` then shut it down in about 1 s. Before the fixes QEMU refused it (`virgl is not yet migratable`), but `vitrinectl suspend` waited 90 s (`did not stop within 90s; try force`), the log said `Could not confirm QEMU recovery`, and `stop --force` was needed; the guest stayed up meanwhile. The app's Suspend buttons and the quit path were not exercised live (unit-tested) |
| Windows 3D (viogpu3d, D3D11 via Neptune/DXMT), runtime 0.1.1, 2026-12-03 | PASS, by hand: a fresh Windows 11 Arm (build 26300, zh-TW ISO) from `create-windows`, viogpu3d (utmapp, signed) installed by hand, run with `VITRINE_3D_WINDOWS=1`. Device Manager: "Red Hat VirtIO GPU 3D controller", OK. Edge WebGL, run in the desktop session: ANGLE on the VirtIO GPU 3D controller (Direct3D11); a full-screen fill test ran at 74.5 and 69.1 fps against about 1 fps on WARP. Desktop upright, mouse and keyboard work, a manual change to 1920×1080 in Settings is followed by the window. Sleep is disabled with the 3D reason. Quitting the app with WebGL running ends app, QEMU and render server in about 18 s with no prompt, and the next boot's System log has 1074/6006 and no 41/6008. Limits: the guest boots at 1024×768 (window pillarboxed) and does not follow window resizes. Over `exec`/SSH the guest is in session 0, which has no GPU (Edge reports no renderer), so `smoke-3d.sh` now runs the WebGL probe as an interactive scheduled task in the signed-in user's session; that script path itself has not been re-run on a guest |
| Windows 3D, Task 12 Step 0 (scratch VM `t12`: Windows 11 Arm 26300, zh-TW ISO, agent 0.4.0, runtime 0.1.1), 2026-12-07 | (a) 3D on with only the plain display driver (viogpudo) installed: PASS, the desktop shows, 1920×1080 (SPICE screenshot). (b) Driver folder copied to `C:\Windows\Temp\vitrine-viogpu3d` and `pnputil /add-driver …\viogpu3d.inf /install` run through the agent's `exec`: PASS, exit 0 and live without a restart ("Red Hat VirtIO GPU 3D controller" OK, the display drops to 1024×768); after a restart Edge WebGL is ANGLE on the VirtIO GPU 3D controller (Direct3D11), through the session-aware `smoke-3d.sh` probe. (c) 3D turned off with viogpu3d installed: FAIL as expected, a black screen ("Display output is not active."), device CM_PROB_FAILED_POST_START, so turning 3D off needs the driver removed. The off-path by hand: Basic display on → desktop on ramfb at 800×600, agent connects; viogpu3d removed (`pnputil /delete-driver` needs the published oemN.inf name, so it is looked up with `Get-WindowsDriver`; about 3.6 s); Basic display off → "Red Hat VirtIO GPU DOD controller" OK, 1920×1080: PASS |
| Windows 3D driver install and removal, Task 12 Step 4 (same `t12`, `vitrinectl`, run with `VITRINE_3D_WINDOWS=1`), at 3d9b293, 2026-12-08 | PASS: `vitrinectl drivers t12 --3d` downloads and checks viogpu3d 0.6, pushes it through the agent and pnputil exits 0 ("installed the 3D driver in t12"); D3D11 WebGL works without a restart, so exit 0 asks for none. A repeat install says "t12 already has the 3D driver" (pnputil 259). `set --3d off` turns Basic display on and marks the driver for removal; at the next start the owner removed it once the agent connected ("t12: removed the 3D driver; …" in `vitrinectl run`). The shutdown and start after that (Windows on "Red Hat VirtIO GPU DOD controller" at 1920×1080) is from the run before 3d9b293; the re-run at 3d9b293 went up to the removal notice. **Not yet run on a guest:** the app's Install 3D Driver button (same code as the CLI), the SSH-only path (agent disconnected, SSH up; scp to `C:\…` and the printed exit code from the final-review fix), the off-path ending in a suspend and a resume (Basic display now stays on until a shutdown), the uninstall script with `$ErrorActionPreference = 'Stop'`, and DXMT's log going to the VM's folder. The Windows gate (`VITRINE_3D_WINDOWS`) stays closed until these are run (they were run on 2026-12-08, see the Windows 3D round below, and the gate is gone) |
| Desktop `glxinfo -B` under X or Wayland | PASS under X (runtime 0.1.1, imported `debian-desktop` image, XFCE): `virgl (Apple M1 Max)`, OpenGL 4.1 Core; glmark2 (X11, the 5 benchmarks above) 2096 |
| X11 Vulkan window, `vkcube` on Venus through DRI3, `gl=core` | PASS with runtime 0.1.1 (virglrenderer patch `scripts/patches/virglrenderer/0001`): the cube renders and rotates, the desktop stays live (an xterm started afterwards is drawn, the clock advances), no `SET_TYPE` or context errors in `qemu.log`; `vkcube --c 3000` 3.0 s wall. With runtime 0.1.0 the window stayed black and the whole desktop froze (Xorg's context was put in error). Occasional tearing in the vkcube window (1 of 10 captures), likely because nothing orders Venus's writes to a swapchain image against Xorg's later reads of it |
| Fullscreen X11 Vulkan, `vkcube` made fullscreen through `_NET_WM_STATE`, `gl=core` | PASS with runtime 0.1.1 including the QEMU patch (`scripts/patches/qemu/0001`, archive `cc8ed0c0…0cb1`), fresh import of the spike image, 1280×800, two screenshots 1 s apart in each mode: windowed with the XFCE compositor on, fullscreen with it on, fullscreen with it off (`xfwm4 /general/use_compositing false`), windowed with it off and fullscreen with it off again all rotate, upright; after `vkcube` exits the desktop is back and static with the compositor off and on. `glxinfo -B`: `virgl (Apple M1 Max)`, OpenGL 4.1 Core; glmark2 (X11, the 5 benchmarks above) 1920; no context or `SET_TYPE` errors in `qemu.log`. Before the QEMU patch the compositor-off fullscreen picture froze on the last composited frame (Xorg page-flips to the Venus image, a shared-memory blob for which QEMU's `set_scanout_blob` got no native handle without EGL, and its dmabuf fallback is not displayed on macOS); the patch shows such a blob's GL texture instead and refreshes it on every flush. Whether a frame can arrive one flush late was not measured; 12 consecutive fullscreen captures showed no tearing. Repackaged as `92d136eb…80b6` (tar entries owned by root:wheel): every file is byte-identical with the same mode except `lib/libqemu-aarch64-softmmu.dylib`, which the rebuild re-linked (same size, different layout); on a fresh import of that archive `glxinfo -B` again gave 4.1 Core, windowed and fullscreen `vkcube` with the compositor off both rotate, the desktop came back after it exited, and `qemu.log` had no errors. With runtime 0.1.0 the whole desktop froze in both modes |
| Blob scanout that no GL context has used, `gl=core` | **known**, not observed: the QEMU patch shows a shared-memory blob through its GL texture, and a blob no guest GL context has typed yet has no texture (`tex_id` 0). QEMU then takes the old dmabuf path, which macOS does not display, so such a scanout would still freeze the picture. Xorg's and vkcube's scanouts are typed, so none of the runs above hit it |
| `gl=es` (the Windows argument set) on the Linux disk, runtime 0.1.1 with the QEMU patch | PASS: imported as guest OS `windows` and run with `VITRINE_3D_WINDOWS=1`, so QEMU got `neptune=true`, SPICE `gl=es`, `-rtc base=localtime` and the `NPT_*` variables; it booted to the XFCE desktop, the host screenshot is upright, the guest renderer is `virgl`, and `qemu.log` has no errors. The QEMU patch is inactive here (EGL is present), so this is the unchanged path. DXMT itself (the D3D side) was not exercised: no Windows guest |
| No build-machine paths in the runtime archive (0.1.1, `92d136eb…80b6`) | PASS: `scripts/tests/3d-runtime-check.sh` (h) finds no `/Users/`, `/private/tmp/`, `/private/var/folders/` or `build/runtime3d/` in any of the 123 files (binaries included), and (i) shows QEMU's data directories relocating to `<runtime>/bin/../share/qemu` (QEMU is now configured with the neutral prefix `/opt/vitrine-runtime3d`); the VM above found `efi-virtio.rom` there. Paths were rewritten in place (same length) inside embedded GPU code: 81 in the Metal library ANGLE embeds in GLESv2, and 3 in the LLVM bitcode modules embedded in dxmt-native (`air_msad`, `air_samplepos`, `air_tessellation`; dxmt-native's own Metal library is untouched). The tar entries are owned by root:wheel (check (j)). The Windows path (GLESv2 under `gl=es` with DXMT) needs a Windows smoke test before this archive is published |
| Display size change under `vitrinectl run --gui` (`vitrinectl display NAME 1600x1000`), no Vulkan app run before | runtime 0.1.1, window following on: right after, the scanout is 1600×1000 and upright, with the panel and dock already moved and the newly exposed area still black until the desktop repaints; within 3 s the window-follow set the guest back to the window's size (1024×640), upright, and it stayed that way at 30 s |
| Configured resolution on a 3D VM (`xres`/`yres`), with `agent-mouse=off` | PASS: configured 2560×1600, `vitrinectl screenshot` of the scanout 2560×1600 (QEMU's own default is 1280×800); QEMU started with `agent-mouse=off`. Pointer input with spice-vdagent: not measured |
| Resize with spice-vdagent on a 3D VM | not measured here; see "Fixes after 0.6.0" |
| Mac sleep/wake, several 3D VMs at once | not measured |

Spike measurements (2026-12-02, same Mac, one-off builds before Vitrine integrated them; from
`vitrine-3d-spike/spike-report.md`, not re-run on this commit): Debian glmark2 subset 369 with
`gl=core`, 240 with `gl=es` (ANGLE), 9 on llvmpipe; vkmark 1359 on Venus against 448 on llvmpipe;
SPICE zero-copy display about 395 frames/s at 1280×800. Windows 11 Arm: D3D11 through Neptune/DXMT
rendered correctly, a fill-rate test ran at 33 FPS on the GPU against about 1 FPS on WARP; D3D12 is
unavailable and Vulkan drawing was not verified. Those Windows numbers are fill rate only.

## Windows 3D round (2026-12-08)

Host: MacBook Pro (`MacBookPro18,4`), Apple M1 Max, macOS 27.2.1, runtime 0.1.1. Guest: scratch VM `w3d`, a
fresh Windows 11 Pro Arm 26H2 (build 26300.9457, zh-TW ISO) from `create-windows --user`, 3D on, agent 0.5.0,
viogpu3d 0.6. No `VITRINE_3D_WINDOWS` from 845a624 on (the gate is removed in 3841af5). App runs are a debug
`dist/Vitrine.app` with a scratch `VITRINE_HOME`.

| Check | Result |
|---|---|
| Mode list and dynamic change (probe before the host wiring) | PASS: viogpu3d offers 22 modes, all 32-bit (640×480 to 5120×2160); `ChangeDisplaySettingsEx` from the signed-in user's session changes the mode live. The agent route for window-follow is used |
| Window follows, `vitrinectl display`, at c58d199 | PASS: at agent connect 1024×768 → 1920×1080 ("display: asking Windows for 1920x1080 (agent connected)"); `vitrinectl display w3d 1600x1000` → 1440×900 in 0.6 s; 1280x720 → 1280×720 |
| Window follows in the app, at f3a8fae | PASS: full screen asks 3024×1774 → Windows picks 2048×1152; out of full screen, a 1100×760 pt window asks 2200×1396 → 1920×1200; 800×560 pt asks 1600×996 → 1440×900; back to full screen → 2048×1152 (the guest's "display mode … (asked …)" log lines and `vitrinectl screenshot` sizes agree). Two earlier choosers were replaced after this run: "largest that fits" (845a624) took 4:3 1920×1440 for a 3024×1634 view, and "most of the view filled" (1b5f00a) took 1280×768 for 3024×1774 |
| Install 3D Driver button in the app (Configuration → Hardware → Graphics), at 845a624 | PASS: note "3D 驅動程式已安裝。"; the log re-sends the size "(3D driver installed)" and Windows changes mode right after |
| Install under a headless `vitrinectl run` (no view to ask again), at 26f3e47 | PASS: from the plain VirtIO display driver at 1920×1080, `vitrinectl drivers w3d --3d` → "installed the 3D driver in w3d"; the size sent right after the install ("3D driver installed") went unanswered while the driver changed over, and the second send 3 s later ("3D driver installed, again") set 1920×1080, the configured size (`vitrinectl screenshot` 1920×1080). Before 26f3e47 there was only the first send |
| SSH-only install (agent exe renamed and stopped, SSH up), at c58d199 and 845a624 | PASS: `vitrinectl drivers w3d --3d` copies the driver with scp to `C:\…` and runs pnputil inside the `cmd /v:on` exit-code wrapper: exit 0 "installed the 3D driver in w3d", a repeat reads 259 "w3d already has the 3D driver"; device "Red Hat VirtIO GPU 3D controller", OK |
| SSH-only removal, 120 s after the start with no agent, at 845a624 | PASS: "no guest agent 120 s after the start: trying … over SSH" then "removed the 3D driver; …" 3 s later; the config records the removal. At c58d199 this found a bug: PowerShell's progress CLIXML on stderr ends without a line break, so the exit marker was read as "exit code unknown"; 845a624 fixes the wrapper and parser and turns progress output off |
| Off-path ending in a suspend and a resume, at c58d199 | PASS: `set --3d off` marks removal and turns Basic display on → start → agent removes viogpu3d → suspend (Basic display stays on) → resume, desktop at 800×600 and the agent reconnects → stop: "the 3D driver was removed; Basic display is off from the next start" → start on "Red Hat VirtIO GPU DOD controller", OK, 1920×1080 |
| Uninstall script under Windows PowerShell 5.1 with `$ErrorActionPreference = 'Stop'` | PASS: PowerShell 5.1.26100.9457, exit 0, `Get-WindowsDriver` finds no viogpu3d afterwards (through the agent at c58d199, over SSH at 845a624) |
| DXMT log in the VM's folder, at 845a624 | PASS: Edge WebGL in the user session reports ANGLE on the VirtIO GPU 3D controller (Direct3D11) right after the in-app install, with no restart; every `virgl_render_server` process holds `<bundle>/_dxmt.log` open, and there is no `_dxmt.log` in `/` (the app's working directory) or `~` |

## Agent exec and file copy (2026-12-01)

Host: MacBook Pro M1 Max, macOS 27.2.1. Guests made through MCP `create_vm` on this branch, agents
0.4.0 reinstalled from 7c7cb6a, each VM run by a `vitrinectl run` of the same build. Every check went
through `vitrinectl mcp` (`exec`, `push_file`, `pull_file`).

| Check | Debian 13 (VZ) | Windows 11 Arm 26300.9457 zh-TW (QEMU, virtio-serial) | macOS 27.2 (VZ) |
|---|---|---|---|
| `exec` answers `via agent` with exit code, separate stdout/stderr | PASS | PASS | PASS |
| `timeout` stops the command and its children (3 s) | PASS | PASS | PASS |
| A background child doesn't hold the result | PASS (1.0 s) | PASS (1.1 s, `start /b`) | PASS (1.0 s) |
| Push/pull a file with a CJK name and spaces, an empty file, a folder with an empty subfolder | PASS | PASS | PASS |
| 100 MB push / pull | PASS (1.0 s / 1.2 s) | PASS (0.8 s / 0.9 s) | PASS (0.3 s / 0.4 s) |
| Pushing a folder again merges into it | PASS | PASS | PASS |
| Folder with a link to `/usr/bin/python3`: copied, link left out and listed | PASS | PASS | PASS |
| Missing guest path: the agent's error, no SSH retry | PASS | PASS | PASS |
| No `.vitrine-partial-*` left in the guest | PASS | PASS | PASS |
| Agent stopped: `exec` goes over SSH | PASS | — | — |
| Quoted program plus quoted argument (`"…\cmd.exe" /c "echo quoted ok"`) | N/A | PASS | N/A |
| Runs elevated as the logged-on user | N/A | PASS (`ax-win\vitrine`, High Mandatory Level) | N/A |
| Without Full Disk Access, `ls ~/Desktop` | N/A | N/A | known: times out, result carries the Full Disk Access hint |
| Without Full Disk Access, push to / pull from `~/Desktop` | N/A | N/A | PASS (the agent itself isn't stopped by the prompt) |

`swift test` at 7c7cb6a: 540 tests, 0 failures. `go vet` and `go test` (Linux agent) pass, as does
`GOOS=windows go vet`.

Not tested in this round: Full Disk Access granted (it is switched on by hand in the guest's System
Settings); Coherence on during a 100 MB copy; a Windows agent started with `--tcp` (covered by tests
only: it never sets `RemoteOps`); an owner too old for these operations (covered by tests only).

## 0.3.0 round (2026-11-13)

Host: MacBook Pro M1 Max, macOS 27.2, QEMU 11.1.3. Imports were run on VMs written by the other
tools themselves (public Vagrant boxes, vendor OVAs, the `utmapp/vm-downloads` images), never on
hand-made bundles. Each row was tested on its pull request's branch before it was merged.

| Check | Commit | Result |
|---|---|---|
| `swift test` | 6092148 | 480 tests, 0 failures |
| `go test` (Linux agent, Go 1.26) | 6092148 | 8 packages ok |
| Import Debian 12 arm64 written by Parallels (`.pvm`) and by VMware Fusion (17-extent VMDK) | #31 | PASS: disks identical per `qemu-img compare`, booted on Virtualization.framework, SSH up |
| Import Ubuntu 24.04 amd64 OVA as Canonical publishes it, and a 10.9 GB OVA with a 9.5 GiB data disk | #31 | PASS: digests verified, disks identical, both boot (Ubuntu emulated on QEMU) |
| VirtualBox arm64 OVF; BIOS-only, snapshot, saved-state and encrypted VMs | #31 | Dry-run only: the OVF plans cleanly, the others are refused with the reason |
| Import from the app: review sheet, progress, cancel | #32 | PASS: the plan's warnings are shown (checked in zh-Hant), a cancelled import leaves no partial VM |
| Import VMs written by UTM (Arch Linux, Debian 11.5 Xfce; QEMU aarch64) | #33 | PASS: both boot; before the fix the Arch VM did not start and the Debian import failed |
| Imported Windows 11 Arm (VirtualBox and VMware boxes): basic display | #34 | PASS: both reach the desktop at 800×600 on `ramfb`; suspend and resume checked on the VirtualBox one |
| Imported Windows 11 Arm: driver disc, `install.cmd`, network | #36 | PASS on both guests: NetKVM binds, 10.0.2.15, HTTPS out. On the VirtualBox guest also: suspend/resume with the disc, then eject and Basic display off boots on virtio-gpu at 2560×1600 |
| Close the window of an Arm QEMU guest with sound | #35 | PASS: suspends, and reopening resumes where it was (it shut down before) |

Not tested in this round: x86_64 Windows guests (no sample); `install.cmd` asking for elevation (both
Windows samples run with UAC off); VMs from UTM's Apple backend; an `.ova` exported by VirtualBox or ovftool; the fixes in #24–#30 beyond their
unit tests and the checks recorded in their pull requests.

## 0.2.1 round (2026-11-04)

Host: MacBook Pro M1 Max, macOS 27.2.

| Check | Commit | Result |
|---|---|---|
| `swift test` | 67b2a17 | 316 tests, 3 skipped, 0 failures |
| `go test` (Linux agent, Go 1.26) | 67b2a17 | 8 packages ok |
| QEMU display reconnect: aarch64 guest in `vitrinectl run --gui`, the client's VNC socket shut down from lldb | #21 (7f0edf1) | PASS: failure noted in `qemu.log`, new connection to `vnc.sock`, text typed afterwards shown in the window |
| Quit with a failing suspend (folder put at `state.vzvmsave`), Debian 13 VM in the app | #22 (67b2a17) | PASS: "Couldn't suspend" alert with the reason; Keep Vitrine Open leaves the VM running; Shut Down and Quit shuts the guest down cleanly (~70 s), then quits |
| Oversized BLE advertisement, console log on a full disk | #19, #20 | Unit tests only (oversized fields, `RLIMIT_FSIZE`-failed log writes) |

## 0.2.0 round (2026-11-04)

Host: MacBook Pro M1 Max, macOS 27.2. Guests from the 2026-10-21 installs.

| Check | Commit | Result |
|---|---|---|
| `swift test` | main + #9, #11, #12, #15, #16 merged locally (0ad068b) | 306 tests, 3 skipped, 0 failures |
| `go test` (Linux agent, Go 1.26) | same | 8 packages ok |
| Seamless mode, Debian 13 Xfce, 16 windows: stacking (`CGWindowListCopyWindowInfo` layers) | #9 (d4c8c0a) | PASS: every window, dialogs included, at the normal level; dialogs behind a guest window stay hidden; another Mac app's window covers guest windows; menus and tooltips above their app |
| Seamless mode: 600-character window title, display resized every 120 ms, 14 apps' icons with an empty icon cache | #16 (d4c8c0a) | PASS: title cut to 1023 bytes, agent stays connected; one repaint per resize burst, picture intact; 12 icons served, none dropped (2 are SVG and the guest lacks `rsvg-convert`) |
| Bridge helper, real admin install (release build, ad-hoc) | main + #11 (f39df8f) | PASS: installed copy root-owned and identical to the bundled one, daemon serving en0 and en7; Debian 13 on `bridged:en0` got a LAN DHCP address, reached the internet and answered ping from the Mac |

## Automated suites (2026-10-21)

| Suite | Commit | Result |
|---|---|---|
| `swift test` | cec3c8b, 1d1dfe0; 872efa2; faa3e9e; 12ddf9a | 259 / ~262 tests, 0 failures; 269 tests, 0 failures; 270 tests, 0 failures; 271 tests, 0 failures |
| `go test` (guest agents) | cec3c8b; 12ddf9a | 7 packages ok (needs `-ldflags=-linkmode=external` on macOS 27); `protocol` ok after adding message 0x36 |
| `build-app.sh`, `build-cli.sh`, lifecycle-integrity (14 tests) | cec3c8b | PASS |
| signing-test, release build | 5308f69 | PASS |
| smoke-linux, smoke-qemu-x86, smoke-qemu-arm | 5308f69 | PASS |
| 9p shares (3/3), Secure Boot (3 screenshots), automation | 5308f69 | PASS |
| MCP end-to-end (10 checks, Debian guest) | ba4dd13 | PASS |
| MCP create e2e (`mcp-create-e2e.py`, 14 checks: input rejection, create_vm → running → exec, password not in `ps`, clone_vm, snapshots) | 872efa2; 7ae2c7f | PASS with headless Debian 13 (running and answering `exec` 23 s after create_vm, image cached) and Windows 11 Arm (cached ISO; unattended Setup done and `exec` answering as `mcp-win\vitrine` after 565 s). macOS 27.0.1 from the cached IPSW: PASS, running after 313 s and `exec` answering `Darwin arm64` as `vitrine` after 350 s |
| MCP Unicode typing (`mcp-unicode-e2e.py`: keyboard refuses non-US text, ASCII stays on the keyboard, `auto` switches to the agent, file bytes read back over SSH) | faa3e9e; 12ddf9a | PASS on Debian 13 Xfce (VZ, xfce4-terminal) and Windows 11 Arm (QEMU, Windows PowerShell console) with `héllo wörld ñ ß 字漢かな 한글 😀👍🏽 €`, byte for byte. macOS 27.0.1 (VZ, Terminal), agent never granted Accessibility: PASS byte for byte, the text pasted through the guest clipboard |
| QEMU network e2e: NAT forward, NAT internet, host-only forward and isolation | 1d1dfe0 | PASS; NAT DNS warns (see [known issues](#known-issues)) |

## Fresh installs and feature columns (2026-10-21)

Each guest was installed from scratch with the one-click path, then checked with scripts that print
one PASS/FAIL line per feature; status-bar items were read through the accessibility tree.

| | Debian 13 Xfce | Windows 11 Arm | macOS 27.0.1 |
|---|---|---|---|
| Backend | Virtualization.framework | QEMU + HVF | Virtualization.framework |
| Commit | ec9be81 / ba4dd13 | ba4dd13 (install), 1d1dfe0 (features) | 6befaa1 |
| Install | PASS | PASS, 17.5 min unattended (first try ended in the UEFI shell, see known issues) | PASS, 6.5 min restore + 1 min to agent |
| Agent connects | PASS | PASS | PASS |
| Clock offset | 0 s | −1 s | 0 s (guest stays on PDT, see known issues) |
| NAT internet / DNS | PASS / PASS | known (first fetch failed, retest 200) / PASS | PASS (first fetch after boot timed out, 3/3 retries 200) / PASS |
| Clipboard Mac ↔ guest | PASS both ways | PASS both ways | PASS both ways |
| Shared folder | PASS (virtiofs, read+write) | PASS (SMB `Z:`, read+write) | PASS (virtiofs automount, added live) |
| Drop file on window | PASS | PASS | PASS |
| USB disk image attach/detach | PASS | PASS (32 MB USB disk, gone on detach) | PASS (external disk, volume mounts, gone on detach) |
| TCP / UDP port forward | PASS / PASS | PASS / PASS | PASS / PASS |
| Suspend / resume (same boot, processes kept) | PASS | PASS | PASS |
| Snapshot restore | PASS | PASS | PASS |
| Host-only, named network, bridged, no network | PASS | — | — |
| Mac camera | PASS (~29 fps) | PASS (*Vitrine Camera*, NV12/YUY2 720p/480p) — see known issues | N/A: needs a team-signed agent; the app explains why and offers *Install Camera Support* |
| Bluetooth LE (experimental) | PASS (178 reports, 13 devices) | N/A (Linux only) | N/A (Linux only) |
| Status bar (OS, IP, CPU, memory, disk, toggles) | PASS | PASS | PASS |
| MCP server | PASS | — | — |
| Browser installed in the guest, web page loads | PASS (Firefox ESR 153.5 from Debian's archive) | PASS (Edge 155, built in) | PASS (Firefox 158.0.1 downloaded from Mozilla; its first-run terms dialog left open) |

Windows 11 x64 (QEMU TCG) was not reinstalled in this round: no x64 ISO was cached and the emulated
setup takes about two hours. Its last results: unattended install in 1 h 53 min on 2026-10-18
([benchmarks.md](benchmarks.md)), and on 2026-10-19 a separate run (on a copy of an
installed guest) covered agent reinstall, file drop, read-write and read-only shares, exact Unicode
text input, memory and disk snapshot restore and clone isolation. That run found Notepad dropping
Unicode input in new documents while Spell check is on.

## Display: frame rate and key-to-pixel latency (2026-10-21)

`scripts/bench/display-probe.py` with `display-probe.html` full screen in the guest's browser,
measured on the Mac through Vitrine's own display path (one clock, no guest timestamps).

| Guest | Browser | Delivered fps (guest rAF) | Key → pixel median / p95 | Missed |
|---|---|---|---|---|
| Debian 13 (VZ) | Firefox ESR `--kiosk` | 28.1 (56) | 49.2 ms / 78.2 ms; rerun 47.6 / 63.3 | 0 / 40 |
| Windows 11 Arm (QEMU) | Edge kiosk | 18.6 (53) | 118.4 ms / 170.4 ms | 0 / 40 |
| macOS 27 (VZ) | Safari full screen | 25.3 (44) | 44.5 ms / 102.7 ms | 0 / 40 |

An earlier run on 2026-10-19 (lighter host load) measured about 28.9 fps for macOS and
20.4 fps for Windows 11 Arm, and a Windows key-to-frame median of 63.4 ms (p95 77.9 ms).

![Debian display probe](verification/debian-display-probe.jpg)
![Windows 11 Arm display probe](verification/windows-arm-display-probe.jpg)
![macOS display probe](verification/macos-display-probe.jpg)

## Performance (2026-10-21)

Guest against the Mac, same 7-Zip 26.04 build, measured one after the other (the guest suspended
while the Mac ran). Full method and the older runs: [benchmarks.md](benchmarks.md).

| | Debian 13 (VZ, ba4dd13) | Windows 11 Arm (QEMU, 1d1dfe0) | macOS 27 (VZ, 6befaa1) |
|---|---|---|---|
| 7-Zip 1 thread (MIPS) | 4 689 (84% of Mac) | 5 481 (~99%) | 5 062 (91%) |
| 7-Zip 4 threads (MIPS) | 20 945 (97%) | 24 707 (~114%) | 23 755 (110%) |
| Disk | fio: seq write 4.00 GB/s, read 7.28 GB/s, 4K QD32 read 206 k IOPS | seq write 5.9 GB/s, read 6.4 GB/s, 4K read 39.6 k IOPS | — |

Mac on the same day: 5 559 / 21 600 MIPS. Figures above 100% come from the guest being
measured at a different moment of the host's load; treat everything within ±15% as "native speed".

## Known issues

- **Fedora 45 desktops made with Vitrine 0.6.1 or earlier sometimes start with a black wallpaper**, and its icons and menu don't react (see "Fixes after
  0.6.1"). Over SSH or `vitrinectl exec`, `pkill glycin-jxl` brings it back. To prevent it, choose a wallpaper in Desktop
  Settings that isn't JPEG XL.
- **Windows `exec` output outside the console code page.** `echo 中文` prints `?? ??` on a guest whose code page is 437:
  `cmd` itself writes the question marks. On one with 950 it is readable since agent 0.7.1 (2026-12-24).
- **Windows 11 ISOs that aren't en-US stop at Setup's language page.** The answer file names
  `en-US`; two clicks on Next continue the unattended install (fix on `fix/windows-iso-locale`).
- **Windows camera: agent hung once.** Right after the first camera install on win11-c the agent
  stopped answering 10 s after frames started; the stuck process could not be killed and the VM had
  to restart. Not reproduced in three later tries (idle 35 s, MediaCapture photo, camera on at boot).
  The guest agent log also showed an earlier "Insufficient system resources" virtio-serial read error.
- **QEMU NAT DNS on IPv6-first Macs.** Windows asks slirp's 10.0.2.3 first and only falls back to
  fec0::3 after a timeout, so some lookups fail on the first try ([networking.md](networking.md)).
- **Windows 11 Arm install, first try ended in the UEFI shell** with an empty partitioned disk: the
  likely cause is the Return taps that start the install disc landing on Setup's Cancel (not proven;
  the second try succeeded with the same build). 1d1dfe0 taps Down instead; a blank VM reached Setup
  17% in 90 s with it.
- **`vitrinectl create --password` is visible in `ps`** while the command runs. Use
  `--password-stdin` (what the MCP server's `create_vm` uses), the app, or a single-user Mac.
- **macOS guests kept Pacific time** after a one-click install. Since 6b67401 setup finalization sets
  the Mac's zone; `vitrinectl agent finalize mcp-mac` moved that guest from US/Pacific to Asia/Taipei.
- **macOS guest camera** needs the agent signed by a team ([signing.md](signing.md)); ad-hoc builds
  show the explanation instead.
- **macOS 27 guests asked whether VitrineAgent may "control this Mac and access your data"** at
  every login. Since 12ddf9a the agent asks only when the user does (the *Allow…* bar in the VM
  window, 3daba1f); after reinstalling it and restarting the VM no prompt appeared (only macOS's
  informational "App Background Activity" notice). Asked from the bar in `mcp-mac`, the person at
  the VM allowed it: the agent restarted by itself with Accessibility, then with Screen Recording,
  and the bar went away. macOS 27 lists the two separately: Accessibility as *Device Control and
  Data Access*, Screen Recording under *Screen & System Audio Recording*, and shows the Screen
  Recording prompt only once per app, so asking again showed nothing; since 88e70fc the agent
  opens that list instead (built, not yet run in a guest: reinstalling the ad-hoc signed agent
  would drop the grants just made).
- **Dock items** were checked in the earlier GUI pass, not in this round (the accessibility tooling
  used here cannot reach the Dock).

## Screenshots

Web page in a browser in each guest (VM window, with Vitrine's status bar):

![Firefox ESR in Debian 13](verification/debian-firefox.jpg)
![Edge in Windows 11 Arm](verification/windows-arm-edge.jpg)
![Firefox in macOS 27](verification/macos-firefox.jpg)

Windows 11 Arm install:

![Windows 11 Arm Setup started by the one-click install](verification/windows-arm-setup.jpg)
![First try before 1d1dfe0: UEFI shell after Setup was cancelled](verification/windows-arm-setup-uefi-shell.jpg)
