//go:build !windows

// Package system has what the agent does in a Unix guest whether or not there is a desktop.
package system

import (
	"bufio"
	"os"
	"strings"

	"golang.org/x/sys/unix"
)

// Description names the guest's system, e.g. "Linux Debian GNU/Linux 13 (trixie) (kernel 6.12.0)".
func Description() string {
	name := "Linux"
	if f, err := os.Open("/etc/os-release"); err == nil {
		defer f.Close()
		s := bufio.NewScanner(f)
		for s.Scan() {
			if v, ok := strings.CutPrefix(s.Text(), "PRETTY_NAME="); ok {
				name = "Linux " + strings.Trim(v, `"'`)
				break
			}
		}
	}
	var u unix.Utsname
	if unix.Uname(&u) == nil {
		name += " (kernel " + unix.ByteSliceToString(u.Release[:]) + ")"
	}
	return name
}
