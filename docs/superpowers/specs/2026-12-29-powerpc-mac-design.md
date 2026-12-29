# PowerPC Mac VMs (step 2 of old Mac systems, #39)

Approved by the owner on 2026-12-29, to be built after the review of this document, whose findings are worked in.

**Why:** old Mac software (PowerPC and Classic apps) doesn't run on today's Macs. The goal of #39 is such apps in windows of
their own. This step makes the VM itself: create it, install from the user's own disc, use it in an ordinary VM window.
Seamless windows (step 3) and the menu bar (step 4) build on it.

## Approaches
- **A guest type of its own on the QEMU backend (chosen).** `guestOS: oldMac`, `architecture: ppc`. An older Vitrine can't read such a VM
  and doesn't start it wrongly. The compiler finds the `switch`es, not the hundred or so comparisons: each one is looked at (step 1).
- `guestOS: macOS` with `architecture: ppc`: some fifty places take "macOS" to mean Virtualization.framework, an agent, a restore
  image and Metal. Each one missed would be a bug.
- `guestOS: linux` with another machine: the least code, but it brings UEFI, 9p shares, the agent and wrong texts with it.

## What was measured (QEMU 11.2, Apple silicon, 2026-12-29)
The tests used Darwin 8.0.1, the core of Mac OS X 10.4 without its desktop, and Debian for PowerPC.
- `mac99` takes one processor and at most 2 GB of memory.
- With `-nodefaults` it has no USB. A `pci-ohci` controller of our own with 8 ports takes the keyboard, tablet and sound device.
- **Suspend works.** 512 MB saved in 0.7 s, and the guest carried on where it was, keyboard included.
- **QEMU's shutdown request does nothing.** `system_powerdown` was ignored, and so was the keyboard's power key in Darwin's text console.
  Shutting down inside the guest ends QEMU as it should (5 s).
- Starting from the disc once (`-boot order=c,once=d`) works, and a restart then goes to the disk. `order=cd` does not fall back from
  an empty disk to the disc: it stops at the firmware's prompt.
- Discs can be ejected and changed while the VM runs (QMP; that the guest notices was not checked).
- Mac OS X reads the clock as UTC, so it gets `base=utc`. Mac OS 9 keeps local time, so it should get `base=localtime` (not tested).

**Not tested, since it needs a real Mac OS disc:** installing and running Mac OS 9 or Mac OS X with a desktop, the pointer there, sound.

## What it does
- **Installation Assistant:** a tile "Old Mac (PowerPC)" with a disc image. The user picks **Mac OS 9** or **Mac OS X for PowerPC
  (10.4 and 10.5)**. The page says that Vitrine doesn't supply the system, that the disc must be a retail one (discs that came with
  a Mac usually only install on that model), and that it is emulated. No account step: the system's own installer asks.
- **Command line:** `vitrinectl create-oldmac <name> --iso PATH --system os9|osx [--memory] [--disk]`.
- **Defaults:** one processor, not changeable. Mac OS 9: 512 MB memory, 10 GB disk. Mac OS X: 1 GB, 40 GB. Memory 128 MB to 2 GB
  (Mac OS 9 to 1 GB), disk at most 120 GB (older systems can't address more on IDE). 1024×768, resolution set in the guest.
- **Discs:** `.iso`, `.cdr`, `.toast` with plain 2048-byte sectors. Refused with the reason: raw CD copies (`.bin/.cue`, 2352-byte
  sectors), and `.dmg`, with the `hdiutil` command that converts it. The system is on one disc or on several, so **Change Disc…** and **Eject Disc** are in the VM's menu
  while it runs, and `vitrinectl disc <name> --insert PATH | --eject`.
  `installMedia` is the disc in the drive, by its path. Changing or ejecting it while the VM runs is saved, so a suspended VM resumes with the same
  disc; while suspended it can't be changed. **If the file is gone the drive is empty**, and the VM starts all the same.
  "Eject Installer" and `set --eject` do the same as Eject Disc.
- **Starting:** from the disc while the disk has no Apple partition map (`ER` in block 0, `PM` in block 1; `DiskImage.isBlank` looks for a PC's),
  after that from the disk. An installation broken off after partitioning therefore ends at the firmware's prompt. **Start from Disc** in the VM's menu
  (`vitrinectl run --from-disc`) does it once more, for a second attempt or for the disc's tools.
- **Window:** the ordinary VM window. ⌘Q, ⌘W and ⌘H go to the guest while its window is in front, as on today's macOS VMs.
- **Network:** NAT by default, the other modes as for any QEMU guest. The page says that these systems get no security updates.
- **Kept from the rest of Vitrine:** suspend, snapshots, backups, moving, cloning, disposable runs, isolation, screenshots and input for AI agents.

## Shutting down
Today "Shut Down" asks the guest, waits 30 seconds and then turns the VM off. An old Mac never answers, so that would always pull the plug
and could damage its disk.
- **Shut Down** never turns an old Mac off. It shows: "Choose Shut Down in the Special menu (Mac OS 9)" or "in the Apple menu (Mac OS X)".
  The VM stops by itself when the guest is done. **Force Stop** stays, with its warning.
- **Restart** says the same about Restart in that menu: Vitrine's own is a shutdown and a start.
- **Closing the window** suspends, as by default today. Where it would shut down (the close action, its question, a writable USB drive that
  blocks the suspend), the message comes and the window stays.
- **Disposable runs** are turned off at once, on closing as on quitting: their changes are discarded anyway.
- **Quitting** suspends. Where that fails it asks at once, without the minutes of waiting for a shutdown that won't come.
- `vitrinectl stop` and AI agents get an error that says the same, at once: it is answered before the request is carried out. `--force` works as before.
- **Ctrl-C and SIGTERM** on `vitrinectl run` suspend; a disposable run is turned off.
- `VMConfig.canRequestShutdown` says it, and `VirtualMachineController.stop` itself never forces such a VM off, so a forgotten caller does no harm.
- Backing up, moving and changing hardware need a VM that is off, not suspended. Their messages say to resume it and shut down inside the guest.
- With a real disc it is tested whether the power key brings up Mac OS' own "Shut down?" dialog. If so, Shut Down presses it.

## What it doesn't have
Refused by `validate()` with a reason, and not shown in Configuration: more than one processor, 3D, Secure Boot, Rosetta, nested
virtualization, the microphone, growing the disk, shared folders, clipboard, seamless mode, a guest account, time sync, automatic resizing.
There is no agent, so nothing offers to install one, waits for one, or says that one is missing.
Files get in on a disc image (Change Disc) or over the network.

## Parts
- `VMConfig`: `GuestOS.oldMac`, `Architecture.ppc`, `oldMacSystem: os9 | osx`. The minimum memory depends on the guest type.
  An unknown guest type or architecture in a config says that it may come from a newer Vitrine, as network modes do.
- `QEMUArguments+OldMac.swift`: a function of its own, since almost nothing is shared with the UEFI machines. `mac99,via=pmu,usb=off`, TCG,
  `VGA` with `-g`, OHCI with keyboard and tablet, the disk on `ide.0`, the disc drive (always there, so a disc can be inserted) on `ide.1`,
  `sungem`, the clock as above, and the sockets, serial port and escaping of `QEMUArguments`. Raw formats are always given, never probed.
- `QEMUEnvironment`: `qemu-system-ppc` is checked when it is needed, with "run `brew upgrade qemu`" if it is missing. No variable store is made.
- The USB bus's name comes from one place (`ohci.0` here, `xhci.0` elsewhere), for disk images plugged in later too. USB devices of the Mac are
  refused for now.
- `QEMUDisplayView` gets a switch that passes ⌘Q, ⌘W and ⌘H on.
- `OldMacCreator`: checks the disc, makes the raw disk, copies nothing from the disc.
- The importers don't offer it. UTM's PowerPC VMs are refused as before.

## Sound and the pointer: decided with a real disc
- **Pointer:** the tablet reports positions, which worked in Debian. If Mac OS 9 or X doesn't take it, that system gets a USB mouse, and
  the window captures the pointer (click to enter, Control-Option to leave). Not built before that is known.
- **Sound:** QEMU has no sound chip that these Macs had. Off until step 3, where USB sound is tried, suspend included; where it doesn't work, sound is off and the setting is hidden.

## Non-goals
Seamless mode, menu bar, agent, shared folders, 68k Macs, Intel Mac OS X, Mac OS 8 and Mac OS X before 10.4 (they may work, but aren't offered),
`.dmg` discs, USB devices of the Mac, reading a real disc drive, downloading systems, unattended installation, 3D.

## Steps, each with a review
1. The type and every comparison of guest types, the QEMU command line, `create-oldmac`, starting and discs. Tested with unit tests and by installing Darwin from its disc.
2. Shutting down, and everything in the app: assistant, menus, Configuration, texts in four languages, README.
3. With real discs: Mac OS X 10.4 first, then Mac OS 9. Install, restart, pointer, sound, network, suspend, change of discs.
   **It isn't released before this step passed.** A system that doesn't pass isn't offered.
