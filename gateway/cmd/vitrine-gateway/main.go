// vitrine-gateway is the only thing a VM's network adapter is connected to when the VM has a way out of
// its own. Vitrine starts one for each such VM.
//
// Standard input is a socket: Vitrine sends the settings on it as one line of JSON, and gets one line back,
// "ready" or "error: …". From then on it answers the line "granted" with the addresses the guest was told for
// allowed names and the seconds they still count, as JSON, for the gateway after a suspend. The gateway ends when it closes. Standard output is a datagram socket, one
// Ethernet frame for each datagram. Messages for people go to standard error.
package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime/debug"
	"strings"
	"syscall"
	"time"

	"github.com/cioufong/vitrine/gateway/internal/gw"
)

func main() {
	debug.SetMemoryLimit(384 << 20) // collect garbage sooner rather than grow; what is in use is limited in gw
	control := os.Stdin
	in := bufio.NewReader(control)
	line, err := in.ReadBytes('\n')
	if err != nil {
		fmt.Fprintln(os.Stderr, "vitrine-gateway: no settings; Vitrine starts this program")
		os.Exit(2)
	}
	ctx, cancel := context.WithCancel(context.Background())
	g, err := start(ctx, line)
	if err != nil {
		fmt.Fprintln(control, "error: "+strings.ReplaceAll(err.Error(), "\n", " "))
		os.Exit(1)
	}
	if _, err := fmt.Fprintln(control, "ready"); err != nil {
		os.Exit(1)
	}
	go func() {
		for { // until Vitrine closes it, or ends
			line, err := in.ReadString('\n')
			if err != nil {
				break
			}
			if line == "granted\n" {
				json.NewEncoder(control).Encode(g.Granted())
			}
		}
		cancel()
		os.Exit(0)
	}()
	if err := g.Run(); err != nil {
		fmt.Fprintln(os.Stderr, "vitrine-gateway:", err)
		os.Exit(1)
	}
}

func start(ctx context.Context, settings []byte) (*gw.Gateway, error) {
	var c gw.Config
	d := json.NewDecoder(bytes.NewReader(settings))
	d.DisallowUnknownFields() // a setting this gateway doesn't know may be a restriction
	if err := d.Decode(&c); err != nil {
		return nil, errors.New("the settings can't be read") // the details could quote a key
	}
	kind, err := syscall.GetsockoptInt(1, syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil || kind != syscall.SOCK_DGRAM {
		return nil, errors.New("standard output is not a datagram socket")
	}
	out, err := gw.NewOut(ctx, c)
	if err != nil {
		return nil, err
	}
	return gw.New(ctx, c, frames(1), out)
}

// frames is a datagram socket.
type frames int

func (f frames) Read(b []byte) (int, error) {
	for {
		n, err := syscall.Read(int(f), b)
		if err == syscall.EINTR {
			continue
		}
		if err == nil && n == 0 {
			return 0, io.EOF
		}
		return max(n, 0), err
	}
}

func (f frames) Write(b []byte) (int, error) {
	for try := 0; ; try++ {
		n, err := syscall.Write(int(f), b)
		switch {
		case err == syscall.EINTR:
		case (err == syscall.ENOBUFS || err == syscall.EAGAIN) && try < 50:
			time.Sleep(100 * time.Microsecond) // the VM is behind; losing the frame would slow TCP down more
		default:
			return max(n, 0), err
		}
	}
}
