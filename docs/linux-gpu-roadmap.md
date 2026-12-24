# Linux guest 3D acceleration — roadmap (phase 2)

Status 2026-12: **shipped (Path 1).** Linux guests on the QEMU backend get virgl OpenGL and Venus Vulkan
through the downloaded 3D runtime and a Swift SPICE GL client. Windows 3D has shipped too
(Experimental): Windows 11 Arm on the QEMU backend, D3D11 through DXMT (no D3D12), with the 3D driver
(utmapp viogpu3d 0.6) installed by Install 3D Driver or `vitrinectl drivers <vm> --3d` and removed
automatically when 3D is turned off; the guest display follows the window with the Vitrine agent 0.5 or
later (the closest mode the driver offers). Linux was verified on a Debian 13 guest by
`scripts/smoke-3d.sh`; see [verification.md](verification.md) for both. An existing
Virtualization.framework Linux VM moves to QEMU with `vitrinectl convert`
([design](superpowers/specs/2026-12-24-linux-to-qemu-design.md)). Still open: suspend/resume of 3D VMs (virgl isn't migratable),
D3D12, and video encode/decode. Virtualization.framework itself still gives Linux guests 2D virtio-gpu
only. Every working macOS-host 3D path depends on unmerged forks; pin exact commits.

## Path 1 — accelerated desktop (GL): UTM-fork QEMU as a child process

**2026-12: this is the shipped implementation** — see the design,
[`superpowers/specs/2026-12-02-3d-acceleration-design.md`](superpowers/specs/2026-12-02-3d-acceleration-design.md).
The runtime (QEMU, virglrenderer, libepoxy, ANGLE, MoltenVK, DXMT) is built and packaged by
`scripts/build-3d-runtime.sh` at the commits in `scripts/3d-runtime.lock`, checked by
`scripts/tests/3d-runtime-check.sh`, and downloaded on demand. virglrenderer and QEMU carry Vitrine
patches on top of their locked sources (`scripts/patches/virglrenderer/` and `scripts/patches/qemu/`,
shipped in the archive under `share/patches/`): without EGL (`gl=core`) virglrenderer imports
Venus/Neptune shared-memory blobs as shadowed textures instead of failing, and QEMU shows such a blob
when the guest page-flips to it (a fullscreen Vulkan window) through that texture, refreshed at each
flip. The notes below are the original research.

- Stack: `utmapp/qemu` (utm-edition, 10.0.x, GPL — separate process only), virglrenderer `macos-next` (MIT),
  libepoxy `macos-venus` (MIT), ANGLE Metal backend (BSD-3), MoltenVK (Apache-2.0) or KosmicKrisp (MIT).
- Display hand-off: QEMU renders through ANGLE into an IOSurface-backed pbuffer and sends its IOSurfaceID
  through SPICE `GL_SCANOUT_UNIX`. Vitrine would implement a minimal Swift SPICE display-channel client
  (GL_SCANOUT_UNIX → `IOSurfaceLookup` → `MTLTexture`, GL_DRAW → blit, GL_DRAW_DONE), avoiding LGPL spice-gtk.
- Command line sketch:
  `qemu-system-aarch64 -M virt -accel hvf,ipa-granule-size=0x1000 -cpu host -m 8G
   -device virtio-gpu-gl-pci,hostmem=8G,blob=true,venus=true -spice unix=on,addr=vm.sock,disable-ticketing=on,gl=es`
- Guest: `CONFIG_DRM_VIRTIO_GPU`, Mesa virgl for the compositor; Venus (Mesa ≥ 24.2, kernel ≥ 5.16) for apps.
- Quick prototype: `brew tap milesbuckton/qemu-virgl` + `-display cocoa,gl=es` (window lives in QEMU).

## Path 2 — Vulkan compute (all permissive): libkrun

**Tried 2026-10-17 with krunkit 1.1.1 (Homebrew tap slp/krunkit):** a Debian 13 disk booted under
`krunkit --device virtio-gpu,...` exposes *Virtio-GPU Venus (Apple M1 Max)* — Vulkan 1.2, 70+
extensions — to the guest, **but only with a 16K-page kernel** (`linux-image-arm64-16k`); with 4K pages
libkrun can't map the host-visible blob memory (`Error adding memory map`, guest gets
`VK_ERROR_OUT_OF_HOST_MEMORY`). There is no scanout (KMS disabled, no `VK_KHR_swapchain`), so it serves
compute/offscreen work only; vkmark and desktops need the display API (libkrun ≥ 1.15
`krun_set_display_backend` callbacks). The 16K kernel boots fine under VZ too.

- `krun_create_ctx → krun_set_vm_config → krun_set_firmware(EFI) → krun_add_disk2 →
  krun_set_gpu_options2(VENUS|NO_VIRGL) → krun_start_enter` in a helper process.
- Display later via `krun_set_display_backend` (CPU frames) as fxgl/steamac does (needs patches).

## Path 3 — VZ-native (watch)
`VZCustomVirtioDevice` (macOS 27) could host a virtio-gpu device inside VZ, but today lacks a config-write
callback and any scanout object. Revisit each macOS release.

## Not viable
Upstream QEMU cocoa/dbus/spice GL on macOS, gfxstream/rutabaga, crosvm, DRM native context.
