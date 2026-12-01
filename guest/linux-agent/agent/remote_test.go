//go:build !windows

package agent

import (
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
