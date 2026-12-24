//go:build !windows

package jobs

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// The test binary is its own supervisor, and an "agent" that starts a job and is gone.
func TestMain(m *testing.M) {
	spawn = func(folder string) error { return spawnDetached(os.Args[0], folder) }
	if len(os.Args) == 3 && os.Args[1] == SuperviseCommand {
		os.Exit(Supervise(os.Args[2]))
	}
	if len(os.Args) == 4 && os.Args[1] == "start-and-hang" {
		r := Handle(context.Background(), protocol.JobRequest{Action: protocol.JobStart, Job: os.Args[2], Command: os.Args[3]})
		fmt.Println(r.Error == nil)
		time.Sleep(time.Minute)
	}
	os.Exit(m.Run())
}

func setup(t *testing.T) string {
	t.Helper()
	state := t.TempDir()
	t.Setenv("XDG_STATE_HOME", state)
	dir := filepath.Join(state, "vitrine", "jobs")
	t.Cleanup(func() { // nothing may write to the folder while it is removed
		for _, j := range list(dir) {
			if j.State == protocol.JobRunning {
				ask(protocol.JobRequest{Action: protocol.JobStop, Job: j.Job})
			}
		}
	})
	return dir
}

func ask(r protocol.JobRequest) protocol.JobResult { return Handle(context.Background(), r) }

func begin(t *testing.T, id, command string) protocol.JobInfo {
	t.Helper()
	r := ask(protocol.JobRequest{Action: protocol.JobStart, Job: id, Command: command})
	if r.Error != nil {
		t.Fatalf("start: %s", *r.Error)
	}
	return r.Jobs[0]
}

func finish(t *testing.T, id string) (protocol.JobInfo, protocol.JobResult) {
	t.Helper()
	r := ask(protocol.JobRequest{Action: protocol.JobRead, Job: id, WaitSeconds: 20, MaxBytes: MaxRead})
	if r.Error != nil {
		t.Fatalf("read: %s", *r.Error)
	}
	return r.Jobs[0], r
}

func TestOutputExitCodeAndOffsets(t *testing.T) {
	dir := setup(t)
	begin(t, "00000001", "pwd; echo err >&2; echo out; exit 3")
	j, r := finish(t, "00000001")
	home, _ := os.UserHomeDir()
	want := home + "\nerr\nout\n"
	if j.State != protocol.JobEnded || j.ExitCode == nil || *j.ExitCode != 3 || j.Ended == nil || j.Reason != nil {
		t.Errorf("job %+v", j)
	}
	if string(r.Output) != want || r.OutputSize != int64(len(want)) || r.OutputTruncated {
		t.Errorf("output %q size %d", r.Output, r.OutputSize)
	}
	from := r.OutputSize - 4
	r = ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000001", Offset: &from, MaxBytes: 2})
	if string(r.Output) != "ou" || r.Offset != from {
		t.Errorf("from the offset: %q at %d", r.Output, r.Offset)
	}
	past := int64(1 << 40)
	r = ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000001", Offset: &past, MaxBytes: 2})
	if len(r.Output) != 0 || r.Offset != r.OutputSize {
		t.Errorf("past the end: %q at %d", r.Output, r.Offset)
	}
	if st, _ := os.Stat(filepath.Join(dir, "00000001")); st.Mode().Perm() != 0o700 {
		t.Errorf("folder mode %v", st.Mode())
	}
}

func TestReadWhileRunningAndWithoutOffsetTheEnd(t *testing.T) {
	setup(t)
	if j := begin(t, "00000002", "head -c 40000 /dev/zero | tr '\\0' a; echo end; sleep 60"); j.State != protocol.JobRunning {
		t.Fatalf("job %+v", j)
	}
	time.Sleep(500 * time.Millisecond)
	r := ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000002", MaxBytes: MaxRead})
	if r.Jobs[0].State != protocol.JobRunning || len(r.Output) != tailBytes || !strings.HasSuffix(string(r.Output), "aend\n") {
		t.Errorf("state %s, %d bytes", r.Jobs[0].State, len(r.Output))
	}
	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	t0 := time.Now()
	Handle(ctx, protocol.JobRequest{Action: protocol.JobRead, Job: "00000002", WaitSeconds: 30, MaxBytes: 1})
	if time.Since(t0) > 3*time.Second {
		t.Error("the wait went on without the session")
	}
	if j, _ := inspect(mustFolder("00000002")); j.State != protocol.JobRunning {
		t.Error("the end of a session ended the job")
	}
}

func mustFolder(id string) string { d, _ := root(); return filepath.Join(d, id) }

func TestStopReachesChildrenThatIgnoreTheFirstSignal(t *testing.T) {
	setup(t)
	pid := filepath.Join(t.TempDir(), "pid")
	begin(t, "00000003", "(trap '' TERM; sleep 60) & echo $! > "+pid+"; wait")
	for deadline := time.Now().Add(5 * time.Second); !exists(filepath.Dir(pid), "pid") && time.Now().Before(deadline); {
		time.Sleep(poll)
	}
	time.Sleep(200 * time.Millisecond)
	r := ask(protocol.JobRequest{Action: protocol.JobStop, Job: "00000003"})
	if r.Error != nil || r.Jobs[0].State != protocol.JobEnded || r.Jobs[0].Reason == nil || *r.Jobs[0].Reason != "stopped" || r.Jobs[0].ExitCode != nil {
		t.Fatalf("%+v", r)
	}
	var child int
	data, _ := os.ReadFile(pid)
	fmt.Sscan(string(data), &child)
	time.Sleep(200 * time.Millisecond)
	if child == 0 || syscall.Kill(child, 0) == nil {
		t.Errorf("child %d still runs", child)
	}
	if r := ask(protocol.JobRequest{Action: protocol.JobStop, Job: "00000003"}); r.Error != nil {
		t.Errorf("stopping an ended job: %s", *r.Error)
	}
}

func TestAJobOutlivesTheAgentThatStartedIt(t *testing.T) {
	setup(t)
	agent := exec.Command(os.Args[0], "start-and-hang", "00000004", "sleep 2; echo survived")
	agent.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	out, _ := agent.StdoutPipe()
	if err := agent.Start(); err != nil {
		t.Fatal(err)
	}
	line := make([]byte, 5)
	if n, _ := out.Read(line); string(line[:n]) != "true\n" {
		t.Fatalf("start said %q", line[:n])
	}
	syscall.Kill(-agent.Process.Pid, syscall.SIGKILL) // with its process group, as launchd does
	agent.Wait()
	if j, r := finish(t, "00000004"); j.ExitCode == nil || *j.ExitCode != 0 || string(r.Output) != "survived\n" {
		t.Errorf("job %+v output %q", j, r.Output)
	}
}

func TestStopGivesChildrenTheirTimeWhenTheShellGoesFirst(t *testing.T) {
	setup(t)
	begin(t, "00000009", "sh -c 'trap \"sleep 2; echo cleaned up; exit\" TERM; echo ready; while :; do sleep 0.1; done'; echo not reached")
	for r := ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000009", MaxBytes: 99}); len(r.Output) == 0; {
		time.Sleep(poll)
		r = ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000009", MaxBytes: 99})
	}
	ask(protocol.JobRequest{Action: protocol.JobStop, Job: "00000009"})
	if j, r := finish(t, "00000009"); !strings.HasSuffix(string(r.Output), "cleaned up\n") || j.Reason == nil || *j.Reason != "stopped" {
		t.Errorf("%+v output %q", j, r.Output)
	}
}

func supervisor(t *testing.T, folder string) int {
	t.Helper()
	out, _ := exec.Command("pgrep", "-f", SuperviseCommand+" "+folder).Output()
	var pid int
	if fmt.Sscan(string(out), &pid); pid == 0 {
		t.Fatal("no supervisor found")
	}
	return pid
}

func TestTheCommandEndsWithASupervisorThatIsToldTo(t *testing.T) {
	setup(t)
	begin(t, "0000000a", "echo $$; exec sleep 60")
	time.Sleep(300 * time.Millisecond)
	syscall.Kill(supervisor(t, mustFolder("0000000a")), syscall.SIGTERM)
	j, r := finish(t, "0000000a")
	var pid int
	fmt.Sscan(string(r.Output), &pid)
	if j.State != protocol.JobEnded || j.Reason == nil || pid == 0 || syscall.Kill(pid, 0) == nil {
		t.Errorf("%+v, command %d", j, pid)
	}
}

func TestTheEndIsWrittenOnceThereIsRoom(t *testing.T) {
	setup(t)
	begin(t, "0000000b", "sleep 1; exit 4")
	blocked := filepath.Join(mustFolder("0000000b"), endFile+".new")
	os.Mkdir(blocked, 0o700)
	time.Sleep(2 * time.Second)
	if j, _ := inspect(mustFolder("0000000b")); j.State != protocol.JobRunning {
		t.Errorf("without a written end: %+v", j)
	}
	os.Remove(blocked)
	if j, _ := finish(t, "0000000b"); j.ExitCode == nil || *j.ExitCode != 4 {
		t.Errorf("%+v", j)
	}
	if exists(mustFolder("0000000b"), reserveFile) {
		t.Error("the reserve stays")
	}
}

func TestAStartingJobIsNeverInterrupted(t *testing.T) {
	setup(t)
	done := make(chan struct{})
	defer close(done)
	var folder atomic.Value
	folder.Store(mustFolder("00000100"))
	go func() {
		for {
			select {
			case <-done:
				return
			default:
			}
			if j, ok := inspect(folder.Load().(string)); ok && j.State == protocol.JobInterrupted {
				t.Error("interrupted while it starts")
				return
			}
		}
	}()
	for i := range 40 {
		id := fmt.Sprintf("%08x", 0x100+i)
		folder.Store(mustFolder(id))
		begin(t, id, "true")
	}
}

func TestInterruptedWhenTheSupervisorIsGone(t *testing.T) {
	setup(t)
	begin(t, "00000005", "sleep 60")
	folder := mustFolder("00000005")
	pid := supervisor(t, folder)
	kids, _ := exec.Command("pgrep", "-P", fmt.Sprint(pid)).Output()
	syscall.Kill(pid, syscall.SIGKILL)
	var kid int
	if fmt.Sscan(string(kids), &kid); kid > 0 {
		syscall.Kill(-kid, syscall.SIGKILL)
	}
	time.Sleep(200 * time.Millisecond)
	if j, _ := inspect(folder); j.State != protocol.JobInterrupted || j.Reason == nil {
		t.Errorf("job %+v", j)
	}
}

func TestRefusals(t *testing.T) {
	dir := setup(t)
	begin(t, "00000006", "true")
	for name, r := range map[string]protocol.JobRequest{
		"the same ID again": {Action: protocol.JobStart, Job: "00000006", Command: "true"},
		"a path as ID":      {Action: protocol.JobStart, Job: "../00000", Command: "true"},
		"no command":        {Action: protocol.JobStart, Job: "00000007"},
		"unknown job":       {Action: protocol.JobRead, Job: "00000008"},
		"unknown action":    {Action: "restart", Job: "00000006"},
	} {
		if res := ask(r); res.Error == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	finish(t, "00000006")
	if entries, _ := os.ReadDir(dir); len(entries) != 1 {
		t.Errorf("%d folders", len(entries))
	}
}

func TestOldEndedJobsGoAndRunningOnesStay(t *testing.T) {
	dir := setup(t)
	code, now := 0, time.Now()
	made := func(id string, age time.Duration) {
		folder := filepath.Join(dir, id)
		os.MkdirAll(folder, 0o700)
		writeJSON(filepath.Join(folder, jobFile), jobRecord{Command: "x", Started: now.Add(-age - 30*24*time.Hour).Unix()})
		writeJSON(filepath.Join(folder, endFile), endRecord{Ended: now.Add(-age).Unix(), ExitCode: &code})
	}
	begin(t, "aaaaaaaa", "sleep 60")
	writeJSON(filepath.Join(dir, "aaaaaaaa", jobFile), jobRecord{Command: "sleep 60", Started: now.Add(-30 * 24 * time.Hour).Unix()})
	made("bbbbbbbb", 8*24*time.Hour)
	for i := range keepEnded + 3 {
		made(fmt.Sprintf("%08x", i), time.Duration(i+1)*time.Minute)
	}
	os.MkdirAll(filepath.Join(dir, "cccccccc"), 0o700) // a start that was cut off
	os.Chtimes(filepath.Join(dir, "cccccccc"), now, now.Add(-2*time.Hour))
	if n := prune(dir, now); n != 1 {
		t.Errorf("%d running", n)
	}
	if exists(dir, "cccccccc") || exists(dir, "bbbbbbbb") || !exists(dir, "00000000") {
		t.Error("the wrong ones went")
	}
	left := list(dir)
	if len(left) != keepEnded+1 {
		t.Errorf("%d left", len(left))
	}
}

func TestOutputIsCappedWithoutBlockingTheCommand(t *testing.T) {
	folder := t.TempDir()
	f, _ := os.Create(filepath.Join(folder, outputFile))
	c := &cappedFile{f: f, left: 5, marker: filepath.Join(folder, cutFile)}
	for _, s := range []string{"abc", "def", "ghi"} {
		if n, err := c.Write([]byte(s)); n != 3 || err != nil {
			t.Fatal(n, err)
		}
	}
	if data, _ := os.ReadFile(f.Name()); string(data) != "abcde" || !exists(folder, cutFile) {
		t.Errorf("kept %q", data)
	}
}
