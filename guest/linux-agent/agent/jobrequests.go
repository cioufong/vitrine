package agent

import (
	"context"

	"github.com/cioufong/vitrine/guest/linux-agent/jobs"
	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// maxJobRequests bounds the job requests one session has open. Every open
// terminal has a read that waits, and more than one window may show it.
const maxJobRequests = 64

// startJobRequest answers off the read loop. The end of the session ends a
// wait, never a job.
func (s *session) startJobRequest(req protocol.JobRequest) {
	refuse := func(why string) {
		s.conn.Send(protocol.JobResult{ID: req.ID, Jobs: []protocol.JobInfo{}, Output: []byte{}, Error: &why})
	}
	if !s.a.RemoteOps {
		refuse(errUntrustedTransport)
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	if why := s.remote.addJobRequest(req.ID, cancel); why != "" {
		cancel()
		refuse(why)
		return
	}
	go func() {
		defer cancel()
		res := jobs.Handle(ctx, req)
		s.remote.removeJobRequest(req.ID)
		s.conn.Send(res)
	}()
}

func (r *remoteOps) addJobRequest(id uint32, cancel context.CancelFunc) string {
	r.mu.Lock()
	defer r.mu.Unlock()
	switch {
	case r.closed:
		return "the host disconnected"
	case r.jobRequests[id] != nil:
		return "a request with this id is already open"
	case len(r.jobRequests) >= maxJobRequests:
		return "too many job requests at once"
	}
	if r.jobRequests == nil {
		r.jobRequests = map[uint32]context.CancelFunc{}
	}
	r.jobRequests[id] = cancel
	return ""
}

func (r *remoteOps) removeJobRequest(id uint32) {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.jobRequests, id)
}
