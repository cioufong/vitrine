# 3D acceleration for Linux and Windows guests

Date: 2026-12-02 · Status: draft for approval · Branch: `feat/3d-accel`

## Intent

Linux and Windows guests only get a 2D display today: Virtualization.framework gives Linux 2D
virtio-gpu, and Windows on QEMU runs the 2D viogpudo driver. Anything that draws with the GPU (games,
video editing previews and effects, CAD, browsers' WebGL) falls back to software rendering and is
unusable. The roadmap carries both items ("Linux 3D acceleration", "Windows 3D acceleration"). Leo
wants general-purpose GPU acceleration ("玩遊戲、剪影片等比較泛用的功能"), built by extending QEMU
with a self-built stack, and chose to ship Linux and Windows together (approach B below).

A throwaway spike on 2026-12-02 (M1 Max, macOS 27.2) proved the stack. The full report is
`~/project/vitrine-3d-spike/spike-report.md`; the numbers that matter:

| Guest | Path | Accelerated | Software |
|---|---|---|---|
| Debian 13 | OpenGL 4.1, `gl=core` (macOS CGL) | glmark2 subset 369 | 9 |
| Debian 13 | OpenGL ES 3.0, `gl=es` (ANGLE → Metal) | 240 | 9 |
| Debian 13 | Vulkan 1.3 (Venus → MoltenVK) | vkmark 1359 | 448 |
| Windows 11 Arm | D3D11 (viogpu3d → Neptune → DXMT → Metal), fill-rate test | 33 FPS | WARP ~1 FPS |

Windows D3D12 is unavailable (DXMT is D3D11 only), Windows Vulkan enumerates the GPU but rendering
was not verified, and the Windows guest had two stability incidents (one `dwm.exe` crash that
recovered, one SSH refusal after a heavy run, cause unknown).

## Goals

- A per-VM **3D acceleration** switch for Linux and Windows guests on Apple silicon (aarch64).
- Linux guests with it on get OpenGL (4.1 core) and Vulkan 1.3 from the host GPU.
- Windows 11 Arm guests with it on get Direct3D 11 (and Vulkan, best effort) from the host GPU;
  the UI labels Windows 3D **experimental**.
- The display stays zero-copy: the guest's frames reach the window as an IOSurface, no CPU copy.
- Everything the Vitrine window does today on a QEMU guest keeps working with 3D on: showing the
  screen, keyboard and mouse, resizing with the window, thumbnails, MCP screenshots, the agent.

## Non-goals

- Direct3D 12 (needs Apple's D3DMetal: x86-only, Rosetta, not redistributable).
- x86_64 guests (emulated, no HVF; 3D would not be usable at TCG speed).
- macOS guests (they already have Metal through Virtualization.framework).
- Hardware video encode/decode (VideoToolbox) inside the guest.
- 3D on the Virtualization.framework backend (`VZCustomVirtioDevice` can't host virtio-gpu yet;
  see `docs/linux-gpu-roadmap.md` Path 3).
- Multiple guest monitors.

## Anti-goals

- VMs with the switch off must not change at all: same backend, same QEMU (Homebrew or bundled),
  same VNC display path. All new code paths are gated on the switch.
- The app download must not grow by the size of the 3D stack (~1 GB unstripped).
- Windows 3D instability must not reach the Linux path or VMs without 3D.

## Approaches considered

- **A. Linux first, Windows later** (my earlier recommendation): ship the better-tested half first
  and debug the display client on the easier guest. Costs Windows users a second wait.
- **B. Linux and Windows together** — **chosen by Leo.** One release, both guests. Costs a longer
  first milestone and more parallel debugging; Windows stays marked experimental.
- **C. Windows only**: smallest change (Windows already runs on QEMU) but ships the least stable,
  least capable half and leaves the best results unused.

Other paths in `docs/linux-gpu-roadmap.md` (libkrun Venus: no scanout; VZ-native: blocked; upstream
QEMU GL on macOS: not viable) stay rejected.

## Design

### 1. The 3D runtime (built by us, downloaded on demand)

The stack is the UTM fork set: `utmapp/qemu` 10.0.x-utm, `utmapp/virglrenderer` (Venus + Neptune,
with its `virgl_render_server`), libepoxy, ANGLE (Metal), MoltenVK, DXMT, plus QEMU's own
dependencies and edk2 firmware (the build ships `share/qemu/edk2-aarch64-code.fd`).

- `scripts/build-3d-runtime.sh` drives UTM's `build_dependencies.sh` at **pinned commits** for every
  fork, then trims what Vitrine doesn't use (spice-gtk, GStreamer, other QEMU targets, headers,
  static libraries), fixes install names and rpaths (the spike hit `virgl_render_server` loading
  `@rpath/vulkan.1.framework` with no `LC_RPATH`), signs every Mach-O, and gives
  `qemu-system-aarch64` the `com.apple.security.hypervisor` entitlement. 3D VMs keep using the
  firmware and swtpm they use today (Homebrew's `edk2-aarch64-code.fd`, whose 64 MiB variable store
  existing VMs have, and Homebrew's swtpm), as the spike did; the runtime's own edk2 is not used. It produces one archive
  plus a manifest (version, SHA-256, the exact source commits).
- The archive is published as a release asset. Vitrine downloads it the first time a VM's 3D switch
  is turned on, with a progress bar, into `~/Library/Application Support/Vitrine/Runtime3D/<version>/`,
  checks its SHA-256 against a value compiled into the app, and never bundles it in Vitrine.app.
  (My call, following the roadmap rule that large optional pieces are downloaded on demand.)
- `QEMUEnvironment` gains a 3D variant that points at that directory (`VITRINE_QEMU3D_PREFIX`
  overrides it for development). The Homebrew lookup is unchanged for VMs without 3D.
- Licences: QEMU (GPL-2.0) and DXMT (LGPL) run only inside the runtime's QEMU process; Vitrine
  never links them. The release that hosts the archive links the exact source of every component,
  and `THIRD_PARTY_NOTICES` lists them.

### 2. Launching a 3D VM

`QEMUArguments.build` takes a new branch when the VM's 3D switch is on (aarch64 only):

- `-accel hvf,ipa-granule-size=0x1000` (Venus needs it; 4K-page guest kernels work).
- `-device virtio-gpu-gl-pci,id=gpu0,xres=<width>,yres=<height>,hostmem=<H>,blob=true,venus=true` and, for Windows,
  `neptune=true`. `xres`/`yres` are the configured resolution (the guest's starting mode; it follows the
  window only with spice-vdagent). The spike used `hostmem=8G`; the builder picks `H` (see Left to the builder).
- `-spice unix=on,addr=<bundle runtime dir>/spice.sock,disable-ticketing=on,image-compression=off,agent-mouse=off,gl=<mode>`
  and `-display none`; **no `-vnc`** (the UTM QEMU has no VNC or egl-headless). `agent-mouse=off` keeps
  the pointer on the USB tablet (the tested path) when the guest runs spice-vdagent.
- `gl=core` for Linux (OpenGL 4.1, the faster path), `gl=es` for Windows (the tested path).
- Environment: `ANGLE_DEFAULT_PLATFORM=metal`, `VK_DRIVER_FILES` pointing at the runtime's MoltenVK
  ICD JSON, `DYLD_FRAMEWORK_PATH`/`DYLD_FALLBACK_LIBRARY_PATH` only if the rpath fixes don't make
  them unnecessary, and for Windows `NPT_BACKEND=dxmt` with `NPT_D3D11_LIBRARY_PATH`,
  `NPT_D3D12_LIBRARY_PATH` and `NPT_DXGI_LIBRARY_PATH` all set to `dxmt-native` (as UTM's
  `UTMQemuSystem.m` does). The working directory is the runtime's `Frameworks` directory unless the
  build fixes QEMU's relative `dlopen` of `EGL.framework`.
- Everything else (disks, network, agent virtio-serial port, TPM, USB, serial, QMP) is unchanged.
  The runtime's QEMU has no `ppi` property on `tpm-tis-device`; the 3D branch omits it.

### 3. Display: a Swift SPICE client

`RFBClient` (VNC) can't serve GL scanouts. A new `SPICEClient` in `VitrineQEMU` implements the
minimum of SPICE needed, in Swift with no spice-gtk (LGPL):

- **Link** on the main, display and inputs channels over the unix socket: `REDQ` link message with
  the mini-header capability, the server's RSA key, the empty password encrypted with RSA-OAEP/SHA-1
  (Security framework), session id from the main channel's `INIT`.
- **Display:** advertise `SPICE_DISPLAY_CAP_GL_SCANOUT`. On `GL_SCANOUT_UNIX` (320) read the fd
  passed with `SCM_RIGHTS` after the `@` byte, read the 4-byte IOSurface ID from that pipe and
  `IOSurfaceLookup` it. On `GL_DRAW` (321) signal a new frame and **always** reply
  `GL_DRAW_DONE` (104), or the guest stalls. Answer `SET_ACK`/`PING`.
- **Input:** keyboard scancodes and absolute pointer through the inputs channel (the existing
  `XTScancodes` table applies).
- **Resize:** send the window size to the guest through the main channel's monitors config.
- **One connection per QEMU lifetime**, owned by `QEMUMachine` like `rfb` is today. A SPICE server
  serves one client: a second connection takes over. Everything that today opens its own display
  connection or reads the screen through QMP goes through the process that owns the VM instead:
  `QEMUMachine.setDisplaySize` (used by the app, `vitrinectl` and on entering and leaving Coherence)
  and `screendump`-based screenshots and pointer sizing in `vitrinectl`/MCP
  (`Sources/vitrinectl/VMAutomation.swift`), which returns a black image in GL mode. For 3D VMs these
  read the owner's IOSurface and send resizes through its SPICE client, over the existing control
  socket (`VMControlServer`).
- **Reconnects** (found and confirmed on 2026-12-02, `ui/spice-display.c`
  `spice_iosurface_create_fd`): QEMU writes the IOSurface ID into a new pipe once per scanout and
  keeps the write end open; spice-server re-sends that same cached pipe to a new client, so a
  client that reconnects gets a pipe whose ID was already read and blocks. The client therefore
  keeps the last ID it read; on reconnect, if the pipe has no data and no `POLLHUP`, it reuses that
  ID; on `POLLHUP` the surface is stale and it waits for the next scanout. It never blocks on the
  pipe.

`QEMUDisplayView`, thumbnails and MCP screenshots stop depending on `RFBClient` directly: both
clients conform to one protocol (current IOSurface, size, frame and resize callbacks, pointer, key,
resize request), so the view code is shared.

### 4. Configuration and UI

- `VMConfig.DisplayConfig.acceleration3D: Bool`, default `false`, decoded as `false` when missing.
- `VMConfig.validate` rejects it unless: guest is Linux or Windows, architecture is aarch64,
  backend is QEMU, and (Windows) the VM is installed (no install media attached).
- **Linux VMs:** the switch is offered for Linux VMs on the QEMU backend: new ones (created with
  `--backend qemu` or the QEMU choice in the app) and existing ones already on QEMU. For a Linux VM on
  Virtualization.framework the switch is shown disabled with a one-line reason ("3D needs the QEMU
  backend; create the VM on QEMU"). Converting an existing VZ VM to QEMU is **not** in this work: it
  means converting ASIF disks to raw (a full copy), rebuilding the firmware variable store (boot may
  depend on a fallback bootloader), moving shared folders from virtiofs to 9p and deciding whether to
  convert back when 3D is turned off; it is a separate roadmap item. (My call; Leo can reverse it.)
- Checked on 2026-12-02 so it isn't reopened: Apple's own GPU paravirtualization can't replace this.
  Virtualization.framework refuses Mac graphics devices on non-macOS platforms, QEMU's `apple-gfx-pci`
  fails to start on macOS 27.2, the device can only be created through a private API, and guests
  would need a Metal-level driver and AIR compiler of their own
  (`~/project/vitrine-3d-spike/pvg-findings.md`).
- **Windows installs** run as today on the regular QEMU with ramfb and VNC; 3D can be turned on
  once setup has finished.
- Configuration ▸ Graphics gets the switch; for Windows it says "Experimental" and that D3D12 games
  won't run. Turning it on downloads the runtime if missing.
- `vitrinectl` gets the same setting (`--3d on|off` on the config command).

### 5. Guest side

- **Linux:** needs a kernel with `virtio_gpu` and Mesa with the virgl and Venus drivers (Mesa ≥ 24.2,
  kernel ≥ 5.16); Debian 13 has both. No Vitrine guest changes.
- **Windows:** needs the viogpu3d driver (`utmapp/viogpu-wddm`, Microsoft-signed; v0.6 tested). Vitrine
  downloads a pinned release (SHA-256 checked) and installs it with
  `pnputil /add-driver viogpu3d.inf /install`, then asks to restart the guest. It runs the command
  through the agent's command execution from `feat/agent-exec` (PR #40), so **this work depends on
  #40 being merged first**; it falls back to SSH as #40's tools do. When neither is available
  (imported VM, no agent, no credentials) Vitrine adds viogpu3d to the driver disc
  (`WindowsDriverDisc`) and tells the user to run `install.cmd`.
- **Order and turning 3D off (to verify first, on a real guest, before building the rest):** the
  driver is installed after the first boot on the 3D device, while viogpudo still drives it; the
  spike did not check that this boot shows a usable display. viogpu3d binds the same PCI ID as
  viogpudo, so after 3D is turned off it may bind the plain `virtio-gpu-pci` device and show
  nothing. The first Windows task checks both cases. If either fails, the fix is: install the
  driver from the 2D path's last boot instead, and/or on turning 3D off start the VM with
  `basicFramebuffer` (ramfb) and remove viogpu3d through the agent (`pnputil /delete-driver`).

### 6. Suspend and snapshots

The GL GPU device registers a migration blocker ("virgl is not yet migratable",
`hw/display/virtio-gpu-base.c`). Vitrine's suspend already asks QEMU for `blocked-reasons` and
treats a blocked suspend as unavailable, so 3D VMs simply can't be suspended: closing the window
uses the "shut down" or "keep running" path, and the close-action setting says why. Disk snapshots
of a stopped VM are unaffected.

## Testing

- Unit tests: argument building for each guest/mode (and that VMs with 3D off produce exactly
  today's arguments), config validation and decoding, the SPICE link/message parsing against a fake
  server, including the reconnect-with-consumed-pipe case.
- `scripts/smoke-3d.sh` (needs the runtime and test disks): boots a Linux guest and checks
  `glxinfo`/`vulkaninfo` report the host GPU and glmark2 beats software; boots a Windows guest and
  checks the D3D11 renderer string through the WebGL test page used in the spike.
- Manual: resize, reconnect after closing and reopening the window, thumbnails, MCP screenshot,
  keyboard layouts, a long Windows run to watch for the stability incidents.

## Left to the builder

- `hostmem` size (8 GiB tested; maybe tied to guest RAM).
- Whether SPICE monitors config reaches virtio-gpu without a vdagent in the guest; if not, resize
  through `spice-vdagent` on Linux and the Vitrine agent's closest-mode on Windows.
- Whether `gl=core` also works for Windows (Neptune was only tested with `gl=es`).
- Exactly which UTM build products the runtime archive can drop.
- Where the runtime archive is hosted (GitHub release of this repo is the default).
