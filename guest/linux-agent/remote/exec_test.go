//go:build !windows

package remote

import (
	"context"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

func run(t *testing.T, command string, timeout int) protocol.ExecResult {
	t.Helper()
	return Exec(context.Background(), protocol.ExecRequest{ID: 1, Command: command, TimeoutSeconds: timeout, MaxOutputBytes: MaxOutputBytes})
}

func TestExecExitCodeAndStreams(t *testing.T) {
	r := run(t, "printf out; printf err >&2; exit 3", 10)
	if r.ExitCode == nil || *r.ExitCode != 3 || string(r.Stdout) != "out" || string(r.Stderr) != "err" || r.TimedOut || r.Error != nil {
		t.Fatalf("got %+v", r)
	}
	if r.ID != 1 {
		t.Errorf("id %d", r.ID)
	}
}

func TestExecRunsInHome(t *testing.T) {
	home, _ := os.UserHomeDir()
	r := run(t, "pwd", 10)
	if got := strings.TrimSpace(string(r.Stdout)); got != home {
		t.Errorf("pwd %q want %q", got, home)
	}
}

func TestExecTimeout(t *testing.T) {
	start := time.Now()
	r := run(t, "sleep 30", 1)
	if !r.TimedOut || r.ExitCode != nil {
		t.Fatalf("got %+v", r)
	}
	if d := time.Since(start); d > 3*time.Second {
		t.Errorf("took %v", d)
	}
}

func TestExecTruncates(t *testing.T) {
	r := run(t, "yes | head -c 300000; yes e | head -c 10 >&2", 10)
	if len(r.Stdout) != MaxOutputBytes || !r.StdoutTruncated || r.StderrTruncated || len(r.Stderr) != 10 {
		t.Fatalf("stdout %d trunc %v stderr %d trunc %v", len(r.Stdout), r.StdoutTruncated, len(r.Stderr), r.StderrTruncated)
	}
	// A smaller cap from the host is honoured; a larger one is clamped.
	r = Exec(context.Background(), protocol.ExecRequest{Command: "printf 123456", TimeoutSeconds: 10, MaxOutputBytes: 4})
	if string(r.Stdout) != "1234" || !r.StdoutTruncated {
		t.Fatalf("got %q %v", r.Stdout, r.StdoutTruncated)
	}
}

func alive(pid int) bool { return syscall.Kill(pid, 0) == nil }

func TestExecKillsProcessTree(t *testing.T) {
	pidFile := filepath.Join(t.TempDir(), "pid")
	r := run(t, "sh -c 'echo $$ > "+pidFile+"; exec sleep 60' & wait", 1)
	if !r.TimedOut {
		t.Fatalf("got %+v", r)
	}
	b, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatal(err)
	}
	pid, _ := strconv.Atoi(strings.TrimSpace(string(b)))
	deadline := time.Now().Add(2 * time.Second)
	for alive(pid) && time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond)
	}
	if alive(pid) {
		t.Errorf("child %d survived the timeout", pid)
	}
}

func TestExecCancel(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(200 * time.Millisecond); cancel() }()
	start := time.Now()
	r := Exec(ctx, protocol.ExecRequest{Command: "sleep 30", TimeoutSeconds: 60, MaxOutputBytes: 100})
	if r.ExitCode != nil || r.Error == nil || r.TimedOut || time.Since(start) > 3*time.Second {
		t.Fatalf("got %+v", r)
	}
}

func TestExecReturnsWhenShellExitsWithBackgroundChild(t *testing.T) {
	start := time.Now()
	r := run(t, "sleep 60 & echo started", 30)
	if d := time.Since(start); d > 3*time.Second {
		t.Fatalf("took %v", d)
	}
	if r.ExitCode == nil || *r.ExitCode != 0 || strings.TrimSpace(string(r.Stdout)) != "started" {
		t.Fatalf("got %+v", r)
	}
}

func TestExecStartFailure(t *testing.T) {
	old := shell
	shell = "/nonexistent/sh"
	defer func() { shell = old }()
	r := run(t, "true", 10)
	if r.Error == nil || r.ExitCode != nil {
		t.Fatalf("got %+v", r)
	}
}

// cmd.exe strips the first and last quote of a /c line with more than two, so
// a quoted program plus a quoted argument only survives inside outer quotes.
func TestWindowsCmdLineKeepsQuotes(t *testing.T) {
	got := windowsCmdLine(`"C:\Program Files\Git\bin\git.exe" -C "C:\my repo" status`)
	want := `cmd.exe /s /c ""C:\Program Files\Git\bin\git.exe" -C "C:\my repo" status"`
	if got != want {
		t.Fatalf("got %s, want %s", got, want)
	}
}
