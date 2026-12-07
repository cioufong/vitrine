package remote

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// ResolveGuestPath turns a path from the host into an absolute guest path:
// "~" and "~/…" are the user's home, other relative paths are relative to it.
func ResolveGuestPath(p, home string) (string, error) {
	if p == "" {
		return "", errors.New("empty guest path")
	}
	switch {
	case p == "~":
		p = home
	case strings.HasPrefix(p, "~/") || strings.HasPrefix(p, `~\`):
		p = filepath.Join(home, p[2:])
	case !filepath.IsAbs(p):
		p = filepath.Join(home, p)
	}
	return filepath.Clean(p), nil
}

// Destination is where an item called name lands when sent to resolved: inside
// it when it is an existing folder, else resolved itself (its parent must exist).
func Destination(resolved, name string) (string, error) {
	if name == "" || name == "." || name == ".." || strings.ContainsAny(name, `/\`) {
		return "", fmt.Errorf("bad file name %q", name)
	}
	if fi, err := os.Stat(resolved); err == nil && fi.IsDir() {
		return filepath.Join(resolved, name), nil
	}
	parent := filepath.Dir(resolved)
	if fi, err := os.Stat(parent); err != nil || !fi.IsDir() {
		return "", fmt.Errorf("%s: no such folder", parent)
	}
	return resolved, nil
}
