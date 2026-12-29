# Keeping a VM in another folder or on an external disk

Approved by the owner on 2026-12-29.

**Why:** all VMs live in one folder on the startup disk. A few of them fill it, and the only way out today
is to move every VM at once with `VITRINE_HOME`, which the app started from the Finder doesn't see.

## Approaches
- **Move single VMs and leave a pointer in the library (chosen).** Where the VM was, a small folder of the same name stays,
  with a file that says where the VM is. The name stays taken for every check there is, an older Vitrine included,
  and a VM whose disk isn't connected can still be shown.
- A list of moved VMs in one file: every check of a name would have to look there too, two processes could take the same
  name, and a damaged file would lose all entries at once.
- One setting for the whole library: all VMs move together, and without the disk there are none.
- Symbolic links: a link can't say which disk it wants, and a disk with the same name would be taken for it.
- Several library folders, everything in them is shown: whatever is put on that disk would become a VM on this Mac,
  with the access its settings ask for.

## What it does
- **Move To…** in a VM's menu, and `vitrinectl move <name> --to <folder>`; `--to library` brings it back. The VM must be shut
  down (not suspended), complete, and without an unfinished snapshot restore or disposable run. The name stays. Refused when
  its settings name a file inside the package by its full path.
- The size is shown first. On another disk every snapshot takes its full size. 5 GB stay free on the startup disk, 500 MB on others.
- The original goes to the Trash of its disk: a faulty disk can report data as written that isn't, and then the original is the
  only good copy. It takes up its space until the Trash is emptied, and the user is told so.
- **The disk isn't connected:** the VM stays in Control Center, dimmed, with "Connect the disk “T7”"; any command says the
  same. When the disk is back the VM works again, also when macOS mounts it under another path.
- **The disk is there but the VM isn't:** says so. The VM can be removed from the library; nothing on the disk is touched.
- **The disk is pulled out while the VM runs:** like pulling the disk out of a running computer. Vitrine turns the VM off, says why,
  and writes nothing where the disk was.
- **Deleting** works on the VM where it is, then removes the pointer.

## The move
The pointer is `<name>.vitrinevm/location.json`: the VM's id, the volume's UUID and name, the path on the volume.

1. Lock the VM, and keep it locked to the end. Make a hidden folder at the destination, named after a new UUID, and lock it too.
   A note in the library names both (`.vitrine-move-<UUID>.json`: VM id, from, to), on the disk before anything is copied.
2. Copy. On the same disk these are clones, so it is immediate and takes no space. To another disk the data is hashed while it
   is read, empty parts stay empty, `run.lock` stays behind. Then write everything out (`F_FULLFSYNC`), read the copy back past the
   Mac's cache and compare the hashes.
3. Give the copy its name, and write the folder out. Existing things are never replaced.
4. **The one moment that counts:** the pointer, made ready under a hidden name, and the original change places in the library
   (`renamex_np` with `RENAME_SWAP`, one atomic step). Before it the original is the VM, after it the copy.
5. The original goes to the Trash, and the note is removed.

Moving back is the same, with the package that comes back swapped for the pointer.

**After a crash or a cancel** the next start of the app, or the next move, reads the note. It removes only what the note names, and only
while the other side is connected, has the same VM id and is complete. Otherwise it leaves both and says where they are.
Nothing is ever removed for its name alone: a hidden folder may be another Mac's move going on.

## Which disks
APFS, connected to this Mac. Refused, with the reason: ExFAT and FAT (no sparse files, so a 64 GB disk takes 64 GB), network folders (locks
aren't reliable, so two Macs could start the same VM), folders that iCloud Drive syncs, read-only disks, and places inside a VM or
the library. When two connected disks have the same UUID (one is a copy of the other) the VM isn't started until one is gone.
The user is told when a disk isn't encrypted or ignores ownership, as external ones usually do: others can then read the VM and the guest's password.

## AI agents
They use such a VM by its name, as any other. They can't move VMs. Three things must not give them more:
- A VM's package is protected from the file tools wherever it is, also when the user allowed the folder around it
  (`mcp allow /Volumes/T7`), and also while it is missing, so that nobody can put another one in its place.
- So are Vitrine's hidden folders: moves, deletions, the clones of an export.
- A pointer is followed only when the package there has the id it names.

## What else has to follow
- Sockets, locks, windows and Dock items go by the VM's path today. They need one spelling of it, and to notice when it changes.
- Nothing may create a VM's folder while writing into it (settings, snapshots).
- Things that look at all VMs (used networks, addresses, VPN keys, restoring a backup beside its original) must count VMs that aren't
  connected: the pointer keeps the id, and a copy of the settings they need.
- Backup clones go next to the VM; the free space that must stay is that of its disk.
- Cloning a moved VM copies it in full onto the startup disk: say so first, with the size.
- The app watches for disks that come and go.

## Non-goals
Creating a VM directly on another disk (create, then move; it can come later), adding a VM somebody else made (use a backup),
snapshots that share data on another disk, network storage, one VM shared by two Macs.

## Steps, each with a review
1. The pointer, everything that finds VMs through it, disks that aren't connected, and the protection from agents.
2. The move and what follows a crash. Tested by killing it at every step.
3. `vitrinectl move`, the app (menu, progress, dimmed VMs), in all languages.
4. Whole test with disk images as external disks: there and back for each kind of guest, unplugged while stopped and running, a second
   disk with the same name, a copy of the disk, a disk that fills up.
