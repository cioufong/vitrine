//go:build !windows

package main

import (
	"os"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/agent"
	"github.com/cioufong/vitrine/guest/linux-agent/headless"
	"github.com/cioufong/vitrine/guest/linux-agent/x11"
)

const (
	defaultCommandKey = "super"
	autoResizeDefault = true
	// How often an agent without a desktop looks for one.
	desktopPollInterval = 3 * time.Second
)

func defaultLogPath() string { return "" } // stderr → journald

func openX11(o backendOptions, logf func(string, ...any)) (*x11.Backend, error) {
	return x11.Open(x11.Options{Display: o.display, Scale: o.scale, CommandMode: o.mode, Logf: logf})
}

// openBackend connects to the desktop. With o.headless it returns a backend without one if there is none; the agent
// then ends as soon as that changes, and its service starts it again with the right one.
func openBackend(o backendOptions) (platformBackend, error) {
	waiting := false
	for {
		b, err := openX11(o, logf)
		if err == nil {
			go func() {
				<-b.Lost()
				fatalf("the X server is gone")
			}()
			return b, nil
		}
		if !o.headless || !headless.Allowed("/etc/vitrine-agent.uid", os.Getuid()) {
			return nil, err
		}
		if !desktopOfAnother() {
			logf("running without a desktop: %v", err)
			go endWithDesktop(o)
			return headless.Backend{}, nil
		}
		if !waiting {
			logf("another account is logged in to the desktop; its agent talks to the host")
			waiting = true
		}
		time.Sleep(desktopPollInterval)
	}
}

func desktopOfAnother() bool { return headless.DesktopOfAnother("/run/systemd", os.Getuid()) }

func endWithDesktop(o backendOptions) {
	for {
		time.Sleep(desktopPollInterval)
		if b, err := openX11(o, func(string, ...any) {}); err == nil {
			b.Close()
			fatalf("there is a desktop now")
		}
		if desktopOfAnother() {
			fatalf("another account logged in to the desktop")
		}
	}
}

func autoTransport(a *agent.Agent, port uint32) { vsockOrSerial(a, port) }

// tcpPeerAllowed: --tcp on Linux is for development and accepts any peer.
var tcpPeerAllowed func(remote string) bool

// setupAuth: vsock and virtio-serial are only reachable from the host.
func setupAuth(*agent.Agent) {}
