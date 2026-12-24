// Package remote runs commands and copies files for the host (MCP exec,
// push_file and pull_file). Callers gate it to trusted transports (vsock and
// virtio-serial): anyone who can send these requests can run code as the
// agent's user.
package remote

import (
	"context"
	"errors"
	"os"
	"os/exec"
	"sync"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

const (
	// MaxOutputBytes is the most of each output stream returned.
	MaxOutputBytes = 256 << 10
	// MaxTimeoutSeconds bounds how long a command may run.
	MaxTimeoutSeconds = 3600
	// pipeGrace is how long output is still read after the shell exits; a
	// background child holding stdout open does not keep the result waiting.
	pipeGrace = time.Second
)

// capWriter keeps the first limit bytes and drops the rest (draining the pipe
// so the command never blocks on a full one).
type capWriter struct {
	mu        sync.Mutex
	buf       []byte
	limit     int
	truncated bool
}

func (w *capWriter) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if room := w.limit - len(w.buf); room < len(p) {
		w.truncated = true
		if room > 0 {
			w.buf = append(w.buf, p[:room]...)
		}
	} else {
		w.buf = append(w.buf, p...)
	}
	return len(p), nil
}

func (w *capWriter) bytes() []byte {
	w.mu.Lock()
	defer w.mu.Unlock()
	return append([]byte{}, w.buf...)
}

// windowsCmdLine is the command line for cmd.exe: /s with outer quotes keeps
// the command's own quotes as written (like Win32-OpenSSH's cmd /c "…").
func windowsCmdLine(c string) string { return `cmd.exe /s /c "` + c + `"` }

func clamp(n, lo, hi int) int { return max(lo, min(n, hi)) }

// Exec runs req.Command in the user's home and reports how it ended. Timeout
// and cancelling ctx kill the command's whole process tree; a non-zero exit is
// a normal result.
func Exec(ctx context.Context, req protocol.ExecRequest) protocol.ExecResult {
	res := protocol.ExecResult{ID: req.ID, Stdout: []byte{}, Stderr: []byte{}}
	timeout := time.Duration(clamp(req.TimeoutSeconds, 1, MaxTimeoutSeconds)) * time.Second
	limit := clamp(req.MaxOutputBytes, 0, MaxOutputBytes)
	tctx, stop := context.WithTimeout(ctx, timeout)
	defer stop()

	cmd := command(req.Command)
	if home, err := os.UserHomeDir(); err == nil {
		cmd.Dir = home
	}
	stdout, stderr := &capWriter{limit: limit}, &capWriter{limit: limit}
	cmd.Stdout, cmd.Stderr = stdout, stderr
	cmd.WaitDelay = pipeGrace
	tree := &processTree{}
	if err := tree.start(cmd); err != nil {
		msg := "could not start the command: " + err.Error()
		res.Error = &msg
		return res
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	var err error
	select {
	case err = <-done:
	case <-tctx.Done():
		tree.kill()
		err = <-done
	}
	tree.close()

	res.Stdout, res.StdoutTruncated = text(stdout.bytes(), stdout.truncated), stdout.truncated
	res.Stderr, res.StderrTruncated = text(stderr.bytes(), stderr.truncated), stderr.truncated
	switch {
	case ctx.Err() != nil:
		msg := "cancelled"
		res.Error = &msg
	case tctx.Err() != nil:
		res.TimedOut = true
	default:
		var exitErr *exec.ExitError
		if err == nil || errors.Is(err, exec.ErrWaitDelay) {
			code := cmd.ProcessState.ExitCode()
			res.ExitCode = &code
		} else if errors.As(err, &exitErr) && exitErr.ExitCode() >= 0 {
			code := exitErr.ExitCode()
			res.ExitCode = &code
		} else {
			msg := err.Error()
			res.Error = &msg
		}
	}
	return res
}
