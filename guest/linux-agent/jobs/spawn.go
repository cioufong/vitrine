//go:build !windows

package jobs

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
)

// spawnSupervisor starts the supervisor so that it outlives the agent. systemd
// ends everything in the agent's unit when that stops or restarts, so the job
// gets a unit of its own; without a user manager a new session is enough.
func spawnSupervisor(folder string) error {
	exe, err := os.Executable()
	if err != nil {
		return err
	}
	if run, err := exec.LookPath("systemd-run"); err == nil {
		// KillMode: what the command left in the background goes on after it, as with exec.
		// OOMPolicy: when the kernel ends one process of a build, the build decides what that means.
		// A supervisor that comes up after the time is over finds the other one's lock and ends.
		ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, run, "--user", "--quiet", "--collect", "--unit=vitrine-job-"+filepath.Base(folder),
			"--property=KillMode=process", "--property=OOMPolicy=continue", "--", exe, SuperviseCommand, folder)
		if cmd.Run() == nil {
			return nil
		}
	}
	return spawnDetached(exe, folder)
}

func spawnDetached(exe, folder string) error {
	cmd := exec.Command(exe, SuperviseCommand, folder)
	cmd.Dir = "/"
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if err := cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait() // no zombie while the agent lives
	return nil
}
