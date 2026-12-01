//go:build !windows

package agent

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// next waits for the next message of type T, skipping any other kind.
func next[T protocol.Message](h *host) T {
	h.t.Helper()
	timeout := time.After(5 * time.Second)
	for {
		select {
		case m, ok := <-h.msgs:
			if !ok {
				h.t.Fatal("connection closed")
			}
			if v, ok := m.(T); ok {
				return v
			}
		case <-timeout:
			var zero T
			h.t.Fatalf("timed out waiting for %T", zero)
		}
	}
}

func remoteAgent(trusted bool) (*Agent, *fakeBackend) {
	fb := &fakeBackend{}
	a := New(fb, false)
	a.RemoteOps = trusted
	return a, fb
}

func TestRemoteOpsAnnouncedOnlyOnTrustedTransport(t *testing.T) {
	for _, trusted := range []bool{true, false} {
		a, _ := remoteAgent(trusted)
		h, _ := newHost(t, a)
		hello := next[protocol.Hello](h)
		if got := slices.Contains(hello.Capabilities, "exec"); got != trusted {
			t.Errorf("trusted=%v: exec announced %v (%v)", trusted, got, hello.Capabilities)
		}
		h.conn.Close()
	}
}

func TestRemoteOpsRefusedWithoutTrustedTransport(t *testing.T) {
	a, _ := remoteAgent(false)
	h, _ := newHost(t, a)
	h.send(protocol.ExecRequest{ID: 4, Command: "echo pwned", TimeoutSeconds: 5, MaxOutputBytes: 100})
	r := next[protocol.ExecResult](h)
	if r.ID != 4 || r.Error == nil || *r.Error != errUntrustedTransport || len(r.Stdout) != 0 {
		t.Fatalf("got %+v", r)
	}
}

func TestExecThroughSession(t *testing.T) {
	a, _ := remoteAgent(true)
	h, _ := newHost(t, a)
	h.send(protocol.ExecRequest{ID: 9, Command: "echo hi", TimeoutSeconds: 5, MaxOutputBytes: 100})
	r := next[protocol.ExecResult](h)
	if r.ID != 9 || r.ExitCode == nil || *r.ExitCode != 0 || string(r.Stdout) != "hi\n" {
		t.Fatalf("got %+v", r)
	}
}

func TestExecLimit(t *testing.T) {
	a, _ := remoteAgent(true)
	h, _ := newHost(t, a)
	for i := range maxExecs {
		h.send(protocol.ExecRequest{ID: uint32(i), Command: "sleep 30", TimeoutSeconds: 60, MaxOutputBytes: 10})
	}
	time.Sleep(200 * time.Millisecond)
	h.send(protocol.ExecRequest{ID: 99, Command: "echo late", TimeoutSeconds: 5, MaxOutputBytes: 10})
	r := next[protocol.ExecResult](h)
	if r.ID != 99 || r.Error == nil || !strings.Contains(*r.Error, "at once") {
		t.Fatalf("got %+v", r)
	}
	h.send(protocol.RemoteCancel{ID: 0})
	if r := next[protocol.ExecResult](h); r.ID != 0 || r.Error == nil {
		t.Fatalf("cancel: got %+v", r)
	}
}

func TestTeardownKillsRunningExec(t *testing.T) {
	a, _ := remoteAgent(true)
	h, done := newHost(t, a)
	next[protocol.Hello](h)
	h.send(protocol.ExecRequest{ID: 1, Command: "sleep 30", TimeoutSeconds: 60, MaxOutputBytes: 10})
	time.Sleep(200 * time.Millisecond)
	s := a.current()
	h.conn.Close()
	<-done
	deadline := time.Now().Add(3 * time.Second)
	for s.remote.running() > 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	if n := s.remote.running(); n != 0 {
		t.Errorf("%d commands still running after teardown", n)
	}
}

func TestFileOpsRefusedWithoutTrustedTransport(t *testing.T) {
	a, _ := remoteAgent(false)
	h, _ := newHost(t, a)
	dir := t.TempDir()
	h.send(protocol.FilePush{ID: 1, Path: dir, Name: "f", Kind: protocol.FileKindFile, Size: 1})
	if r := next[protocol.FileResult](h); r.ID != 1 || r.OK || r.Error == nil || *r.Error != errUntrustedTransport {
		t.Fatalf("push: %+v", r)
	}
	h.send(protocol.FilePull{ID: 2, Path: "/etc/hostname"})
	if r := next[protocol.FileResult](h); r.ID != 2 || r.OK {
		t.Fatalf("pull: %+v", r)
	}
	h.send(protocol.FileChunk{ID: 1, Seq: 0, Last: true, Data: []byte("x")})
	time.Sleep(100 * time.Millisecond)
	if _, err := os.Stat(filepath.Join(dir, "f")); err == nil {
		t.Error("file written over an untrusted transport")
	}
}

func TestPushThroughSession(t *testing.T) {
	a, _ := remoteAgent(true)
	h, _ := newHost(t, a)
	dir := t.TempDir()
	h.send(protocol.FilePush{ID: 3, Path: dir, Name: "f.txt", Kind: protocol.FileKindFile, Size: 5})
	h.send(protocol.FileChunk{ID: 3, Seq: 0, Data: []byte("hel")})
	h.send(protocol.FileChunk{ID: 3, Seq: 1, Last: true, Data: []byte("lo")})
	for seq := uint32(0); seq < 2; seq++ {
		if ack := next[protocol.FileAck](h); ack.ID != 3 || ack.Seq != seq {
			t.Fatalf("ack %+v", ack)
		}
	}
	if r := next[protocol.FileResult](h); r.ID != 3 || !r.OK {
		t.Fatalf("result %+v", r)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "f.txt")); string(b) != "hello" {
		t.Errorf("got %q", b)
	}
}

func TestPushErrorReported(t *testing.T) {
	a, _ := remoteAgent(true)
	h, _ := newHost(t, a)
	h.send(protocol.FilePush{ID: 4, Path: "/nonexistent/dir/x", Name: "x", Kind: protocol.FileKindFile, Size: 1})
	if r := next[protocol.FileResult](h); r.ID != 4 || r.OK || r.Error == nil {
		t.Fatalf("result %+v", r)
	}
}

func TestPartialRemovedOnTeardown(t *testing.T) {
	a, _ := remoteAgent(true)
	h, done := newHost(t, a)
	dir := t.TempDir()
	h.send(protocol.FilePush{ID: 5, Path: dir, Name: "big", Kind: protocol.FileKindFile, Size: 100})
	h.send(protocol.FileChunk{ID: 5, Seq: 0, Data: []byte("partial")})
	next[protocol.FileAck](h)
	h.conn.Close()
	<-done
	deadline := time.Now().Add(2 * time.Second)
	for {
		ents, _ := os.ReadDir(dir)
		if len(ents) == 0 {
			return
		}
		if time.Now().After(deadline) {
			t.Fatalf("left %v", ents)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func TestTransferLimit(t *testing.T) {
	a, _ := remoteAgent(true)
	h, _ := newHost(t, a)
	dir := t.TempDir()
	for i := range maxTransfers + 1 {
		h.send(protocol.FilePush{ID: uint32(10 + i), Path: dir, Name: fmt.Sprint("f", i), Kind: protocol.FileKindFile, Size: -1})
	}
	r := next[protocol.FileResult](h)
	if r.ID != uint32(10+maxTransfers) || r.OK || r.Error == nil || !strings.Contains(*r.Error, "at once") {
		t.Fatalf("got %+v", r)
	}
	h.send(protocol.RemoteCancel{ID: 10})
	time.Sleep(100 * time.Millisecond)
	if p, _ := filepath.Glob(filepath.Join(dir, ".vitrine-partial-10-*")); len(p) != 0 {
		t.Errorf("cancelled transfer left %v", p)
	}
}

func TestPullFlowControl(t *testing.T) {
	a, _ := remoteAgent(true)
	h, _ := newHost(t, a)
	f := filepath.Join(t.TempDir(), "big.bin")
	data := make([]byte, 6*protocol.MaxFileChunk+3)
	for i := range data {
		data[i] = byte(i)
	}
	os.WriteFile(f, data, 0o644)
	h.send(protocol.FilePull{ID: 7, Path: f})
	if hd := next[protocol.FileHeader](h); hd.ID != 7 || hd.Size != int64(len(data)) || hd.Kind != protocol.FileKindFile {
		t.Fatalf("header %+v", hd)
	}
	var got []byte
	for seq := uint32(0); seq < pullWindow; seq++ {
		c := next[protocol.FileChunk](h)
		if c.Seq != seq {
			t.Fatalf("seq %d want %d", c.Seq, seq)
		}
		got = append(got, c.Data...)
	}
	select {
	case m := <-h.msgs:
		if c, ok := m.(protocol.FileChunk); ok {
			t.Fatalf("chunk %d sent without an ack", c.Seq)
		}
	case <-time.After(300 * time.Millisecond):
	}
	for seq := uint32(0); ; seq++ {
		h.send(protocol.FileAck{ID: 7, Seq: seq})
		if seq+pullWindow > 6 {
			break
		}
		c := next[protocol.FileChunk](h)
		got = append(got, c.Data...)
		if c.Last {
			break
		}
	}
	if !bytes.Equal(got, data) {
		t.Errorf("got %d bytes, want %d", len(got), len(data))
	}
}
