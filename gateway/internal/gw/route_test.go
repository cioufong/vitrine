package gw

import (
	"context"
	"crypto/ecdh"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
	"golang.zx2c4.com/wireguard/tun/netstack"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

const (
	site    = "93.184.216.34"
	siteDNS = "10.64.0.1" // private: only the gateway asks it, never the guest
)

var hosts = map[string][]string{"example.com.": {site}, "other.net.": {site}, "lan.example.com.": {"192.168.1.1"}}

// far is what is at the other end of a tunnel or proxy.
type far struct {
	mu    sync.Mutex
	asked []string
}

func (f *far) seen() string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return strings.Join(f.asked, ",")
}

func (f *far) reply(q []byte, cut bool) []byte {
	var m dnsmessage.Message
	if m.Unpack(q) != nil {
		return nil
	}
	name := m.Questions[0].Name
	f.mu.Lock()
	f.asked = append(f.asked, name.String())
	f.mu.Unlock()
	m.Response = true
	list, ok := hosts[name.String()]
	if !ok {
		m.RCode = dnsmessage.RCodeNameError
	}
	if cut {
		m.Truncated = true
		list = nil
	}
	for _, a := range list {
		m.Answers = append(m.Answers, dnsmessage.Resource{Header: dnsmessage.ResourceHeader{Name: name, Class: dnsmessage.ClassINET},
			Body: &dnsmessage.AResource{A: netip.MustParseAddr(a).As4()}})
	}
	b, _ := m.Pack()
	return b
}

func (f *far) dnsStream(c net.Conn) {
	defer c.Close()
	var size [2]byte
	if _, err := io.ReadFull(c, size[:]); err != nil {
		return
	}
	q := make([]byte, binary.BigEndian.Uint16(size[:]))
	io.ReadFull(c, q)
	r := f.reply(q, false)
	c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(r))), r...))
}

func echo(c net.Conn) {
	io.Copy(c, c)
	c.Close()
}

func serve(l net.Listener, one func(net.Conn)) {
	for {
		c, err := l.Accept()
		if err != nil {
			return
		}
		go one(c)
	}
}

func pair(t *testing.T) (private, public string) {
	k, err := ecdh.X25519().GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(k.Bytes()), base64.StdEncoding.EncodeToString(k.PublicKey().Bytes())
}

func hexOf(s string) string {
	b, _ := base64.StdEncoding.DecodeString(s)
	return hex.EncodeToString(b)
}

// server is a WireGuard server with a DNS server and one site behind it. Its DNS cuts every answer over UDP short.
func server(t *testing.T) (*far, WireGuard, *device.Device) {
	f := &far{}
	private, public := pair(t)
	clientPrivate, clientPublic := pair(t)
	preshared, _ := pair(t)
	tun, n, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr(siteDNS), netip.MustParseAddr(site)}, nil, 1420)
	if err != nil {
		t.Fatal(err)
	}
	d := device.NewDevice(tun, conn.NewDefaultBind(), device.NewLogger(device.LogLevelSilent, ""))
	t.Cleanup(d.Close)
	if err := d.IpcSet(fmt.Sprintf("private_key=%s\npublic_key=%s\npreshared_key=%s\nallowed_ip=10.9.0.2/32\n",
		hexOf(private), hexOf(clientPublic), hexOf(preshared))); err != nil {
		t.Fatal(err)
	}
	if err := d.Up(); err != nil {
		t.Fatal(err)
	}
	get, _ := d.IpcGet()
	var port string
	for _, l := range strings.Split(get, "\n") {
		if v, ok := strings.CutPrefix(l, "listen_port="); ok {
			port = v
		}
	}
	names, err := n.ListenUDPAddrPort(netip.MustParseAddrPort(siteDNS + ":53"))
	if err != nil {
		t.Fatal(err)
	}
	go func() {
		b := make([]byte, 2000)
		for {
			k, from, err := names.ReadFrom(b)
			if err != nil {
				return
			}
			names.WriteTo(f.reply(b[:k], true), from)
		}
	}()
	namesTCP, err := n.ListenTCPAddrPort(netip.MustParseAddrPort(siteDNS + ":53"))
	if err != nil {
		t.Fatal(err)
	}
	go serve(namesTCP, f.dnsStream)
	web, err := n.ListenTCPAddrPort(netip.MustParseAddrPort(site + ":443"))
	if err != nil {
		t.Fatal(err)
	}
	go serve(web, echo)
	short, err := n.ListenTCPAddrPort(netip.MustParseAddrPort(site + ":80"))
	if err != nil {
		t.Fatal(err)
	}
	go serve(short, bye)
	done, err := n.ListenTCPAddrPort(netip.MustParseAddrPort(site + ":9"))
	if err != nil {
		t.Fatal(err)
	}
	stop := make(chan struct{})
	t.Cleanup(func() { close(stop) })
	go serve(done, func(c net.Conn) { c.(*gonet.TCPConn).CloseWrite(); <-stop })
	flood, err := n.ListenTCPAddrPort(netip.MustParseAddrPort(site + ":19"))
	if err != nil {
		t.Fatal(err)
	}
	go serve(flood, func(c net.Conn) {
		for b := make([]byte, 65536); ; {
			if _, err := c.Write(b); err != nil {
				return
			}
		}
	})
	return f, WireGuard{PrivateKey: clientPrivate, Address: netip.MustParseAddr("10.9.0.2"), DNS: []netip.Addr{netip.MustParseAddr(siteDNS)},
		PublicKey: public, PresharedKey: preshared, Endpoint: "127.0.0.1:" + port}, d
}

func bootRoute(t *testing.T, c Config) *guest {
	t.Helper()
	c.MAC = testMAC
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	out, err := NewOut(ctx, c)
	if err != nil {
		t.Fatal(err)
	}
	return bootVia(t, c, out)
}

// visits looks a site up and talks to it, and tries what must stay refused.
func visits(t *testing.T, g *guest) {
	t.Helper()
	if code, a := g.ask("8.8.8.8:53", "example.com", dnsmessage.TypeA); code != 0 || strings.Join(a, ",") != site {
		t.Fatal(code, a)
	}
	c, err := g.dial(site + ":443")
	if err != nil {
		t.Fatal(err)
	}
	echoes(t, c, 1<<20)
	if code, _ := g.ask("10.88.0.1:53", "missing.net", dnsmessage.TypeA); code != dnsmessage.RCodeNameError {
		t.Error(code)
	}
	if code, a := g.ask("10.88.0.1:53", "lan.example.com", dnsmessage.TypeA); code != 0 || a != nil {
		t.Error("a private address was handed out:", code, a)
	}
	for _, to := range []string{"192.168.1.1:80", siteDNS + ":443", "20.30.40.50:80", "10.88.0.1:80"} {
		g.refused(to)
	}
}

func TestTunnel(t *testing.T) {
	f, w, d := server(t)
	g := bootRoute(t, Config{Route: "wireguard", WireGuard: &w})
	visits(t, g)
	if !strings.HasPrefix(f.seen(), "example.com.,example.com.,missing.net.") {
		t.Error(f.seen())
	}

	// The server goes: nothing takes the tunnel's place.
	d.Close()
	if code, _ := g.ask("10.88.0.1:53", "missing.net", dnsmessage.TypeAAAA); code != 0 {
		t.Error(code)
	}
	if c, err := g.dial(site + ":443"); err == nil {
		c.Close()
		t.Error("connected without the tunnel")
	}
	if asked, dialed := g.net.seen(); asked != "" || dialed != "" {
		t.Error("went another way:", asked, dialed)
	}
}

func TestTunnelToAllowedSitesOnly(t *testing.T) {
	f, w, _ := server(t)
	g := bootRoute(t, Config{Route: "wireguard", WireGuard: &w, Allow: []string{"example.com"}})
	g.refused(site + ":443") // not looked up yet
	if code, _ := g.ask("10.88.0.1:53", "other.net", dnsmessage.TypeA); code != dnsmessage.RCodeNameError || f.seen() != "" {
		t.Fatal(code, f.seen())
	}
	if code, a := g.ask("10.88.0.1:53", "example.com", dnsmessage.TypeA); code != 0 || len(a) != 1 {
		t.Fatal(code, a)
	}
	c, err := g.dial(site + ":443")
	if err != nil {
		t.Fatal(err)
	}
	echoes(t, c, 1000)
}

// socks is a proxy that knows one user, and where a few addresses are.
func socks(t *testing.T, f *far) string {
	l, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	go serve(l, func(c net.Conn) {
		b := make([]byte, 600)
		read := func(n int) []byte { io.ReadFull(c, b[:n]); return b[:n] }
		read(int(read(2)[1]))
		c.Write([]byte{5, 2})
		user := string(read(int(read(2)[1])))
		password := string(read(int(read(1)[0])))
		if user != "ann" || password != "secret" {
			c.Write([]byte{1, 1})
			c.Close()
			return
		}
		c.Write([]byte{1, 0})
		q := read(10)
		to := netip.AddrPortFrom(netip.AddrFrom4([4]byte(q[4:8])), binary.BigEndian.Uint16(q[8:]))
		answer := byte(0)
		if q[3] != 1 || to.String() != site+":443" && to.String() != "9.9.9.9:53" {
			answer = 5
		}
		c.Write([]byte{5, answer, 0, 1, 0, 0, 0, 0, 0, 0})
		switch {
		case answer != 0:
			c.Close()
		case to.Port() == 53:
			f.dnsStream(c)
		default:
			echo(c)
		}
	})
	return l.Addr().String()
}

func TestProxy(t *testing.T) {
	f := &far{}
	s := SOCKS5{Server: socks(t, f), Username: "ann", Password: "secret", DNS: netip.MustParseAddr("9.9.9.9")}
	g := bootRoute(t, Config{Route: "socks5", SOCKS5: &s})
	visits(t, g)
	g.refused("1.2.3.4:80") // the proxy says no
	// UDP gets "port unreachable" at once, so that programs turn to TCP.
	to := full(site + ":443")
	u, err := gonet.DialUDP(g.stack, nil, &to, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer u.Close()
	u.Write([]byte("datagram"))
	time.Sleep(200 * time.Millisecond)
	if n := g.g.stack.Stats().ICMP.V4.PacketsSent.DstUnreachable.Value(); n != 1 {
		t.Error("UDP was not refused:", n)
	}
	if asked, dialed := g.net.seen(); asked != "" || dialed != "" {
		t.Error("went another way:", asked, dialed)
	}

	s.Password = "wrong"
	g = bootRoute(t, Config{Route: "socks5", SOCKS5: &s})
	if code, _ := g.ask("10.88.0.1:53", "example.com", dnsmessage.TypeA); code != dnsmessage.RCodeServerFailure {
		t.Error(code)
	}
	g.refused(site + ":443")
}

func TestBadRoutes(t *testing.T) {
	private, public := pair(t)
	good := WireGuard{PrivateKey: private, PublicKey: public, Address: netip.MustParseAddr("10.9.0.2"),
		DNS: []netip.Addr{netip.MustParseAddr("10.64.0.1")}, Endpoint: "127.0.0.1:51820"}
	proxy := SOCKS5{Server: "127.0.0.1:1080", DNS: netip.MustParseAddr("9.9.9.9")}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	for _, c := range []Config{{Route: "wireguard", WireGuard: &good}, {Route: "socks5", SOCKS5: &proxy}, {Route: "offline"}, {Route: "allowlist"}} {
		if _, err := NewOut(ctx, c); err != nil {
			t.Error(c.Route, err)
		}
	}
	bad := func(what string, c Config) {
		t.Helper()
		_, err := NewOut(ctx, c)
		if err == nil {
			t.Error("taken:", what)
		} else if strings.Contains(err.Error(), private) || strings.Contains(err.Error(), "hunter2") {
			t.Error("tells a secret:", err)
		}
	}
	tunnel := func(what string, change func(*WireGuard)) {
		w := good
		change(&w)
		bad(what, Config{Route: "wireguard", WireGuard: &w})
	}
	tunnel("no key", func(w *WireGuard) { w.PrivateKey = "" })
	tunnel("a short key", func(w *WireGuard) { w.PrivateKey = private[4:] })
	tunnel("lines in a key", func(w *WireGuard) { w.PublicKey = public + "\nallowed_ip=::/0" })
	tunnel("a bad preshared key", func(w *WireGuard) { w.PresharedKey = "x" })
	tunnel("no DNS", func(w *WireGuard) { w.DNS = nil })
	tunnel("DNS over IPv6", func(w *WireGuard) { w.DNS = []netip.Addr{netip.MustParseAddr("::1")} })
	tunnel("no address", func(w *WireGuard) { w.Address = netip.Addr{} })
	tunnel("no port", func(w *WireGuard) { w.Endpoint = "vpn.example.com" })
	tunnel("lines in the server", func(w *WireGuard) { w.Endpoint = "a\nb:1" })
	tunnel("MTU", func(w *WireGuard) { w.MTU = 100 })
	bad("a user without a password", Config{Route: "socks5", SOCKS5: &SOCKS5{Server: "127.0.0.1:1", Username: "hunter2", DNS: proxy.DNS}})
	bad("a proxy without DNS", Config{Route: "socks5", SOCKS5: &SOCKS5{Server: "127.0.0.1:1"}})
	bad("no tunnel settings", Config{Route: "wireguard"})
	bad("settings of another route", Config{Route: "allowlist", WireGuard: &good})
	bad("no route", Config{})
	if _, err := New(ctx, Config{MAC: testMAC, Route: "wireguard", Allow: []string{}}, wire{}, nowhere{}); err == nil {
		t.Error("an empty list was taken for no list")
	}
}

func TestLookupTimesOut(t *testing.T) {
	a, b := net.Pipe()
	defer b.Close()
	go io.Copy(io.Discard, b)
	start := time.Now()
	_, err := lookupVia(context.Background(), func(context.Context, string, netip.AddrPort) (net.Conn, error) { return a, nil }, "udp4",
		netip.MustParseAddrPort("9.9.9.9:53"), "example.com")
	if err == nil || time.Since(start) > 2*dnsTry {
		t.Fatal(err, time.Since(start))
	}
}

// Both ends work for the attacker: the server floods, and nobody reads.
func TestMemoryOfTunnelsNobodyReads(t *testing.T) {
	_, w, _ := server(t)
	g := bootRoute(t, Config{Route: "wireguard", WireGuard: &w})
	small := tcpip.TCPReceiveBufferSizeRangeOption{Min: 1, Default: 4096, Max: 4096}
	g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &small)
	heap := func() int {
		var m runtime.MemStats
		runtime.GC()
		runtime.ReadMemStats(&m)
		return int(m.HeapAlloc >> 10)
	}
	first, err := g.dial(site + ":19")
	if err != nil {
		t.Fatal(err)
	}
	defer first.Close()
	before := heap()
	const n = 20
	for range n {
		if _, err := g.dial(site + ":19"); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(2 * time.Second)
	// The server's own send buffers, up to 4 MiB each, are in this process too.
	if each := (heap() - before) / n; each > 6<<10 {
		t.Fatalf("%d KiB for each connection", each)
	} else {
		t.Logf("%d KiB for each connection, the server's end included", each)
	}
}
