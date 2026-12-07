# Verification

What was tested on real guests, when, and on which commit. Every cell names the commit the tested
build came from; a cell is only as current as that commit. Host for all of it: MacBook Pro M1 Max
(64 GB, macOS 27.0.1), under heavy unrelated load (load average 240–380, swap nearly full), which
lowers the display and latency numbers below.

Legend: **PASS** works as documented · **N/A** not available for this guest (see note) ·
**known** works with a documented limitation · **—** not tested in this round.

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

- **Windows `exec` output outside the console code page.** `echo 中文` prints `?? ??` on a zh-TW
  guest (code page 437), through the agent and over SSH alike.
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
