package agent

import (
	"context"
	"os"
	"sync"
	"sync/atomic"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
	"github.com/cioufong/vitrine/guest/linux-agent/remote"
)

// remoteCapabilities are announced when the transport is trusted (RemoteOps).
var remoteCapabilities = []string{"exec", "fileCopy"}

const (
	// maxExecs bounds the commands one session runs at once.
	maxExecs = 4
	// maxTransfers bounds the file copies (either direction) one session runs at once.
	maxTransfers = 2
	// pullWindow is how many chunks a pull sends before waiting for an ack.
	pullWindow = 4
	// pushQueue is how many received chunks may wait to be written; a host
	// that sends more without waiting for acks breaks the transfer.
	pushQueue = 2 * pullWindow
)

const errUntrustedTransport = "not available over this transport"

// remoteOps tracks a session's running commands so cancel and teardown can
// stop them.
type remoteOps struct {
	mu        sync.Mutex
	execs     map[uint32]context.CancelFunc
	transfers map[uint32]*transfer
	// jobRequests are open requests about jobs; ending one never ends a job.
	jobRequests map[uint32]context.CancelFunc
	closed      bool
}

// transfer is one running push or pull.
type transfer struct {
	cancelled  chan struct{}
	cancelOnce sync.Once
	chunks     chan protocol.FileChunk // push: received chunks, written by the transfer's goroutine
	acked      atomic.Int64            // pull: highest chunk the host has written, -1 = none
	ackWake    chan struct{}           // pull: signalled on every ack
}

func newTransfer() *transfer {
	t := &transfer{cancelled: make(chan struct{}), chunks: make(chan protocol.FileChunk, pushQueue), ackWake: make(chan struct{}, 1)}
	t.acked.Store(-1)
	return t
}

func (t *transfer) cancel() { t.cancelOnce.Do(func() { close(t.cancelled) }) }

func (r *remoteOps) addTransfer(id uint32, t *transfer) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	switch {
	case r.closed:
		return "the host disconnected"
	case r.transfers[id] != nil:
		return "a transfer with this id is already running"
	case len(r.transfers) >= maxTransfers:
		return "too many transfers at once"
	}
	if r.transfers == nil {
		r.transfers = map[uint32]*transfer{}
	}
	r.transfers[id] = t
	return ""
}

func (r *remoteOps) transfer(id uint32) *transfer {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.transfers[id]
}

func (r *remoteOps) removeTransfer(id uint32, t *transfer) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.transfers[id] == t {
		delete(r.transfers, id)
	}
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
	if t := r.transfers[id]; t != nil {
		t.cancel()
	}
	if c := r.jobRequests[id]; c != nil {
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
	for _, t := range r.transfers {
		t.cancel()
	}
	for _, c := range r.jobRequests {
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

func fileFailed(id uint32, why string) protocol.FileResult {
	return protocol.FileResult{ID: id, Error: &why}
}

func home() string {
	h, _ := os.UserHomeDir()
	return h
}

// startPush receives a file or folder; chunks reach it through pushChunk.
func (s *session) startPush(p protocol.FilePush) {
	if !s.a.RemoteOps {
		s.conn.Send(fileFailed(p.ID, errUntrustedTransport))
		return
	}
	t := newTransfer()
	if why := s.remote.addTransfer(p.ID, t); why != "" {
		s.conn.Send(fileFailed(p.ID, why))
		return
	}
	go func() {
		defer s.remote.removeTransfer(p.ID, t)
		rcv, err := remote.NewReceiver(p, home())
		if err != nil {
			s.conn.Send(fileFailed(p.ID, err.Error()))
			return
		}
		for {
			select {
			case <-t.cancelled:
				rcv.Abort()
				s.conn.Send(fileFailed(p.ID, "cancelled"))
				return
			case c := <-t.chunks:
				done, err := rcv.Write(c)
				if err != nil {
					rcv.Abort()
					s.conn.Send(fileFailed(p.ID, err.Error()))
					return
				}
				s.conn.Send(protocol.FileAck{ID: p.ID, Seq: c.Seq})
				if done {
					s.conn.Send(protocol.FileResult{ID: p.ID, OK: true, Skipped: rcv.Skipped})
					return
				}
			}
		}
	}()
}

// pushChunk hands a received chunk to its push without blocking the read loop.
func (s *session) pushChunk(c protocol.FileChunk) {
	t := s.remote.transfer(c.ID)
	if t == nil {
		return // after a failure or cancel, or never accepted
	}
	select {
	case t.chunks <- c:
	default:
		t.cancel() // the host ignored flow control
	}
}

// ack records the host's progress on a pull.
func (s *session) ack(a protocol.FileAck) {
	t := s.remote.transfer(a.ID)
	if t == nil {
		return
	}
	for {
		cur := t.acked.Load()
		if int64(a.Seq) <= cur || t.acked.CompareAndSwap(cur, int64(a.Seq)) {
			break
		}
	}
	select {
	case t.ackWake <- struct{}{}:
	default:
	}
}

// startPull sends a file or folder, at most pullWindow chunks ahead of the host's acks.
func (s *session) startPull(p protocol.FilePull) {
	if !s.a.RemoteOps {
		s.conn.Send(fileFailed(p.ID, errUntrustedTransport))
		return
	}
	t := newTransfer()
	if why := s.remote.addTransfer(p.ID, t); why != "" {
		s.conn.Send(fileFailed(p.ID, why))
		return
	}
	go func() {
		defer s.remote.removeTransfer(p.ID, t)
		header, next, closeFn, err := remote.NewSender(p, home())
		if err != nil {
			s.conn.Send(fileFailed(p.ID, err.Error()))
			return
		}
		defer closeFn()
		if !s.conn.Send(header) {
			return
		}
		for seq := int64(0); ; seq++ {
			for seq-t.acked.Load() > pullWindow {
				select {
				case <-t.cancelled:
					return
				case <-t.ackWake:
				}
			}
			select {
			case <-t.cancelled:
				return
			default:
			}
			c, err := next()
			if err != nil {
				s.conn.Send(fileFailed(p.ID, err.Error()))
				return
			}
			if !s.conn.Send(c) || c.Last {
				return
			}
		}
	}()
}
