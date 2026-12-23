//go:build !windows

package headless

import (
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

// DesktopOfAnother reports whether an account other than uid is logged in to an X11 desktop at the guest's screen.
// That account's agent needs the port to the host, which has room for one. run is logind's state,
// normally /run/systemd; without it nobody is.
func DesktopOfAnother(run string, uid int) bool {
	seat := readState(filepath.Join(run, "seats", "seat0"))
	owner, err := strconv.Atoi(seat["ACTIVE_UID"])
	if err != nil || owner == uid || seat["ACTIVE"] == "" {
		return false
	}
	session := readState(filepath.Join(run, "sessions", filepath.Base(seat["ACTIVE"])))
	// Not the login screen, a text console, or a Wayland desktop, where the full agent can't run.
	return session["CLASS"] == "user" && session["TYPE"] == "x11"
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
