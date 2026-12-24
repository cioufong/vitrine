//go:build !windows

package remote

import (
	"os/exec"
	"syscall"
)

// shell runs commands (a variable so tests can make it fail to start).
var shell = "/bin/sh"

func command(c string) *exec.Cmd { return exec.Command(shell, "-c", c) }

// processTree is the command's process group: killing it reaches children
// that the shell started too.
type processTree struct{ pgid int }

func (t *processTree) start(cmd *exec.Cmd) error {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	t.pgid = cmd.Process.Pid
	return nil
}

func (t *processTree) kill() { syscall.Kill(-t.pgid, syscall.SIGKILL) }

func (t *processTree) close() {}

func text(b []byte, _ bool) []byte { return b }
