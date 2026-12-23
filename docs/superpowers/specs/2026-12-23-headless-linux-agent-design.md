# The Linux agent without a desktop

**Why:** the Linux agent ended when there was no X display. Servers couldn't report their address (VZ host-only and
named networks hide it from the Mac), and commands and file copies worked only over SSH.

## Decided

- The agent also runs without a desktop, from the guest's start, as the VM's account and never as root. It then
  reports the address and the CPU, memory and disk use, keeps the clock, runs commands and copies files. It offers
  no seamless windows, clipboard or input, and the host tells the two apart by the missing "coherence".
- With a desktop it is the full agent as before. Logging in replaces one by the other, logging out does the reverse.
- The way to the host stays the same (vsock or virtio-serial); no network port.
- New Linux VMs get it with the agent; in others the agent has to be installed again.

## Approaches

1. **One service that falls back (chosen).** The same user service starts with the account's user manager
   (`loginctl enable-linger`). Without a display it runs headless; the autostart entry restarts it at login, now with
   the desktop. When the X server goes away the full agent ends in the same way.
2. Two services with `Conflicts=`: more states to get wrong, and Xfce never stops the graphical target.
3. A system service as root: every command from the host would need to change the user, and a bug would cost more.

## Details

- `--headless-fallback` turns it on; without it the agent fails as before when there is no display.
- The port has room for one agent. Only the account that installed it (`/etc/vitrine-agent.uid`) runs it without a
  desktop. When another account is logged in to a desktop, the headless agent leaves the
  port to theirs. It reads that from logind's state in `/run/systemd`.
- `/dev/virtio-ports/org.vitrine.agent.0` belongs to the VM's account; `uaccess` alone covers only whoever is
  logged in at the screen.
- Commands started through the headless agent end when the desktop replaces it (once per start, some seconds in).

## Steps

1. Go: packages `system` (OS name, clock) and `headless` (backend, when to hand over), the X server's end, the service
   and `install.sh`. Unit tests.
2. Mac: seamless mode says that it needs a desktop; texts and docs.
3. Fedora and Ubuntu, with and without a desktop, VZ and QEMU: address on a host-only network, exec, copy, login,
   logout, restart.
