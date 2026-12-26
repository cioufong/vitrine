package jobs

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"time"
)

const (
	// stopGrace is how long a stopped command has to end by itself.
	stopGrace = 5 * time.Second
	// killGrace is how long one that was killed has to be gone.
	killGrace = 2 * time.Second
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
	told, cancel := signal.NotifyContext(context.Background(), endSignals...)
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
	var out io.Writer
	if job.Terminal {
		p, err := newPartWriter(folder)
		if err != nil {
			return failed("could not start the command: %v", err)
		}
		defer p.close()
		out = p
	} else {
		f, err := os.OpenFile(filepath.Join(folder, outputFile), os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
		if err != nil {
			return failed("could not start the command: %v", err)
		}
		out = &cappedFile{f: f, left: MaxOutput, marker: filepath.Join(folder, cutFile)}
	}
	cmd, err := startCommand(job, folder)
	if err != nil {
		return failed("could not start the command: %v", err)
	}
	defer cmd.close()
	read := make(chan struct{})
	go func() {
		cmd.copyOutput(out)
		close(read)
	}()
	// What the command left in the background may keep the pipe open.
	drain := func() {
		select {
		case <-read:
		case <-time.After(pipeGrace):
		}
	}
	done := make(chan endRecord, 1)
	go func() { done <- cmd.wait() }()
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
		case end := <-done:
			drain()
			return end
		}
		if why == "" {
			continue
		}
		// All that it started has the time to end, not only the shell, which often goes first.
		cmd.askToEnd()
		gone, clean := false, false
		for deadline := time.Now().Add(stopGrace); time.Now().Before(deadline); time.Sleep(poll / 5) {
			select {
			case <-done:
				gone = true
			default:
			}
			if clean = gone && !cmd.alive(); clean {
				break
			}
		}
		if !clean { // it would cut off the last of the output
			cmd.kill()
		}
		if !gone {
			select {
			case <-done:
			case <-time.After(killGrace):
				why += "; the command could not be ended, as when it runs as another user"
			}
		}
		drain()
		return failed("%s", why)
	}
}

// command is a job's running command, with all that it started.
type command interface {
	// copyOutput returns once nothing can write any more.
	copyOutput(io.Writer)
	// wait returns when the command itself ends.
	wait() endRecord
	askToEnd()
	kill()
	// alive: something that it started still runs.
	alive() bool
	close()
}
