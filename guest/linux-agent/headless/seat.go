//go:build !windows

package headless

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// DesktopOfAnother reports whether an account other than uid is logged in to a desktop at the guest's screen.
// That account's agent needs the port to the host, which has room for one. run is logind's state,
// normally /run/systemd; without it nobody is.
func DesktopOfAnother(run string, uid int) bool {
	seat := readState(filepath.Join(run, "seats", "seat0"))
	owner, err := strconv.Atoi(seat["ACTIVE_UID"])
	if err != nil || owner == uid || seat["ACTIVE"] == "" {
		return false
	}
	session := readState(filepath.Join(run, "sessions", filepath.Base(seat["ACTIVE"])))
	// Not the login screen or a text console. On Wayland that account's agent uses Xwayland.
	return session["CLASS"] == "user" && (session["TYPE"] == "x11" || session["TYPE"] == "wayland")
}

// Allowed reports whether the account uid may run the agent without a desktop. install.sh writes the only one that may
// to path: another account's agent would otherwise take the port when it logs out, and run the host's commands.
func Allowed(path string, uid int) bool {
	data, err := os.ReadFile(path)
	return err == nil && strings.TrimSpace(string(data)) == strconv.Itoa(uid)
}

// readState reads KEY=value lines; empty when there is no such file.
func readState(path string) map[string]string {
	out := map[string]string{}
	data, err := os.ReadFile(path)
	if err != nil {
		return out
	}
	for _, line := range strings.Split(string(data), "\n") {
		if key, value, ok := strings.Cut(line, "="); ok {
			out[key] = strings.Trim(value, `"`)
		}
	}
	return out
}
