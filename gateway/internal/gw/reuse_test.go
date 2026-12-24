package gw

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

// Many short connections, each closed by the far end first, as a web server without keep-alive does.
func TestManyShortConnections(t *testing.T) {
	_, w, _ := server(t)
	g := bootRoute(t, Config{Route: "wireguard", WireGuard: &w})
	g.stack.SetPortRange(20000, 20250) // so that they come again soon
	slow := 0
	for i := range 300 {
		start := time.Now()
		c, err := g.dial(site + ":80")
		if err != nil {
			t.Log(i, err)
			slow++
			continue
		}
		c.SetDeadline(time.Now().Add(3 * time.Second))
		if b, err := io.ReadAll(c); string(b) != "bye" {
			t.Log(i, string(b), err)
			slow++
		}
		c.Close()
		if d := time.Since(start); d > 2500*time.Millisecond {
			t.Log(i, d)
			slow++
		}
	}
	if slow > 0 {
		t.Error(slow, "slow or failed")
	}
}

func bye(c net.Conn) { c.Write([]byte("bye")); c.Close() }

// left is how many connections a stack still has in memory, not counting those that only wait out their time.
func left(s *stack.Stack) (n int) {
	for _, e := range append(s.RegisteredEndpoints(), s.CleanupEndpoints()...) {
		if ep, ok := e.(tcpip.Endpoint); ok {
			switch tcp.EndpointState(ep.State()) {
			case tcp.StateListen, tcp.StateClose, tcp.StateError, tcp.StateTimeWait, tcp.StateInitial, tcp.StateBound:
			default:
				n++
			}
		}
	}
	return
}

type page struct{ *internet }

func (page) Dial(context.Context, string, netip.AddrPort) (net.Conn, error) {
	a, b := net.Pipe()
	go func() { b.Write(make([]byte, 200<<10)); b.Close() }()
	return halfClosing{a}, nil
}

type halfClosing struct{ net.Conn }

func (halfClosing) CloseWrite() error { return nil }

// A guest that says it is done, and never takes what a site sent, keeps its place until the memory is free again.
func TestConnectionsThatNeverEnd(t *testing.T) {
	g := boot(t, listed)
	g.g.out = page{g.net}
	g.g.linger = 3 * time.Second
	small := tcpip.TCPReceiveBufferSizeRangeOption{Min: 1, Default: 4096, Max: 4096}
	g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &small)
	g.ask("10.88.0.1:53", "example.com", dnsmessage.TypeA)
	const n = 40
	for range n {
		c, err := g.dial("93.184.216.34:443")
		if err != nil {
			t.Fatal(err)
		}
		c.(*gonet.TCPConn).CloseWrite()
	}
	time.Sleep(time.Second)
	if used, kept := len(g.g.tcpSlots), left(g.g.stack); used < n || kept < n {
		t.Errorf("%d places used, %d connections in memory; want %d", used, kept, n)
	}
	for limit := time.Now().Add(15 * time.Second); len(g.g.tcpSlots)+left(g.g.stack) > 0; time.Sleep(100 * time.Millisecond) {
		if time.Now().After(limit) {
			t.Fatalf("%d places used, %d connections in memory", len(g.g.tcpSlots), left(g.g.stack))
		}
	}
}

// The same at the other end of the tunnel: a server that is done, and takes nothing.
func TestTunnelConnectionsThatNeverEnd(t *testing.T) {
	_, w, _ := server(t)
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	out, err := NewOut(ctx, Config{MAC: testMAC, Route: "wireguard", WireGuard: &w})
	if err != nil {
		t.Fatal(err)
	}
	g := bootVia(t, Config{MAC: testMAC, Route: "wireguard", WireGuard: &w}, out)
	g.g.linger = 2 * time.Second
	far := out.(*tunnel).net.stack
	const n = 10
	for range n {
		c, err := g.dial(site + ":9")
		if err != nil {
			t.Fatal(err)
		}
		go func() { c.Write(make([]byte, 1000<<10)); c.Close() }()
	}
	// Some of them never get rid of everything, and stay open. The others must be gone before their places are free.
	time.Sleep(time.Second)
	for limit := time.Now().Add(10 * time.Second); ; time.Sleep(100 * time.Millisecond) {
		kept, used := left(far), len(g.g.tcpSlots)
		if used < n && kept <= used {
			return
		}
		if time.Now().After(limit) {
			t.Fatalf("%d places used, %d connections in memory", used, kept)
		}
	}
}

// WireGuard sends to where the last answer came from. When nothing comes from there any more, the saved address counts.
func TestTunnelReturnsToItsServer(t *testing.T) {
	_, w, _ := server(t)
	tun, n, err := netstack.CreateNetTUN([]netip.Addr{w.Address}, nil, 1420)
	if err != nil {
		t.Fatal(err)
	}
	d := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	t.Cleanup(d.Close)
	if err := d.IpcSet(fmt.Sprintf("private_key=%s\npublic_key=%s\npreshared_key=%s\nallowed_ip=0.0.0.0/0\n",
		hexOf(w.PrivateKey), hexOf(w.PublicKey), hexOf(w.PresharedKey))); err != nil {
		t.Fatal(err)
	}
	if err := d.Up(); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	go follow(ctx, d, hexOf(w.PublicKey), w.Endpoint, 500*time.Millisecond, 100*time.Millisecond)
	visit := func() error {
		ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
		defer cancel()
		c, err := n.DialContextTCPAddrPort(ctx, netip.MustParseAddrPort(site+":443"))
		if err == nil {
			c.Close()
		}
		return err
	}
	time.Sleep(200 * time.Millisecond)
	if err := visit(); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	if err := d.IpcSet(fmt.Sprintf("public_key=%s\nupdate_only=true\nendpoint=127.0.0.1:9\n", hexOf(w.PublicKey))); err != nil {
		t.Fatal(err)
	}
	if err := visit(); err != nil {
		t.Fatal("the tunnel stayed at the address that is gone:", err)
	}
}
