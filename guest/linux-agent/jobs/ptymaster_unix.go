//go:build !windows

package jobs

import (
	"errors"
	"io"
	"os"
	"sync"

	"golang.org/x/sys/unix"
)

// ptyMaster is the supervisor's end of a terminal. It can be hung up while
// others read and write it, which is all that ends a program of another user
// (sudo): no signal of ours reaches that.
type ptyMaster struct {
	mu     sync.Mutex // the descriptor, against its end
	fd     int
	closed bool
}

func newMaster(fd int) (*ptyMaster, error) { return &ptyMaster{fd: fd}, unix.SetNonblock(fd, true) }

// with calls f with the descriptor, unless it is closed.
func (m *ptyMaster) with(f func(fd int) (int, error)) (int, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return 0, os.ErrClosed
	}
	return f(m.fd)
}

// retry calls f until it doesn't have to wait. The wait is short, to see a hangup.
func (m *ptyMaster) retry(events int16, f func(fd int) (int, error)) (int, error) {
	for {
		n, err := m.with(f)
		if !errors.Is(err, unix.EAGAIN) && !errors.Is(err, unix.EINTR) {
			return max(n, 0), err
		}
		unix.Poll([]unix.PollFd{{Fd: int32(m.fd), Events: events}}, 100)
	}
}

func (m *ptyMaster) Read(p []byte) (int, error) {
	n, err := m.retry(unix.POLLIN, func(fd int) (int, error) { return unix.Read(fd, p) })
	if n == 0 && err == nil {
		err = io.EOF
	}
	return n, err
}

func (m *ptyMaster) Write(p []byte) (int, error) {
	done := 0
	for done < len(p) {
		n, err := m.retry(unix.POLLOUT, func(fd int) (int, error) { return unix.Write(fd, p[done:]) })
		if err != nil {
			return done, err
		}
		done += n
	}
	return done, nil
}

func (m *ptyMaster) Close() error {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		return nil
	}
	m.closed = true
	return unix.Close(m.fd)
}
