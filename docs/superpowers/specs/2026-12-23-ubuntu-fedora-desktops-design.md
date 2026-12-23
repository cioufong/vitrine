# One-click Ubuntu and Fedora desktops

## Why

Only Debian 13 can be installed without an installer. Ubuntu and Fedora are what most people look for first, and today they need an ISO and a manual setup.

## What

"Create New" offers Ubuntu 26.04 LTS and Fedora 45 next to Debian 13. The user gives a name and a password; Vitrine downloads the publisher's cloud image, checks it, and the first boot creates the account and installs an Xfce desktop that logs in by itself. `vitrinectl create-linux --distro ubuntu-26.04|fedora-45` and the MCP tool `create_vm` do the same.

## Approaches

- **Cloud image + cloud-init, Xfce** (chosen by the user). As with Debian. Xfce still runs on X11 in both, which Vitrine's Linux agent needs for seamless mode, the clipboard and the display size.
- The same with GNOME. Its session is Wayland-only in both distributions, so the agent wouldn't work. Later, with Wayland support in the agent.
- Fedora's ready-made Xfce disk image. No install step, but 3 GB, a first-boot wizard instead of cloud-init, and nothing comparable from Ubuntu.

## How

- **Images**, over HTTPS:
  - `https://cloud-images.ubuntu.com/releases/26.04/release/ubuntu-26.04-server-cloudimg-arm64.img`, with `SHA256SUMS` next to it. The file changes under the same URL, like Debian's.
  - `https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2`, with `Fedora-Cloud-45-1.4-aarch64-CHECKSUM` next to it (lines like `SHA256 (file) = digest`). Fixed file.
- **Checksums**: SHA-256 for these two, SHA-512 for Debian as before; on every use, cached copy included; a wrong file is deleted and never used. The signatures on the lists aren't checked, as with Debian.
- **Format**: both are qcow2 version 3, 64 KiB clusters, zlib. Vitrine converts them to a sparse raw image itself, so QEMU isn't needed. The converter takes only what it knows: no backing file, no encryption, no external data file, no unknown incompatible feature, zlib only. Everything read from the file is checked against its size before use.
- **First boot**: the differences between the distributions (package names and tool, administrator group, display manager and its configuration, SELinux) belong to the distribution's definition, not to conditions spread over the code. Debian's user-data stays byte for byte what it is. (Superseded: new Debian VMs get the text size and power button fixes; existing VMs keep their settings.)
- **Defaults**: 4 GB of memory and a 32 GB disk, as for Debian.
- **Headless** (`--desktop no`) works for both.

## Not in this change

GNOME, KDE, x86_64 images, choosing a version, a newer Fedora without an update of Vitrine.

## Limits to tell users

Fedora supports a release for about 13 months; the entry needs an update of Vitrine for the next one. The first boot downloads the desktop's packages, so it needs a network and takes some minutes.
