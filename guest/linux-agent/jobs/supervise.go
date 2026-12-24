//go:build !windows

package jobs

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sync"
	"syscall"
	"time"
)

const (
	// stopGrace is how long a stopped command has to end by itself.
	stopGrace = 5 * time.Second
	// pipeGrace is how long output is still read after the shell exits.
	pipeGrace = time.Second
)

// cappedFile keeps the first limit bytes and drops the rest, so the command
// never blocks on its output.
type cappedFile struct {
	mu     sync.Mutex
	f      *os.File
	left   int64
	marker string // created once something was dropped
	cut    bool
}

func (c *cappedFile) Write(p []byte) (int, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	keep := p[:min(int64(len(p)), c.left)]
	n, err := c.f.Write(keep)
	c.left -= int64(n)
	if err != nil { // a full disk ends the output, not the command
		c.left = 0
	}
	if n < len(p) && !c.cut {
		c.cut = true
		os.WriteFile(c.marker, nil, 0o600)
	}
	return len(p), nil
}

// Supervise runs the job in folder to its end; its result is the exit code of
// the supervisor process.
func Supervise(folder string) int {
	lock, err := os.OpenFile(filepath.Join(folder, lockFile), os.O_CREATE|os.O_RDWR, 0o600)
	if err != nil {
		fmt.Fprintln(os.Stderr, "vitrine-agent: job:", err)
		return 1
	}
	defer lock.Close()
	// Somebody who looks whether the lock is taken holds it for a moment.
	for tries := 0; syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil; tries++ {
		if tries == 100 {
			return 1 // the job has a supervisor
		}
		time.Sleep(20 * time.Millisecond)
	}
	if exists(folder, endFile) {
		return 1
	}
	end := runJob(folder)
	end.Ended = time.Now().Unix()
	if err := writeJSON(filepath.Join(folder, endFile), end); err != nil {
		fmt.Fprintln(os.Stderr, "vitrine-agent: job:", err)
		return 1
	}
	return 0
}

func runJob(folder string) endRecord {
	failed := func(format string, args ...any) endRecord {
		why := fmt.Sprintf(format, args...)
		return endRecord{Reason: &why}
	}
	var job jobRecord
	if err := readJSON(filepath.Join(folder, jobFile), &job); err != nil {
		return failed("could not start the command: %v", err)
	}
	if exists(folder, stopFile) {
		return failed("stopped before it started")
	}
	f, err := os.OpenFile(filepath.Join(folder, outputFile), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return failed("could not start the command: %v", err)
	}
	defer f.Close()
	cmd := exec.Command("/bin/sh", "-c", job.Command)
	if home, err := os.UserHomeDir(); err == nil {
		cmd.Dir = home
	}
	out := &cappedFile{f: f, left: MaxOutput, marker: filepath.Join(folder, cutFile)}
	cmd.Stdout, cmd.Stderr = out, out // one pipe, so the order stays
	cmd.WaitDelay = pipeGrace
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return failed("could not start the command: %v", err)
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	stopped := false
	var kill <-chan time.Time
	tick := time.NewTicker(poll)
	defer tick.Stop()
	for {
		select {
		case <-tick.C:
			if !stopped && exists(folder, stopFile) {
				stopped = true
				syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
				kill = time.After(stopGrace)
			}
		case <-kill:
			syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		case err := <-done:
			if stopped {
				// What ignored the first signal and outlived the shell.
				syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
				return failed("stopped")
			}
			var exitErr *exec.ExitError
			if err != nil && !errors.As(err, &exitErr) && !errors.Is(err, exec.ErrWaitDelay) {
				return failed("%v", err)
			}
			if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				return failed("the command was killed by signal %d", int(ws.Signal()))
			}
			code := cmd.ProcessState.ExitCode()
			return endRecord{ExitCode: &code}
		}
	}
}
