//go:build windows

package jobs

import (
	"io"
	"os"
	"path/filepath"
	"sync"
	"time"
	"unsafe"

	"github.com/cioufong/vitrine/guest/linux-agent/remote"
	"golang.org/x/sys/windows"
)

const (
	sizeofStartupInfo        = unsafe.Sizeof(windows.StartupInfo{})
	sizeofSecurityAttributes = unsafe.Sizeof(windows.SecurityAttributes{})
	attributeJobList         = 0x0002000D // PROC_THREAD_ATTRIBUTE_JOB_LIST
)

var (
	kernel32          = windows.NewLazySystemDLL("kernel32.dll")
	procAttachConsole = kernel32.NewProc("AttachConsole")
	procFreeConsole   = kernel32.NewProc("FreeConsole")
	procCtrlHandler   = kernel32.NewProc("SetConsoleCtrlHandler")
)

// ignoreCtrlC is also what programs started from now on do.
func ignoreCtrlC(ignore bool) {
	var on uintptr
	if ignore {
		on = 1
	}
	procCtrlHandler.Call(0, on)
}

// tree is a command in a job object, which has all that it starts.
type tree struct {
	job, process windows.Handle
	pid          uint32
}

func (t *tree) wait() endRecord {
	windows.WaitForSingleObject(t.process, windows.INFINITE)
	var code uint32
	if err := windows.GetExitCodeProcess(t.process, &code); err != nil {
		why := err.Error()
		return endRecord{Reason: &why}
	}
	if code == 0x40010004 { // DBG_TERMINATE_PROCESS: how Windows ends what is left at the end of a session
		why := "stopped by Windows, as when the user signs out or the guest shuts down"
		return endRecord{Reason: &why}
	}
	// As %ERRORLEVEL% shows it.
	exit := int(int32(code))
	return endRecord{ExitCode: &exit}
}

func (t *tree) kill() { windows.TerminateJobObject(t.job, 1) }

func (t *tree) alive() bool {
	// JOBOBJECT_BASIC_ACCOUNTING_INFORMATION
	var info struct {
		TotalUserTime, TotalKernelTime, ThisPeriodUserTime, ThisPeriodKernelTime int64
		PageFaults, Processes, ActiveProcesses, TerminatedProcesses              uint32
	}
	err := windows.QueryInformationJobObject(t.job, windows.JobObjectBasicAccountingInformation, uintptr(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)), nil)
	return err == nil && info.ActiveProcesses > 0
}

// launch starts a command line in the user's home, in a new job object. More
// attributes and the standard handles are set by prepare.
func launch(line string, flags uint32, prepare func(*windows.StartupInfoEx, *windows.ProcThreadAttributeListContainer) error) (*tree, error) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return nil, err
	}
	fail := func(err error) (*tree, error) {
		windows.CloseHandle(job)
		return nil, err
	}
	attributes, err := windows.NewProcThreadAttributeList(2)
	if err != nil {
		return fail(err)
	}
	defer attributes.Delete()
	if err := attributes.Update(attributeJobList, unsafe.Pointer(&job), unsafe.Sizeof(job)); err != nil {
		return fail(err)
	}
	si := windows.StartupInfoEx{ProcThreadAttributeList: attributes.List()}
	si.Cb = uint32(unsafe.Sizeof(si))
	if err := prepare(&si, attributes); err != nil {
		return fail(err)
	}
	command, err := windows.UTF16PtrFromString(line)
	if err != nil {
		return fail(err)
	}
	var dir *uint16
	if home, err := os.UserHomeDir(); err == nil {
		dir, _ = windows.UTF16PtrFromString(home)
	}
	var pi windows.ProcessInformation
	err = windows.CreateProcess(nil, command, nil, nil, si.Flags&windows.STARTF_USESTDHANDLES != 0 && si.StdOutput != 0,
		flags|windows.EXTENDED_STARTUPINFO_PRESENT|windows.CREATE_UNICODE_ENVIRONMENT, nil, dir, &si.StartupInfo, &pi)
	if err != nil {
		return fail(err)
	}
	windows.CloseHandle(pi.Thread)
	return &tree{job, pi.Process, pi.ProcessId}, nil
}

func system(name string) string {
	dir, err := windows.GetSystemDirectory()
	if err != nil {
		dir = `C:\Windows\System32`
	}
	return filepath.Join(dir, name)
}

// startCommand runs a command with cmd.exe, as exec does.
func startCommand(job jobRecord, folder string) (command, error) {
	ignoreCtrlC(false)
	if job.Terminal {
		return startTerminal(job, folder)
	}
	r, w, err := os.Pipe() // one for both streams, so the order stays
	if err != nil {
		return nil, err
	}
	defer w.Close()
	null, err := os.Open(os.DevNull)
	if err != nil {
		r.Close()
		return nil, err
	}
	defer null.Close()
	handles := []windows.Handle{windows.Handle(null.Fd()), windows.Handle(w.Fd())}
	// It gets a console that isn't shown, where askToEnd can press Ctrl-C.
	t, err := launch(remote.CommandLine(job.Command), windows.CREATE_NEW_CONSOLE,
		func(si *windows.StartupInfoEx, attributes *windows.ProcThreadAttributeListContainer) error {
			for _, h := range handles {
				if err := windows.SetHandleInformation(h, windows.HANDLE_FLAG_INHERIT, windows.HANDLE_FLAG_INHERIT); err != nil {
					return err
				}
			}
			si.Flags = windows.STARTF_USESTDHANDLES | windows.STARTF_USESHOWWINDOW
			si.ShowWindow = windows.SW_HIDE
			si.StdInput, si.StdOutput, si.StdErr = handles[0], handles[1], handles[1]
			return attributes.Update(windows.PROC_THREAD_ATTRIBUTE_HANDLE_LIST, unsafe.Pointer(&handles[0]),
				uintptr(len(handles))*unsafe.Sizeof(handles[0]))
		})
	if err != nil {
		r.Close()
		return nil, err
	}
	return &piped{t, r}, nil
}

// piped is a command without a terminal, whose output is a pipe.
type piped struct {
	*tree
	r *os.File
}

func (p *piped) copyOutput(w io.Writer) {
	t := &textWriter{w: w}
	io.Copy(t, p.r)
	t.flush()
}

// askToEnd presses Ctrl-C in the command's console. (Ctrl-Break would only make
// PowerShell stop in its debugger.)
func (p *piped) askToEnd() {
	procFreeConsole.Call()
	if ok, _, _ := procAttachConsole.Call(uintptr(p.pid)); ok != 0 {
		ignoreCtrlC(true) // it is for all that have this console
		windows.GenerateConsoleCtrlEvent(windows.CTRL_C_EVENT, 0)
		time.Sleep(poll / 2) // until it was delivered
		procFreeConsole.Call()
	}
}

func (p *piped) close() {}

// textWriter converts what isn't UTF-8 from the system's code page, by lines. A
// line without an end, such as a prompt, waits a moment for the rest.
type textWriter struct {
	mu      sync.Mutex
	w       io.Writer
	pending []byte
	timer   *time.Timer
}

const (
	lineWait = 300 * time.Millisecond
	maxLine  = 64 << 10
)

func (t *textWriter) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.timer != nil {
		t.timer.Stop()
	}
	t.pending = append(t.pending, p...)
	whole := 0
	for i, c := range t.pending {
		if c == '\n' {
			whole = i + 1
		}
	}
	if len(t.pending)-whole > maxLine {
		whole = len(t.pending)
	}
	if whole > 0 {
		t.w.Write(remote.Text(t.pending[:whole]))
		t.pending = append([]byte(nil), t.pending[whole:]...)
	}
	if len(t.pending) > 0 {
		t.timer = time.AfterFunc(lineWait, t.flush)
	}
	return len(p), nil
}

func (t *textWriter) flush() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if len(t.pending) > 0 {
		t.w.Write(remote.Text(t.pending))
		t.pending = nil
	}
}

// terminal is a command with a pseudo-console.
type terminal struct {
	*tree
	console windows.Handle
	output  *os.File
	done    chan struct{}

	mu     sync.Mutex // the console, against its end
	closed bool
}

func startTerminal(job jobRecord, folder string) (command, error) {
	keys, err := inputPipe(folder)
	if err != nil {
		return nil, err
	}
	var size windowSize
	if readJSON(filepath.Join(folder, sizeFile), &size) != nil || !size.ok() {
		size = windowSize{Cols: 80, Rows: 24}
	}
	inR, inW, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	defer inR.Close()
	outR, outW, err := os.Pipe()
	if err != nil {
		return nil, err
	}
	defer outW.Close()
	t := &terminal{output: outR, done: make(chan struct{})}
	if err := windows.CreatePseudoConsole(coord(size.Cols, size.Rows), windows.Handle(inR.Fd()), windows.Handle(outW.Fd()), 0, &t.console); err != nil {
		return nil, err
	}
	line := remote.CommandLine(job.Command)
	if job.Command == "" {
		line = `"` + system(`WindowsPowerShell\v1.0\powershell.exe`) + `" -NoLogo`
	}
	t.tree, err = launch(line, 0, func(si *windows.StartupInfoEx, attributes *windows.ProcThreadAttributeListContainer) error {
		si.Flags = windows.STARTF_USESTDHANDLES // none: those of the console, not the supervisor's
		// The attribute's value is the handle itself.
		return attributes.Update(windows.PROC_THREAD_ATTRIBUTE_PSEUDOCONSOLE, *(*unsafe.Pointer)(unsafe.Pointer(&t.console)), unsafe.Sizeof(t.console))
	})
	if err != nil {
		windows.ClosePseudoConsole(t.console)
		return nil, err
	}
	go copyKeys(keys, inW)
	go followSize(folder, t.done, func(cols, rows int) {
		t.mu.Lock()
		defer t.mu.Unlock()
		if !t.closed {
			windows.ResizePseudoConsole(t.console, coord(cols, rows))
		}
	})
	return t, nil
}

func coord(cols, rows int) windows.Coord { return windows.Coord{X: int16(cols), Y: int16(rows)} }

func (t *terminal) copyOutput(w io.Writer) { io.Copy(w, t.output) }

// wait also ends the console, or its output would never end.
func (t *terminal) wait() endRecord {
	end := t.tree.wait()
	go t.endConsole()
	return end
}

// askToEnd does what closing a console's window does: its programs are told.
func (t *terminal) askToEnd() { go t.endConsole() }

func (t *terminal) endConsole() {
	t.mu.Lock()
	first := !t.closed
	t.closed = true
	t.mu.Unlock()
	if first {
		windows.ClosePseudoConsole(t.console) // may wait until the output is read
	}
}

func (t *terminal) close() { close(t.done) }
