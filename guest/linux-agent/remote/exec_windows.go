//go:build windows

package remote

import (
	"os/exec"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

// shell runs commands (a variable so tests can make it fail to start).
var shell = `C:\Windows\System32\cmd.exe`

// command passes the line to cmd.exe unchanged, as SSH does: Go's argument
// quoting would mangle cmd's own quoting rules.
func command(c string) *exec.Cmd {
	cmd := exec.Command(shell)
	cmd.SysProcAttr = &syscall.SysProcAttr{CmdLine: `cmd.exe /c ` + c, HideWindow: true}
	return cmd
}

// processTree is a job object holding the command and everything it starts;
// closing a job with KILL_ON_JOB_CLOSE ends them all.
type processTree struct{ job windows.Handle }

func (t *processTree) start(cmd *exec.Cmd) error {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return err
	}
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	info.BasicLimitInformation.LimitFlags = windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
	if _, err := windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info))); err != nil {
		windows.CloseHandle(job)
		return err
	}
	if err := cmd.Start(); err != nil {
		windows.CloseHandle(job)
		return err
	}
	h, err := windows.OpenProcess(windows.PROCESS_SET_QUOTA|windows.PROCESS_TERMINATE, false, uint32(cmd.Process.Pid))
	if err == nil {
		err = windows.AssignProcessToJobObject(job, h)
		windows.CloseHandle(h)
	}
	if err != nil {
		cmd.Process.Kill()
		windows.CloseHandle(job)
		return err
	}
	t.job = job
	return nil
}

func (t *processTree) kill() { windows.TerminateJobObject(t.job, 1) }

// close releases the job without killing what the command left running in the
// background (like SSH, a started server keeps running).
func (t *processTree) close() {
	info := windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION{}
	windows.SetInformationJobObject(t.job, windows.JobObjectExtendedLimitInformation,
		uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info)))
	windows.CloseHandle(t.job)
}
