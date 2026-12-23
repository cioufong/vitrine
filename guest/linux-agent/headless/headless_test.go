//go:build !windows

package headless

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/cioufong/vitrine/guest/linux-agent/agent"
)

var (
	_ agent.Backend     = Backend{}
	_ agent.ClockSetter = Backend{}
)

func TestOffersNothingThatNeedsADesktop(t *testing.T) {
	if caps := (Backend{}).Capabilities(); len(caps) != 0 {
		t.Fatalf("capabilities = %v", caps)
	}
	if _, err := (Backend{}).DisplayInfo(); err == nil {
		t.Fatal("reports a display")
	}
}

func TestDesktopOfAnother(t *testing.T) {
	const seat = "# This is private data. Do not parse.\nIS_VIRTUAL=0\nACTIVE=c2\nACTIVE_UID=1001\nSESSIONS=c2 5\n"
	for _, c := range []struct {
		name, seat, session string
		uid                 int
		want                bool
	}{
		{"another's X11 desktop", seat, "UID=1001\nTYPE=x11\nCLASS=user\n", 1000, true},
		{"our own", seat, "UID=1001\nTYPE=x11\nCLASS=user\n", 1001, false},
		{"the login screen", seat, "UID=1001\nTYPE=x11\nCLASS=greeter\n", 1000, false},
		{"a text console", seat, "UID=1001\nTYPE=tty\nCLASS=user\n", 1000, false},
		{"Wayland", seat, "UID=1001\nTYPE=wayland\nCLASS=user\n", 1000, false},
		{"nobody at the screen", "IS_VIRTUAL=0\n", "", 1000, false},
		{"no logind", "", "", 1000, false},
	} {
		run := t.TempDir()
		write := func(folder, name, text string) {
			if text == "" {
				return
			}
			if err := os.MkdirAll(filepath.Join(run, folder), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(run, folder, name), []byte(text), 0o644); err != nil {
				t.Fatal(err)
			}
		}
		write("seats", "seat0", c.seat)
		write("sessions", "c2", c.session)
		if got := DesktopOfAnother(run, c.uid); got != c.want {
			t.Errorf("%s: %v", c.name, got)
		}
	}
}
