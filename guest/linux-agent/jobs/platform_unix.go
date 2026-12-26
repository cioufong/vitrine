//go:build !windows

package jobs

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
)

var endSignals = []os.Signal{syscall.SIGTERM, syscall.SIGINT, syscall.SIGHUP}

// interruptedBy is what may have ended a job that has no end record.
const interruptedBy = "the guest restarted, or the job's supervisor was killed"

// root is the folder that has a folder per job.
func root() (string, error) {
	if d := os.Getenv("XDG_STATE_HOME"); filepath.IsAbs(d) {
		return filepath.Join(d, "vitrine", "jobs"), nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".local", "state", "vitrine", "jobs"), nil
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

// locked says whether a supervisor holds the folder's lock.
func locked(folder string) bool {
	f, err := os.Open(filepath.Join(folder, lockFile))
	if err != nil {
		return false
	}
	defer f.Close()
	return errors.Is(syscall.Flock(int(f.Fd()), syscall.LOCK_SH|syscall.LOCK_NB), syscall.EWOULDBLOCK)
}

// typeInput writes to the pipe that the terminal's supervisor reads.
func typeInput(ctx context.Context, folder string, input []byte) error {
	deadline := time.Now().Add(inputWait)
	late := func() bool { return ctx.Err() != nil || time.Now().After(deadline) }
	path := filepath.Join(folder, inputFile)
	fd, err := syscall.Open(path, syscall.O_WRONLY|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	for err != nil && locked(folder) && !late() { // it is still coming up
		time.Sleep(poll / 10)
		fd, err = syscall.Open(path, syscall.O_WRONLY|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	}
	if err != nil {
		return errEnded
	}
	defer syscall.Close(fd)
	for len(input) > 0 {
		n, err := syscall.Write(fd, input)
		switch {
		case n > 0:
			input = input[n:]
		case errors.Is(err, syscall.EINTR):
		case errors.Is(err, syscall.EAGAIN) && !late():
			time.Sleep(poll / 10)
		case errors.Is(err, syscall.EAGAIN):
			return fmt.Errorf("the program doesn't read what is typed (%d bytes left)", len(input))
		default:
			return errEnded
		}
	}
	return nil
}

func startCommand(job jobRecord, folder string) (command, error) {
	if job.Terminal {
		return startTerminal(job, folder)
	}
	r, w, err := os.Pipe() // one for both streams, so the order stays
	if err != nil {
		return nil, err
	}
	defer w.Close()
	cmd := exec.Command("/bin/sh", "-c", job.Command)
	if home, err := os.UserHomeDir(); err == nil {
		cmd.Dir = home
	}
	cmd.Stdout, cmd.Stderr = w, w
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		r.Close()
		return nil, err
	}
	return &piped{process{cmd}, r}, nil
}

// process is the shell that runs the command.
type process struct{ cmd *exec.Cmd }

func (p process) wait() endRecord {
	failed := func(why string) endRecord { return endRecord{Reason: &why} }
	var exitErr *exec.ExitError
	if err := p.cmd.Wait(); err != nil && !errors.As(err, &exitErr) {
		return failed(err.Error())
	}
	if ws, ok := p.cmd.ProcessState.Sys().(syscall.WaitStatus); ok && ws.Signaled() {
		return failed(fmt.Sprintf("the command was killed by signal %d", int(ws.Signal())))
	}
	code := p.cmd.ProcessState.ExitCode()
	return endRecord{ExitCode: &code}
}

// piped is a command without a terminal: a process group whose output is a pipe.
type piped struct {
	process
	r *os.File
}

func (p *piped) copyOutput(w io.Writer) { io.Copy(w, p.r) }
func (p *piped) askToEnd()              { syscall.Kill(-p.cmd.Process.Pid, syscall.SIGTERM) }
func (p *piped) kill()                  { syscall.Kill(-p.cmd.Process.Pid, syscall.SIGKILL) }
func (p *piped) alive() bool {
	return !errors.Is(syscall.Kill(-p.cmd.Process.Pid, 0), syscall.ESRCH)
}
func (p *piped) close() {}
