package agent

import (
	"context"
	"sync"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
	"github.com/cioufong/vitrine/guest/linux-agent/remote"
)

// remoteCapabilities are announced when the transport is trusted (RemoteOps).
var remoteCapabilities = []string{"exec"}

// maxExecs bounds the commands one session runs at once.
const maxExecs = 4

const errUntrustedTransport = "not available over this transport"

// remoteOps tracks a session's running commands so cancel and teardown can
// stop them.
type remoteOps struct {
	mu     sync.Mutex
	execs  map[uint32]context.CancelFunc
	closed bool
}

func (r *remoteOps) running() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.execs)
}

// add registers id; it fails when the session is closing, the id is in use or
// too many commands run already.
func (r *remoteOps) add(id uint32, cancel context.CancelFunc) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	switch {
	case r.closed:
		return "the host disconnected"
	case r.execs[id] != nil:
		return "a command with this id is already running"
	case len(r.execs) >= maxExecs:
		return "too many commands at once"
	}
	if r.execs == nil {
		r.execs = map[uint32]context.CancelFunc{}
	}
	r.execs[id] = cancel
	return ""
}

func (r *remoteOps) remove(id uint32) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.execs, id)
}

func (r *remoteOps) cancel(id uint32) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if c := r.execs[id]; c != nil {
		c()
	}
}

// closeAll kills every running command (the host is gone) and refuses new ones.
func (r *remoteOps) closeAll() {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.closed = true
	for _, c := range r.execs {
		c()
	}
}

func refusedExec(id uint32, why string) protocol.ExecResult {
	return protocol.ExecResult{ID: id, Stdout: []byte{}, Stderr: []byte{}, Error: &why}
}

// startExec runs the command off the read loop and answers with its result.
func (s *session) startExec(req protocol.ExecRequest) {
	if !s.a.RemoteOps {
		s.conn.Send(refusedExec(req.ID, errUntrustedTransport))
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	if why := s.remote.add(req.ID, cancel); why != "" {
		cancel()
		s.conn.Send(refusedExec(req.ID, why))
		return
	}
	go func() {
		defer cancel()
		res := remote.Exec(ctx, req)
		s.remote.remove(req.ID)
		s.conn.Send(res)
	}()
}
