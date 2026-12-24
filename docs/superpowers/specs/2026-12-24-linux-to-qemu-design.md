# Moving a Linux VM from Virtualization.framework to QEMU

**Why:** 3D acceleration needs the QEMU backend. A Linux VM made on Virtualization.framework (VZ, the default) couldn't
get it without being installed again.

## Decided

- `vitrinectl convert NAME`, and a button next to the 3D switch in Configuration ▸ Hardware ▸ Graphics. The same VM is
  changed, not a copy: name, MAC address, notes, snapshots and settings stay.
- A snapshot is taken first ("Before moving to QEMU"). Going back to it makes the VM a VZ one again: settings, disks and
  UEFI variables are all part of a snapshot. There is no separate way back that keeps later changes.
- Only for a VM that is shut down. A saved state belongs to the hardware it was saved with.
- 3D isn't turned on by it; that stays the switch's job, with its download.

## Approaches

1. **Change the VM in place behind a snapshot (chosen).** Nothing new to understand, and the snapshot costs almost no space
   (except for sparse images, below).
2. Convert a clone: two VMs with one identity, or a new identity that the guest and its network then see.
3. Only change `backend`: starts for some systems, and leaves others without their disk or network (below).

## What has to stay the same for the guest

Tried with Ubuntu 26.04: the disk became `nvme0n1` instead of `vda`, and the network adapter `enp0s5` instead of `enp0s1`.
Ubuntu's cloud image takes that, others don't: installers write the adapter's name into the network settings, and
Fedora's initramfs only has the drivers of the machine it was made on, so an NVMe disk isn't found at all.

- New setting `virtualizationHardware` (set by the conversion only): on QEMU, disks use the interface in their settings
  (virtio-blk) instead of NVMe always, and the adapter is in PCI slot 1, as on VZ. QEMU VMs made as such stay as they are.
- Both firmwares are EDK2 and keep variables in the same format. The boot entries that name a partition by its ID are
  copied into a new store, in their order. Debian, for one, has no loader at the fallback path and needs its entry.
- ASIF disks: QEMU can't read them. The image is attached read-only and unmounted, and copied to a raw one that leaves out
  zeros (`diskutil image create from` writes all of them: 17 GB for a disk with 5 GB in it). It takes the place, and the
  name, of the old one: VZ recognizes either by content, so being cut short between the disk and the settings does no harm.
  A clone is attached instead of the image itself: one that stays attached after a crash would keep VZ from starting the VM.
  Ctrl-C and quitting the app (after a question) stop the copying and clean up. After a crash the next use of the VM removes the
  unfinished files; the snapshot stays, and the clone stays attached until it is ejected or the Mac restarts.
  An ASIF disk outside the VM's folder, also through a symlink, isn't replaced; the move is refused.
  The snapshot keeps the old image, so this needs the space again until the snapshot is deleted. Refused without that space.
- Direct kernel boot: `console=hvc0` becomes `console=ttyAMA0`. A kernel QEMU's firmware can't start (compressed, not an EFI
  program) is refused.

## What changes, and is said

- Rosetta and nested virtualization are turned off: QEMU has neither.
- Shared folders are mounted one by one with 9p instead of all at `/mnt/vitrine`.
- With NAT the VM has no address the Mac can reach; forwarded ports and `vitrinectl exec` work.
- With NAT the VM reaches services that only listen on the Mac's 127.0.0.1, at 10.0.2.2.

An installer that was never ejected comes after the disk in the boot order, as the VM was starting from its disk.

The order is snapshot, disks, UEFI variables, settings; the settings decide. If a step fails, the snapshot is removed and
the VM is still a VZ one.
