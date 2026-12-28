#!/bin/sh
# Installs vitrine-agent as a systemd user service for every user's desktop. For the
# account that runs this it also starts with the guest, before or without a desktop.
# Run as that account (uses sudo for system paths), or as root through sudo.
#
#   ./packaging/install.sh [path/to/vitrine-agent]
set -eu

here=$(cd "$(dirname "$0")" && pwd)
bin=${1:-"$here/../bin/vitrine-agent"}
if [ ! -x "$bin" ]; then
	echo "vitrine-agent binary not found at $bin (build it first, see README.md)" >&2
	exit 1
fi

if [ "$(id -u)" -eq 0 ]; then sudo=""; account=${SUDO_USER:-}; else sudo="sudo"; account=$(id -un); fi
[ "$account" != root ] || account=""
folder=.config/systemd/user/default.target.wants
as_account() { if [ "$(id -u)" -eq 0 ]; then sudo -u "$account" "$@"; else "$@"; fi; }

$sudo install -D -m 0755 "$bin" /usr/local/bin/vitrine-agent
$sudo install -D -m 0644 "$here/vitrine-agent.service" /etc/systemd/user/vitrine-agent.service
# Desktops that never reach graphical-session.target (XFCE, MATE, LXQt...)
# start the service from XDG autostart instead.
$sudo install -D -m 0644 "$here/vitrine-agent-autostart.desktop" /etc/xdg/autostart/vitrine-agent.desktop
# QEMU backend: allow the session user, and the account without a session, to open the virtio-serial port.
$sudo install -D -m 0644 "$here/70-vitrine-agent.rules" /etc/udev/rules.d/70-vitrine-agent.rules
if [ -n "$account" ]; then
	uid=$(id -u "$account")
	$sudo sed -i "s/TAG+=\"uaccess\"/&, OWNER=\"$uid\"/" /etc/udev/rules.d/70-vitrine-agent.rules
	# Only this account's agent may run without a desktop: the way to the host has room for one.
	old=$(cat /etc/vitrine-agent.uid 2>/dev/null || true)
	if [ -n "$old" ] && [ "$old" != "$uid" ]; then
		old_home=$(getent passwd "$old" | cut -d: -f6)
		[ -z "$old_home" ] || $sudo rm -f "$old_home/$folder/vitrine-agent.service"
	fi
	echo "$uid" | $sudo tee /etc/vitrine-agent.uid >/dev/null
	$sudo chmod 0644 /etc/vitrine-agent.uid
fi
if command -v udevadm >/dev/null 2>&1; then
	$sudo udevadm control --reload-rules || true
	$sudo udevadm trigger --subsystem-match=virtio-ports || true
	$sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=0627 || true
fi

# Enable for all users (works from root, unlike `systemctl --user enable`).
$sudo systemctl --global enable vitrine-agent.service

# For the account: start with the guest, and stay when it logs out.
if [ -n "$account" ]; then
	home=$(getent passwd "$account" | cut -d: -f6)
	as_account mkdir -p "$home/$folder"
	as_account ln -sf /etc/systemd/user/vitrine-agent.service "$home/$folder/"
	$sudo loginctl enable-linger "$account" || echo "the agent starts only when $account logs in" >&2
fi

if [ "$(id -u)" -ne 0 ] && systemctl --user daemon-reload 2>/dev/null; then
	# A desktop's own login has set the right display already.
	if [ -n "${DISPLAY:-}" ] && ! systemctl --user show-environment | grep -q '^DISPLAY='; then
		systemctl --user import-environment DISPLAY XAUTHORITY 2>/dev/null || systemctl --user import-environment DISPLAY
	fi
	systemctl --user restart vitrine-agent.service
	echo "vitrine-agent started; logs: journalctl --user -u vitrine-agent -f"
elif [ -n "$account" ]; then
	echo "vitrine-agent installed; it starts with the guest's next start, or at the next graphical login."
else
	echo "vitrine-agent installed; it starts at the next graphical login."
fi
