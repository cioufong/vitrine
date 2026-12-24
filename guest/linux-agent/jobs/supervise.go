//go:build !windows

package jobs

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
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
	// endTries is how often, a second apart, writing the end down is tried on a full disk.
	endTries = 600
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

// takeLock makes the folder's lock file, already locked: a reader that finds it
// free knows that its supervisor is gone. It fails when there was one before.
func takeLock(folder string) (*os.File, error) {
	path := filepath.Join(folder, fmt.Sprintf("%s.%d", lockFile, os.Getpid()))
	f, err := os.OpenFile(path, os.O_CREATE|os.O_EXCL|os.O_RDWR, 0o600)
	if err != nil {
		return nil, err
	}
	defer os.Remove(path)
	if err = syscall.Flock(int(f.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err == nil {
		err = os.Link(path, filepath.Join(folder, lockFile))
	}
	if err != nil {
		f.Close()
		return nil, err
	}
	return f, nil
}

// Supervise runs the job in folder to its end; its result is the exit code of
// the supervisor process.
func Supervise(folder string) int {
	lock, err := takeLock(folder)
	if err != nil {
		fmt.Fprintln(os.Stderr, "vitrine-agent: job:", err)
		return 1
	}
	defer lock.Close()
	// Room to write the end down when the command fills the disk.
	reserve := filepath.Join(folder, reserveFile)
	os.WriteFile(reserve, bytes.Repeat([]byte("vitrine\n"), 8<<10), 0o600)
	// As when the guest shuts down: the command must not go on without its supervisor.
	told, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP)
	defer cancel()
	end := runJob(told, folder)
	end.Ended = time.Now().Unix()
	os.Remove(reserve)
	for left := endTries; ; left-- {
		if err = writeJSON(filepath.Join(folder, endFile), end); err == nil {
			return 0
		}
		if told.Err() != nil {
			left = min(left, 3) // don't hold up a shutdown
		}
		if left == 0 {
			fmt.Fprintln(os.Stderr, "vitrine-agent: job:", err)
			return 1
		}
		time.Sleep(time.Second)
	}
}

func runJob(told context.Context, folder string) endRecord {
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
	r, w, err := os.Pipe() // one for both streams, so the order stays
	if err != nil {
		return failed("could not start the command: %v", err)
	}
	cmd := exec.Command("/bin/sh", "-c", job.Command)
	if home, err := os.UserHomeDir(); err == nil {
		cmd.Dir = home
	}
	cmd.Stdout, cmd.Stderr = w, w
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	err = cmd.Start()
	w.Close()
	if err != nil {
		return failed("could not start the command: %v", err)
	}
	read := make(chan struct{})
	go func() {
		io.Copy(&cappedFile{f: f, left: MaxOutput, marker: filepath.Join(folder, cutFile)}, r)
		close(read)
	}()
	// What the command left in the background may keep the pipe open.
	drain := func() {
		select {
		case <-read:
		case <-time.After(pipeGrace):
		}
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	group := -cmd.Process.Pid
	tick := time.NewTicker(poll)
	defer tick.Stop()
	for {
		why := ""
		select {
		case <-tick.C:
			if exists(folder, stopFile) {
				why = "stopped"
			}
		case <-told.Done():
			why = "stopped with its supervisor, as when the guest shuts down"
		case err := <-done:
			drain()
			var exitErr *exec.ExitError
			if err != nil && !errors.As(err, &exitErr) {
				return failed("%v", err)
			}
			if ws, ok := cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
				return failed("the command was killed by signal %d", int(ws.Signal()))
			}
			code := cmd.ProcessState.ExitCode()
			return endRecord{ExitCode: &code}
		}
		if why == "" {
			continue
		}
		// All of the group has the time to end, not only the shell, which often goes first.
		syscall.Kill(group, syscall.SIGTERM)
		shellGone := false
		for deadline := time.Now().Add(stopGrace); time.Now().Before(deadline); time.Sleep(poll / 5) {
			select {
			case <-done:
				shellGone = true
			default:
			}
			if shellGone && errors.Is(syscall.Kill(group, 0), syscall.ESRCH) {
				break
			}
		}
		syscall.Kill(group, syscall.SIGKILL)
		if !shellGone {
			<-done
		}
		drain()
		return failed("%s", why)
	}
}
