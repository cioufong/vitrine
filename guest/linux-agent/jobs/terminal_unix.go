//go:build !windows

package jobs

import (
	"bufio"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

// terminal is a command with a pseudo-terminal, in a session of its own.
type terminal struct {
	process
	master *ptyMaster
	done   chan struct{}
}

func startTerminal(job jobRecord, folder string) (command, error) {
	input := filepath.Join(folder, inputFile)
	if err := unix.Mkfifo(input, 0o600); err != nil {
		return nil, err
	}
	// For writing too, so that it doesn't end when whoever types goes away.
	keys, err := os.OpenFile(input, os.O_RDWR, 0)
	if err != nil {
		return nil, err
	}
	master, slave, err := openPTY()
	if err != nil {
		return nil, err
	}
	defer slave.Close()
	var size windowSize
	if readJSON(filepath.Join(folder, sizeFile), &size) == nil {
		resize(int(slave.Fd()), size.Cols, size.Rows)
	}
	cmd := exec.Command("/bin/sh", "-c", job.Command)
	if job.Command == "" {
		shell := userShell()
		cmd = exec.Command(shell)
		cmd.Args[0] = "-" + filepath.Base(shell) // a login shell, as over SSH
	}
	if home, err := os.UserHomeDir(); err == nil {
		cmd.Dir = home
	}
	cmd.Env = append(os.Environ(), "TERM=xterm-256color")
	if os.Getenv("LC_ALL")+os.Getenv("LC_CTYPE")+os.Getenv("LANG") == "" { // a service may have none
		cmd.Env = append(cmd.Env, "LC_CTYPE=C.UTF-8")
	}
	cmd.Stdin, cmd.Stdout, cmd.Stderr = slave, slave, slave
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true, Setctty: true}
	if err := cmd.Start(); err != nil {
		master.Close()
		return nil, err
	}
	t := &terminal{process{cmd}, master, make(chan struct{})}
	go io.Copy(master, keys)
	go followSize(folder, t.done, func(cols, rows int) {
		master.with(func(fd int) (int, error) { return 0, resize(fd, cols, rows) })
	})
	return t, nil
}

func resize(fd, cols, rows int) error {
	return unix.IoctlSetWinsize(fd, unix.TIOCSWINSZ, &unix.Winsize{Col: uint16(cols), Row: uint16(rows)})
}

func (t *terminal) copyOutput(w io.Writer) { io.Copy(w, t.master) }

// askToEnd does what closing a terminal's window does. A shell has a process
// group for each of its jobs.
func (t *terminal) askToEnd() {
	t.signal(syscall.SIGHUP)
	t.signal(syscall.SIGCONT) // one that is stopped (Ctrl-Z) hears nothing
}
func (t *terminal) kill() {
	t.signal(syscall.SIGKILL)
	t.master.Close()
}
func (t *terminal) alive() bool { return len(session(t.cmd.Process.Pid)) > 0 }

func (t *terminal) signal(s syscall.Signal) {
	for _, pid := range session(t.cmd.Process.Pid) {
		syscall.Kill(pid, s)
	}
}

func (t *terminal) close() {
	close(t.done)
	t.master.Close()
}

// session returns the processes of the session that leader began.
func session(leader int) []int {
	var in []int
	for _, pid := range processes() {
		if sid, err := unix.Getsid(pid); err == nil && sid == leader {
			in = append(in, pid)
		}
	}
	return in
}

// userShell is $SHELL, or what the user has in /etc/passwd.
func userShell() string {
	if s := os.Getenv("SHELL"); filepath.IsAbs(s) {
		return s
	}
	if f, err := os.Open("/etc/passwd"); err == nil {
		defer f.Close()
		for sc := bufio.NewScanner(f); sc.Scan(); {
			if v := strings.Split(sc.Text(), ":"); len(v) == 7 && v[2] == itoa(os.Getuid()) && filepath.IsAbs(v[6]) {
				return v[6]
			}
		}
	}
	return "/bin/sh"
}
