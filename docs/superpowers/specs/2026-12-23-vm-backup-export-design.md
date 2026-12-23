# VM backup and export

Approved by the owner on 2026-12-23.

**Why:** a VM can't be moved to another Mac or kept safe outside the library today, except by copying its
folder by hand, which can turn a 64 GB sparse disk into 64 GB of real data.

## Approaches
- **One compressed file (chosen).** Easy to move and store, can have a password, uses only macOS's own
  archive library. Every backup is a full one.
- A copy of the package: simplest, but big, and full size on disks without sparse files.
- OVA: opens elsewhere, but not for macOS guests, and it drops the TPM and firmware state.

## What it does
- **Export** a VM that is shut down to `<name>.vitrinebackup`. Vitrine clones the files first, so the VM can
  start again almost at once. Where the files can't be cloned (not APFS) or the library's disk has under 5 GB
  free, it reads them in place and the VM stays locked until they are written. Refused, with the reason: a VM that
  runs, is suspended, was never finished, has an unfinished snapshot restore or disposable run, or needs a
  writable disk or a kernel outside its package or a link inside it (the backup would be incomplete).
- **Contents:** disks and media inside the package, config, firmware variables, TPM, macOS platform files,
  the guest account's password. **Not:** snapshots, saved state, logs, the agent token, SSH host keys, files outside
  the package. The settings go in unchanged, so a backup names the Mac's shared folders and outside files.
- **Password** optional, at least 8 characters. Without one the user is told what anyone can read in the file (the
  disks, the guest password, the names of shared folders and outside files). A forgotten password can't be
  recovered. A password given for a backup that has none is reported, not ignored.
- **Checked:** after writing, the file is read back in full. Only then does it get its name. A failed or
  cancelled export leaves nothing that looks like a backup, and an existing file is never replaced. A killed one
  can leave a hidden `.<name>.partial-<UUID>` file. A later export into that folder removes it, once nobody has written
  to it for an hour and it isn't in use (its date is renewed while it is read back). It can also leave its clones in the library, as `.vitrine-export-<UUID>`. The
  next export, or the next start of the app, removes them unless they are in use (clones that had not been locked yet,
  `.vitrine-new-export-<UUID>`, once they are an hour old).
- **Restore** through the present Import, always as a new VM. If the library still has the original (same
  `id`), or a VM whose settings can't be read and which may be the original, the new one gets a new identity, as a
  clone does; otherwise it keeps its own, so that macOS and
  Windows still see the same computer.
- **A backup may come from someone else.** Restoring one never gives its guest access to this Mac: shared
  folders and every reference to a file outside the package are left out, and the user is told which. So are port
  forwards open to more than this Mac. The microphone, starting with Vitrine, connecting new USB devices
  without asking and the GDB port are turned off. Named and bridged networks are replaced (see the manifest
  below). Port forwards for this Mac only, clipboard sharing and 3D acceleration stay as they were, and all are
  pointed out.
  CPUs and memory are reduced to what the Mac has.
- **Space:** 5 GB always stays free on the disk that holds the library, 500 MB on any other. Checked before and during.
- In the app (Export… in the VM's menu; Import…, or the file opened in the Finder) and in `vitrinectl`, which takes
  a password only from the terminal or `--password-stdin`. AI agents can't export or restore: the file holds passwords.

## Non-goals
Scheduled or incremental backups, cloud upload, exporting snapshots, other formats.

## The file (version 1)
Apple Archive, LZFSE, 1 MB blocks. With a password: Apple Encrypted Archive, profile 5
(HKDF-SHA256, AES-CTR, HMAC, scrypt). macOS refuses passwords under 20 bytes, so the archive's password is
the lowercase hex SHA-256 of `vitrine-backup-1\n` + the user's password (NFC, UTF-8).

Entries, all with `TYP` = `F`:
1. `PAT` `manifest.json`, `DAT`: version, created, Vitrine version, VM name, guest, architecture, backend,
   installed OS, and per file: path, size, data bytes, and `virtualSize`, the size of the disk in an ASIF image (always there for one; an export stops when macOS can't read it). Sizes
   over 64 TB are refused, and a disk larger than described too: the review shows how large the disks can grow. For a VM on a named network also `networkGivesInternet`:
   whether that network leads to the internet, left out when that isn't known. A restore gives such a VM the
   shared network (NAT) only when it is true, and no network otherwise. A bridged VM gets the shared network.
2. Per piece of data, at most 4 MiB: `PAT` `files/<path>`, `OFF`, `DAT`. Holes and 64 KiB blocks of zeros are left out.
3. `PAT` `end`, `DAT`: the number of pieces and a SHA-256 over the manifest and every piece's path, offset,
   length and data. Numbers are 64 bits, little-endian; the manifest and each path have their length in front. **Without a password macOS doesn't notice a flipped bit, so this check is needed.**

Tried on 2026-12-23 with a 64 GB sparse disk holding 961 MB: export 1.8 s, with a password 2.2 s, reading back
0.2 s, restore 0.5-0.7 s, 224 MB file; the restored disk was identical and took the same 1,012 MB. A wrong
password, a cut file and (encrypted) a flipped bit were all refused. Measured with real guests:
[docs/verification.md](../../verification.md). Without a password, a flipped bit that LZFSE itself ignores can go
unnoticed; what is restored is the same then.
