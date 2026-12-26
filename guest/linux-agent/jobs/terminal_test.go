//go:build !windows

package jobs

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

func open(t *testing.T, id, command string) {
	t.Helper()
	r := ask(protocol.JobRequest{Action: protocol.JobStart, Job: id, Command: command, Terminal: true, Cols: 80, Rows: 24})
	if r.Error != nil {
		t.Fatalf("start: %s", *r.Error)
	}
	if !r.Jobs[0].Terminal {
		t.Error("not shown as a terminal")
	}
}

func enter(t *testing.T, id, text string) {
	t.Helper()
	if r := ask(protocol.JobRequest{Action: protocol.JobWrite, Job: id, Input: []byte(text)}); r.Error != nil {
		t.Fatalf("write: %s", *r.Error)
	}
}

// shows waits for text in the terminal's output and returns all of that.
func shows(t *testing.T, id, text string) string {
	t.Helper()
	var all []byte
	from := int64(0)
	for deadline := time.Now().Add(10 * time.Second); time.Now().Before(deadline); {
		r := ask(protocol.JobRequest{Action: protocol.JobRead, Job: id, Offset: &from, MaxBytes: MaxRead, WaitSeconds: 1, WaitForOutput: true})
		if r.Error != nil {
			t.Fatalf("read: %s", *r.Error)
		}
		all = append(all, r.Output...)
		from = r.Offset + int64(len(r.Output))
		if strings.Contains(string(all), text) {
			return string(all)
		}
	}
	t.Fatalf("no %q in %q", text, all)
	return ""
}

func TestTerminalTakesInputAndEndsWithItsCode(t *testing.T) {
	setup(t)
	open(t, "00000201", `test -t 0 && test -t 1 && echo "on a terminal, $TERM"; stty -echo; printf 'Password: '; read p; stty echo; echo "got ${#p}"; exit 7`)
	shows(t, "00000201", "Password: ")
	enter(t, "00000201", "hunter2\r")
	j, _ := finish(t, "00000201")
	all := shows(t, "00000201", "got 7")
	if j.ExitCode == nil || *j.ExitCode != 7 || !strings.Contains(all, "on a terminal, xterm-256color") || strings.Contains(all, "hunter2") {
		t.Errorf("%+v %q", j, all)
	}
	filepath.Walk(mustFolder("00000201"), func(path string, st os.FileInfo, _ error) error {
		if st.Mode().IsRegular() {
			if data, _ := os.ReadFile(path); bytes.Contains(data, []byte("hunter2")) {
				t.Errorf("%s has the password", path)
			}
		}
		return nil
	})
	if r := ask(protocol.JobRequest{Action: protocol.JobWrite, Job: "00000201", Input: []byte("x")}); r.Error == nil {
		t.Error("typed into an ended terminal")
	}
}

// The host can't decode "output":null and would end the session.
func TestNoOutputIsStillOutput(t *testing.T) {
	setup(t)
	open(t, "00000209", "sleep 60")
	for _, r := range []protocol.JobResult{
		ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000209", MaxBytes: 1}),
		ask(protocol.JobRequest{Action: protocol.JobRead, Job: "00000209", MaxBytes: 1, Offset: new(int64)}),
		ask(protocol.JobRequest{Action: protocol.JobRead, Job: "nope"}),
	} {
		if data, _ := json.Marshal(r); r.Output == nil || bytes.Contains(data, []byte("null")) {
			t.Errorf("%s", data)
		}
	}
}

// Nothing of ours reaches a program that runs as another user (sudo), but a hangup does.
func TestHangupEndsReadsAndWrites(t *testing.T) {
	master, slave, err := openPTY()
	if err != nil {
		t.Fatal(err)
	}
	defer slave.Close()
	ended := make(chan error, 2)
	go func() { _, err := io.Copy(io.Discard, master); ended <- err }()
	go func() { // nobody reads it
		for {
			if _, err := master.Write(bytes.Repeat([]byte("x"), 4096)); err != nil {
				ended <- err
				return
			}
		}
	}()
	time.Sleep(200 * time.Millisecond)
	master.Close()
	for range 2 {
		select {
		case <-ended:
		case <-time.After(5 * time.Second):
			t.Fatal("still waiting after the hangup")
		}
	}
}

func TestSizesAtTheSameTime(t *testing.T) {
	path := filepath.Join(t.TempDir(), sizeFile)
	var all sync.WaitGroup
	for i := range 8 {
		all.Go(func() {
			for range 50 {
				if err := writeJSON(path, windowSize{Cols: 80 + i, Rows: 24}); err != nil {
					t.Error(err)
				}
			}
		})
	}
	all.Wait()
	var size windowSize
	if err := readJSON(path, &size); err != nil || !size.ok() {
		t.Error(err, size)
	}
}

func TestTerminalIsAShellWithoutACommand(t *testing.T) {
	setup(t)
	t.Setenv("SHELL", "/bin/sh")
	open(t, "00000202", "")
	enter(t, "00000202", "echo $((40+2)) $0; exit 3\r")
	shows(t, "00000202", "42 -sh")
	if j, _ := finish(t, "00000202"); j.ExitCode == nil || *j.ExitCode != 3 {
		t.Errorf("%+v", j)
	}
}

func TestCtrlCReachesOnlyTheProgram(t *testing.T) {
	setup(t)
	open(t, "00000203", "trap 'echo caught' INT; echo ready; sleep 60; echo after; exit 0")
	shows(t, "00000203", "ready")
	time.Sleep(200 * time.Millisecond)
	enter(t, "00000203", "\x03")
	shows(t, "00000203", "after")
	finish(t, "00000203")
}

func TestSizeIsSetAndSetAgain(t *testing.T) {
	setup(t)
	open(t, "00000204", "stty size; trap 'stty size' WINCH; echo ready; while :; do sleep 0.05; done")
	if s := shows(t, "00000204", "ready"); !strings.Contains(s, "24 80") {
		t.Errorf("%q", s)
	}
	time.Sleep(300 * time.Millisecond)
	size := func(cols, rows int) {
		if r := ask(protocol.JobRequest{Action: protocol.JobWrite, Job: "00000204", Cols: cols, Rows: rows}); r.Error != nil {
			t.Fatal(*r.Error)
		}
	}
	size(100, 30)
	shows(t, "00000204", "30 100")
	size(100, 30) // coming back with the same size: the program hears of it all the same
	// Twice in a row is fine: the program may look only once both changes are in.
	for deadline := time.Now().Add(10 * time.Second); strings.Count(shows(t, "00000204", "30 100"), "30 100") < 2; time.Sleep(poll) {
		if time.Now().After(deadline) {
			t.Fatal("the same size again went unnoticed")
		}
	}
	for _, bad := range [][2]int{{0, 5}, {1, 30}, {5000, 30}} {
		if r := ask(protocol.JobRequest{Action: protocol.JobWrite, Job: "00000204", Cols: bad[0], Rows: bad[1]}); r.Error == nil {
			t.Error("accepted", bad)
		}
	}
}

func TestStopEndsWhatHasAProcessGroupOfItsOwn(t *testing.T) {
	setup(t)
	pid := filepath.Join(t.TempDir(), "pid")
	open(t, "00000205", "set -m; (trap '' HUP; echo $$ >/dev/null; exec sleep 60) & echo $! > "+pid+"; echo ready; wait")
	shows(t, "00000205", "ready")
	if r := ask(protocol.JobRequest{Action: protocol.JobStop, Job: "00000205"}); r.Error != nil || r.Jobs[0].Reason == nil {
		t.Fatalf("%+v", r)
	}
	var child int
	data, _ := os.ReadFile(pid)
	fmt.Sscan(string(data), &child)
	time.Sleep(200 * time.Millisecond)
	if child == 0 || syscall.Kill(child, 0) == nil {
		t.Errorf("child %d still runs", child)
	}
}

func TestAJobTakesNoInput(t *testing.T) {
	setup(t)
	begin(t, "00000206", "sleep 60")
	if r := ask(protocol.JobRequest{Action: protocol.JobWrite, Job: "00000206", Input: []byte("x")}); r.Error == nil {
		t.Error("accepted")
	}
	if r := ask(protocol.JobRequest{Action: protocol.JobStart, Job: "00000207", Command: "true", Terminal: true}); r.Error == nil {
		t.Error("a terminal without a size")
	}
}

func TestInputThatIsntReadIsRefusedInTime(t *testing.T) {
	setup(t)
	open(t, "00000208", "stty raw -echo; echo ready; sleep 60")
	shows(t, "00000208", "ready")
	began := time.Now()
	for range 20 {
		if r := ask(protocol.JobRequest{Action: protocol.JobWrite, Job: "00000208", Input: bytes.Repeat([]byte("x"), maxInput)}); r.Error != nil {
			if took := time.Since(began); took > inputWait+3*time.Second {
				t.Errorf("after %v", took)
			}
			return
		}
	}
	t.Error("took it all")
}

func TestPartsRollAndOffsetsStay(t *testing.T) {
	defer func(n int64) { partBytes = n }(partBytes)
	partBytes = 1000
	folder := t.TempDir()
	w, err := newPartWriter(folder)
	if err != nil {
		t.Fatal(err)
	}
	var all bytes.Buffer
	for i := range 500 {
		line := fmt.Sprintf("line %03d\r\n", i)
		all.WriteString(line)
		w.Write([]byte(line))
	}
	kept := parts(folder)
	if len(kept) != 2 || kept[1].end() != int64(all.Len()) {
		t.Fatalf("%+v of %d", kept, all.Len())
	}
	read := func(offset *int64, n int) protocol.JobResult {
		var res protocol.JobResult
		if err := readTerminal(folder, protocol.JobRequest{Offset: offset, MaxBytes: n}, &res); err != nil {
			t.Fatal(err)
		}
		return res
	}
	zero, over := int64(0), kept[1].start-5
	if r := read(&zero, MaxRead); r.Offset != kept[0].start || !bytes.Equal(r.Output, all.Bytes()[r.Offset:]) || !r.OutputTruncated {
		t.Errorf("from the start: %d %d bytes", r.Offset, len(r.Output))
	}
	if r := read(&over, 10); r.Offset != over || !bytes.Equal(r.Output, all.Bytes()[over:over+10]) {
		t.Errorf("over two parts: %+v", r)
	}
	if r := read(nil, 25); string(r.Output) != "line 498\r\nline 499\r\n" {
		t.Errorf("the end: %q", r.Output)
	}
}

func TestModes(t *testing.T) {
	for in, want := range map[string]string{
		"plain":                               "",
		"\x1b[?1049h\x1b[?1h\x1b=\x1b[?25l":   "\x1b[?1049h\x1b[?1h\x1b[?25l\x1b=",
		"\x1b[?1049h..\x1b[?1049l\x1b=\x1b>":  "",
		"\x1b[?1000;1006h\x1b[31m\x1b[?9999h": "\x1b[?1000h\x1b[?1006h",
		"\x1b[?7l\x1b[?25l\x1b[?25h":          "\x1b[?7l",
		"\x1b[?2004h\x1bc":                    "",
		"\x1b[?1":                             "",
		"\x1b":                                "",
	} {
		if got := string(modes([]byte(in))); got != want {
			t.Errorf("%q: %q, not %q", in, got, want)
		}
	}
}
