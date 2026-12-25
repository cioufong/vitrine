//go:build windows

package jobs

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/windows"
)

// Signing out ends the supervisor without a word; the job then counts as interrupted.
var endSignals = []os.Signal{os.Interrupt, syscall.SIGTERM}

// interruptedBy is what may have ended a job that has no end record.
const interruptedBy = "the user signed out, the guest restarted, or the job's supervisor was killed"

func elevated() bool { return windows.GetCurrentProcessToken().IsElevated() }

// root is the folder that has a folder per job. The agent usually runs
// elevated: then it is next to the agent, where programs that don't can neither
// change what the supervisor is about to run nor put another folder in its place.
func root() (string, error) {
	dir, err := rootPath()
	if err != nil || !elevated() {
		return dir, err
	}
	for _, d := range []string{filepath.Dir(dir), dir} { // each time: somebody may have removed it
		if err := makePrivate(d); err != nil {
			return "", err
		}
	}
	return dir, nil
}

var rootPath = sync.OnceValues(func() (string, error) {
	if !elevated() {
		local, err := os.UserCacheDir() // %LocalAppData%
		return filepath.Join(local, "Vitrine", "jobs"), err
	}
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return "", err
	}
	return filepath.Join(filepath.Dir(exe), "jobs", user.User.Sid.String()), nil
})

// makePrivate makes a folder that only elevated programs may open. It isn't
// the user's own, who could let others in again, and has a label for the same reason.
func makePrivate(dir string) error {
	sd, err := windows.SecurityDescriptorFromString("O:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)S:(ML;OICI;NW;;;HI)")
	if err != nil {
		return err
	}
	sa := windows.SecurityAttributes{SecurityDescriptor: sd}
	sa.Length = uint32(sizeofSecurityAttributes)
	name, err := windows.UTF16PtrFromString(dir)
	if err != nil {
		return err
	}
	if err = windows.CreateDirectory(name, &sa); errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		return nil
	}
	return err
}

// takeLock makes the folder's lock file and keeps it open without sharing. It
// fails when there was one before.
func takeLock(folder string) (*os.File, error) {
	path := filepath.Join(folder, lockFile)
	name, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	h, err := windows.CreateFile(name, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil, windows.CREATE_NEW, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if err != nil {
		return nil, err
	}
	return os.NewFile(uintptr(h), path), nil
}

// locked says whether a supervisor holds the folder's lock.
func locked(folder string) bool {
	f, err := os.Open(filepath.Join(folder, lockFile))
	if err == nil {
		f.Close()
	}
	return errors.Is(err, windows.ERROR_SHARING_VIOLATION)
}

// spawnSupervisor starts the supervisor outside of the agent's scheduled task.
// It is a copy of the agent under another name: an update ends the programs
// that have the agent's name, and replaces its file.
func spawnSupervisor(folder string) error {
	exe, err := supervisorProgram()
	if err != nil {
		return err
	}
	line, err := windows.UTF16PtrFromString(windows.ComposeCommandLine([]string{exe, SuperviseCommand, folder}))
	if err != nil {
		return err
	}
	dir, err := windows.UTF16PtrFromString(system(""))
	if err != nil {
		return err
	}
	si := windows.StartupInfo{Cb: uint32(sizeofStartupInfo)}
	var pi windows.ProcessInformation
	// Not in a process group of its own: what is started from there ignores Ctrl-C.
	const flags = windows.DETACHED_PROCESS | windows.CREATE_UNICODE_ENVIRONMENT
	err = windows.CreateProcess(nil, line, nil, nil, false, flags|windows.CREATE_BREAKAWAY_FROM_JOB, nil, dir, &si, &pi)
	if errors.Is(err, windows.ERROR_ACCESS_DENIED) { // a job object that nothing may leave
		err = windows.CreateProcess(nil, line, nil, nil, false, flags, nil, dir, &si, &pi)
	}
	if err != nil {
		return err
	}
	windows.CloseHandle(pi.Thread)
	windows.CloseHandle(pi.Process)
	return nil
}

const supervisorPrefix = "vitrine-job-"

var supervisorMu sync.Mutex // jobs that start at the same time

// supervisorProgram returns the copy of this program that supervises jobs. An
// elevated one is next to the agent, where only administrators can write.
func supervisorProgram() (string, error) {
	supervisorMu.Lock()
	defer supervisorMu.Unlock()
	exe, err := os.Executable()
	if err != nil {
		return "", err
	}
	data, err := os.ReadFile(exe)
	if err != nil {
		return "", err
	}
	dir := filepath.Dir(exe)
	if !elevated() {
		local, err := os.UserCacheDir()
		if err != nil {
			return "", err
		}
		dir = filepath.Join(local, "Vitrine")
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return "", err
		}
	}
	sum := sha256.Sum256(data)
	path := filepath.Join(dir, supervisorPrefix+hex.EncodeToString(sum[:8])+".exe")
	if have, err := os.ReadFile(path); err == nil && sha256.Sum256(have) == sum {
		return path, nil
	}
	// Those of older agents go; one that still runs can't be removed.
	old, _ := filepath.Glob(filepath.Join(dir, supervisorPrefix+"*"))
	for _, p := range old {
		os.Remove(p)
	}
	if err := os.WriteFile(path+".new", data, 0o700); err != nil {
		return "", err
	}
	return path, os.Rename(path+".new", path)
}

// inputPipe makes the pipe a terminal's keys come through and writes its name
// down. Nobody else can guess the name, and only this user may open it (with
// the same rights, if elevated).
func inputPipe(folder string) (windows.Handle, error) {
	user, err := windows.GetCurrentProcessToken().GetTokenUser()
	if err != nil {
		return 0, err
	}
	sddl := "D:P(A;;GA;;;" + user.User.Sid.String() + ")"
	if elevated() {
		sddl += "S:(ML;;NW;;;HI)"
	}
	sd, err := windows.SecurityDescriptorFromString(sddl)
	if err != nil {
		return 0, err
	}
	sa := windows.SecurityAttributes{SecurityDescriptor: sd}
	sa.Length = uint32(sizeofSecurityAttributes)
	secret := make([]byte, 16)
	rand.Read(secret)
	name := `\\.\pipe\vitrine-` + hex.EncodeToString(secret)
	p, err := windows.UTF16PtrFromString(name)
	if err != nil {
		return 0, err
	}
	h, err := windows.CreateNamedPipe(p, windows.PIPE_ACCESS_INBOUND|windows.FILE_FLAG_FIRST_PIPE_INSTANCE,
		windows.PIPE_TYPE_BYTE|windows.PIPE_REJECT_REMOTE_CLIENTS, 1, 0, maxInput, 0, &sa)
	if err != nil {
		return 0, err
	}
	if err := os.WriteFile(filepath.Join(folder, inputFile), []byte(name), 0o600); err != nil {
		windows.CloseHandle(h)
		return 0, err
	}
	return h, nil
}

// copyKeys passes on what is typed, from one writer after the other.
func copyKeys(pipe windows.Handle, to io.Writer) {
	buf := make([]byte, 4096)
	for {
		if err := windows.ConnectNamedPipe(pipe, nil); err != nil && !errors.Is(err, windows.ERROR_PIPE_CONNECTED) &&
			!errors.Is(err, windows.ERROR_NO_DATA) {
			return
		}
		for {
			var n uint32
			if err := windows.ReadFile(pipe, buf, &n, nil); err != nil {
				break
			}
			if _, err := to.Write(buf[:n]); err != nil {
				return
			}
		}
		windows.DisconnectNamedPipe(pipe)
	}
}

// typeInput writes to the pipe that the terminal's supervisor reads.
func typeInput(ctx context.Context, folder string, input []byte) error {
	deadline := time.Now().Add(inputWait)
	for ; ; time.Sleep(poll / 10) {
		name, err := os.ReadFile(filepath.Join(folder, inputFile))
		if err == nil && len(name) > 0 {
			var p *uint16
			if p, err = windows.UTF16PtrFromString(string(name)); err != nil {
				return err
			}
			var h windows.Handle
			h, err = windows.CreateFile(p, windows.GENERIC_WRITE, 0, nil, windows.OPEN_EXISTING,
				windows.FILE_FLAG_OVERLAPPED|windows.SECURITY_SQOS_PRESENT|windows.SECURITY_IDENTIFICATION, 0)
			if err == nil {
				f := os.NewFile(uintptr(h), string(name))
				defer f.Close()
				f.SetWriteDeadline(deadline)
				for len(input) > 0 { // in pieces, to know what arrived
					n, err := f.Write(input[:min(len(input), 1024)])
					input = input[n:]
					if errors.Is(err, os.ErrDeadlineExceeded) {
						return fmt.Errorf("the program doesn't read what is typed (%d bytes left)", len(input))
					} else if err != nil {
						return errEnded
					}
				}
				return nil
			}
		}
		// It is still coming up, or somebody else is typing.
		if !locked(folder) || ctx.Err() != nil {
			return errEnded
		} else if time.Now().After(deadline) {
			return errors.New("somebody else is typing into this terminal")
		}
	}
}
