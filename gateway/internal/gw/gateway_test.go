package gw

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"runtime"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

const testMAC = "52:54:00:aa:bb:cc"

var guestMAC = [6]byte{0x52, 0x54, 0, 0xaa, 0xbb, 0xcc}

// wire carries frames between the gateway and the test's guest.
type wire struct{ in, out chan []byte }

func (w wire) Read(b []byte) (int, error) {
	f, ok := <-w.in
	if !ok {
		return 0, io.EOF
	}
	return copy(b, f), nil
}

func (w wire) Write(b []byte) (int, error) {
	select {
	case w.out <- append([]byte(nil), b...):
	default:
	}
	return len(b), nil
}

// internet is a pretend one: names with addresses, all of them served by servers of the test.
type internet struct {
	names map[string][]string
	tcp   string
	udp   string

	mu     sync.Mutex
	asked  []string
	dialed []string
}

func (i *internet) Lookup(_ context.Context, name string) ([]netip.Addr, error) {
	i.mu.Lock()
	defer i.mu.Unlock()
	i.asked = append(i.asked, name)
	if name == "broken.example.com" {
		return nil, errors.New("no server")
	}
	list, ok := i.names[name]
	if !ok {
		return nil, &net.DNSError{IsNotFound: true}
	}
	var out []netip.Addr
	for _, a := range list {
		out = append(out, netip.MustParseAddr(a))
	}
	return out, nil
}

func (i *internet) Dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error) {
	i.mu.Lock()
	i.dialed = append(i.dialed, network+" "+to.String())
	i.mu.Unlock()
	var d net.Dialer
	if network == "udp4" {
		return d.DialContext(ctx, network, i.udp)
	}
	return d.DialContext(ctx, network, i.tcp)
}

func (i *internet) seen() (asked, dialed string) {
	i.mu.Lock()
	defer i.mu.Unlock()
	return strings.Join(i.asked, ","), strings.Join(i.dialed, ",")
}

type guest struct {
	t     *testing.T
	stack *stack.Stack
	g     *Gateway
	net   *internet
	wire  wire
}

// boot starts a gateway and a guest with an address, as after DHCP.
func boot(t *testing.T, c Config) *guest { return bootVia(t, c, nil) }

// bootVia has the gateway use out, or without one a pretend internet.
func bootVia(t *testing.T, c Config, out Out) *guest {
	t.Helper()
	echo, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { echo.Close() })
	go func() {
		for {
			c, err := echo.Accept()
			if err != nil {
				return
			}
			go func() { io.Copy(c, c); c.Close() }()
		}
	}()
	datagrams, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { datagrams.Close() })
	go func() {
		b := make([]byte, 2048)
		for {
			n, from, err := datagrams.ReadFrom(b)
			if err != nil {
				return
			}
			datagrams.WriteTo(b[:n], from)
		}
	}()
	in := &internet{tcp: echo.Addr().String(), udp: datagrams.LocalAddr().String(), names: map[string][]string{
		"example.com":     {"93.184.216.34"},
		"www.example.org": {"93.184.216.35"},
		"rebind.example.org": {"192.168.1.1", "127.0.0.1", "100.64.0.1", "169.254.169.254", "198.18.0.1",
			"8.8.4.4", "::ffff:10.0.0.1"},
		"lan.example.org": {"20.30.40.50"},
		"other.net":       {"93.184.216.36"},
	}}
	c.MAC = testMAC
	ctx, cancel := context.WithCancel(context.Background())
	w := wire{make(chan []byte, 4096), make(chan []byte, 4096)}
	if out == nil {
		out = in
	}
	g, err := New(ctx, c, w, out)
	if err != nil {
		cancel()
		t.Fatal(err)
	}
	g.macNetworks = func() ([]netip.Prefix, error) { return []netip.Prefix{netip.MustParsePrefix("20.30.40.0/24")}, nil }
	go g.Run()

	link := channel.New(1024, maxFrame, tcpip.LinkAddress(guestMAC[:]))
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
	})
	if e := s.CreateNIC(1, ethernet.New(link)); e != nil {
		t.Fatal(e)
	}
	s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: tcpip.AddressWithPrefix{
		Address: tcpip.AddrFrom4(guestIP.As4()), PrefixLen: 24}}, stack.AddressProperties{})
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, Gateway: tcpip.AddrFrom4(gatewayIP.As4()), NIC: 1}})
	go func() {
		for {
			p := link.ReadContext(ctx)
			if p == nil {
				return
			}
			b := p.ToView().ToSlice()
			p.DecRef()
			select {
			case w.in <- b:
			case <-ctx.Done():
			}
		}
	}()
	go func() {
		for {
			select {
			case f := <-w.out:
				p := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(f)})
				link.InjectInbound(0, p)
				p.DecRef()
			case <-ctx.Done():
				return
			}
		}
	}()
	t.Cleanup(cancel)
	return &guest{t, s, g, in, w}
}

func full(a string) tcpip.FullAddress {
	p := netip.MustParseAddrPort(a)
	return tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(p.Addr().As4()), Port: p.Port()}
}

func (g *guest) dial(to string) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	return gonet.DialContextTCP(ctx, g.stack, full(to), ipv4.ProtocolNumber)
}

func (g *guest) ask(server, name string, kind dnsmessage.Type) (dnsmessage.RCode, []string) {
	g.t.Helper()
	to := full(server)
	c, err := gonet.DialUDP(g.stack, nil, &to, ipv4.ProtocolNumber)
	if err != nil {
		g.t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	c.Write(question(g.t, name, kind))
	b := make([]byte, 2048)
	n, err := c.Read(b)
	if err != nil {
		g.t.Fatalf("%s: %v", name, err)
	}
	return answers(g.t, b[:n])
}

func question(t *testing.T, name string, kind dnsmessage.Type) []byte {
	m := dnsmessage.Message{Header: dnsmessage.Header{ID: 7, RecursionDesired: true},
		Questions: []dnsmessage.Question{{Name: dnsmessage.MustNewName(name + "."), Type: kind, Class: dnsmessage.ClassINET}}}
	b, err := m.Pack()
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func answers(t *testing.T, b []byte) (dnsmessage.RCode, []string) {
	var m dnsmessage.Message
	if err := m.Unpack(b); err != nil || m.ID != 7 || !m.Response {
		t.Fatalf("bad answer: %v %+v", err, m)
	}
	var out []string
	for _, a := range m.Answers {
		out = append(out, netip.AddrFrom4(a.Body.(*dnsmessage.AResource).A).String())
	}
	return m.RCode, out
}

func echoes(t *testing.T, c net.Conn, size int) {
	t.Helper()
	c.SetDeadline(time.Now().Add(20 * time.Second))
	sent := strings.Repeat("vitrine!", size/8)
	go func() {
		io.WriteString(c, sent)
		c.(*gonet.TCPConn).CloseWrite()
	}()
	got, err := io.ReadAll(c)
	if err != nil || string(got) != sent {
		t.Fatalf("got %d of %d bytes back: %v", len(got), len(sent), err)
	}
}

var listed = Config{Route: "allowlist", Allow: []string{"example.com", "*.example.org", "broken.example.com"}}

func TestAllowedSite(t *testing.T) {
	g := boot(t, listed)
	// Any server's address is answered here, also one typed into the guest.
	for _, server := range []string{"10.88.0.1:53", "8.8.8.8:53"} {
		if code, a := g.ask(server, "Example.COM", dnsmessage.TypeA); code != 0 || strings.Join(a, ",") != "93.184.216.34" {
			t.Fatal(server, code, a)
		}
	}
	c, err := g.dial("93.184.216.34:443")
	if err != nil {
		t.Fatal(err)
	}
	echoes(t, c, 4<<20)
	c.Close()

	to := full("93.184.216.34:443")
	u, err := gonet.DialUDP(g.stack, nil, &to, ipv4.ProtocolNumber)
	if err != nil {
		t.Fatal(err)
	}
	defer u.Close()
	u.SetDeadline(time.Now().Add(3 * time.Second))
	u.Write([]byte("datagram"))
	b := make([]byte, 100)
	if n, err := u.Read(b); err != nil || string(b[:n]) != "datagram" {
		t.Fatal(string(b[:n]), err)
	}
	if _, dialed := g.net.seen(); dialed != "tcp4 93.184.216.34:443,udp4 93.184.216.34:443" {
		t.Fatal(dialed)
	}
}

func TestDNSOverTCP(t *testing.T) {
	g := boot(t, listed)
	c, err := g.dial("1.1.1.1:53")
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(3 * time.Second))
	q := question(t, "a.b.example.org", dnsmessage.TypeA)
	c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(q))), q...))
	var size [2]byte
	io.ReadFull(c, size[:])
	m := make([]byte, binary.BigEndian.Uint16(size[:]))
	io.ReadFull(c, m)
	if code, _ := answers(t, m); code != dnsmessage.RCodeNameError {
		t.Fatal(code)
	}
	if asked, _ := g.net.seen(); asked != "a.b.example.org" {
		t.Fatal(asked)
	}
}

func TestOtherNamesAreNotLookedUp(t *testing.T) {
	g := boot(t, listed)
	for _, name := range []string{"other.net", "secret.other.net", "example.org", "notexample.com", "www.example.com", "example.com.other.net"} {
		if code, a := g.ask("10.88.0.1:53", name, dnsmessage.TypeA); code != dnsmessage.RCodeNameError || a != nil {
			t.Error(name, code, a)
		}
	}
	for _, kind := range []dnsmessage.Type{dnsmessage.TypeAAAA, 65, dnsmessage.TypeTXT} {
		if code, a := g.ask("10.88.0.1:53", "example.com", kind); code != 0 || a != nil {
			t.Error(kind, code, a)
		}
	}
	if asked, _ := g.net.seen(); asked != "" {
		t.Fatal("asked for", asked)
	}
	if code, _ := g.ask("10.88.0.1:53", "broken.example.com", dnsmessage.TypeA); code != dnsmessage.RCodeServerFailure {
		t.Fatal(code)
	}
}

// Go's resolver returns what looks like an address without asking anyone, and an IPv6 zone can end like an
// allowed name. With the real resolver, since that is the one that does it.
func TestAddressesInDisguiseAreNotAllowed(t *testing.T) {
	g := boot(t, listed)
	for _, name := range []string{"::ffff:1.1.1.1%x.example.org", "::ffff:101:101%x.example.org", "1.1.1.1%.example.org", "a b.example.org", "a\x00.example.org"} {
		if code, a := g.ask("10.88.0.1:53", name, dnsmessage.TypeA); code != dnsmessage.RCodeNameError || a != nil {
			t.Errorf("%q: %v %v", name, code, a)
		}
		if a, err := (Direct{}).Lookup(context.Background(), name); err == nil {
			t.Errorf("%q: looked up as %v", name, a)
		}
	}
	for _, name := range []string{"1.1.1.1", "::ffff:1.1.1.1"} {
		if a, err := (Direct{}).Lookup(context.Background(), name); err == nil {
			t.Errorf("%q: looked up as %v", name, a)
		}
	}
	if asked, _ := g.net.seen(); asked != "" {
		t.Fatal("asked for", asked)
	}
	g.refused("1.1.1.1:443")
}

// A guest that connects, and never reads, must not fill the Mac's memory.
func TestMemoryOfConnectionsNobodyReads(t *testing.T) {
	g := boot(t, listed)
	g.g.out = flood{g.net}
	small := tcpip.TCPReceiveBufferSizeRangeOption{Min: 1, Default: 4096, Max: 4096}
	g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &small)
	g.ask("10.88.0.1:53", "example.com", dnsmessage.TypeA)
	heap := func() int {
		var m runtime.MemStats
		runtime.GC()
		runtime.ReadMemStats(&m)
		return int(m.HeapAlloc >> 10)
	}
	before := heap()
	const n = 50
	for range n {
		if _, err := g.dial("93.184.216.34:443"); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(time.Second)
	if each := (heap() - before) / n; each > 600 {
		t.Fatalf("%d KiB for each connection", each)
	} else {
		t.Logf("%d KiB for each connection", each)
	}
}

type flood struct{ *internet }

func (flood) Dial(context.Context, string, netip.AddrPort) (net.Conn, error) { return endless{}, nil }

type endless struct{ net.Conn }

func (endless) Read(b []byte) (int, error)  { return len(b), nil }
func (endless) Write(b []byte) (int, error) { return 0, net.ErrClosed }
func (endless) Close() error                { return nil }

func TestPrivateAnswersAreLeftOut(t *testing.T) {
	g := boot(t, listed)
	if code, a := g.ask("10.88.0.1:53", "rebind.example.org", dnsmessage.TypeA); code != 0 || strings.Join(a, ",") != "8.8.4.4" {
		t.Fatal(code, a)
	}
	if code, a := g.ask("10.88.0.1:53", "lan.example.org", dnsmessage.TypeA); code != 0 || a != nil {
		t.Fatal("an address on the Mac's own network:", code, a)
	}
	for _, to := range []string{"192.168.1.1:80", "169.254.169.254:80", "20.30.40.50:80"} {
		g.refused(to)
	}
}

// refused checks that a connection is turned down at once, and never made.
func (g *guest) refused(to string) {
	g.t.Helper()
	start := time.Now()
	if c, err := g.dial(to); err == nil {
		c.Close()
		g.t.Errorf("%s: connected", to)
	} else if !strings.Contains(err.Error(), "refused") || time.Since(start) > 2*time.Second {
		g.t.Errorf("%s: %v after %v", to, err, time.Since(start))
	}
	if _, dialed := g.net.seen(); dialed != "" {
		g.t.Errorf("%s: dialed %s", to, dialed)
	}
}

func TestTypedAddressesAreRefused(t *testing.T) {
	g := boot(t, listed)
	for _, to := range []string{"93.184.216.34:443", "93.184.216.36:443", "10.88.0.1:22", "10.88.0.7:80", "8.8.8.8:853"} {
		g.refused(to)
	}
}

func TestOffline(t *testing.T) {
	g := boot(t, Config{Route: "offline"})
	for _, to := range []string{"93.184.216.34:443", "8.8.8.8:123", "10.88.0.1:22"} {
		g.refused(to)
	}
	for _, server := range []string{"10.88.0.1:53", "8.8.8.8:53"} {
		if code, a := g.ask(server, "example.com", dnsmessage.TypeA); code != dnsmessage.RCodeNameError || a != nil {
			t.Fatal(server, code, a)
		}
	}
	if asked, dialed := g.net.seen(); asked != "" || dialed != "" {
		t.Fatal(asked, dialed)
	}
}

func TestGrantsEnd(t *testing.T) {
	now := time.Now()
	g := grants{until: map[netip.Addr]time.Time{}, now: func() time.Time { return now }}
	first := netip.MustParseAddr("8.0.0.0")
	a := first
	for range maxGrants {
		g.add(a, grantTime)
		now = now.Add(time.Millisecond)
		a = a.Next()
	}
	g.add(a, grantTime)
	if g.has(first) || !g.has(first.Next()) || !g.has(a) || len(g.until) != maxGrants {
		t.Fatal("the oldest should have gone, and only it")
	}
	now = now.Add(grantTime)
	if g.has(a) {
		t.Fatal("still granted")
	}
}

func TestSettings(t *testing.T) {
	for _, c := range []Config{
		{Route: "nat"}, {}, {Route: "allowlist"}, {Route: "offline", Allow: []string{"example.com"}},
		{Route: "allowlist", Allow: []string{"*"}}, {Route: "allowlist", Allow: []string{"https://example.com"}},
		{Route: "allowlist", Allow: []string{"example.com", ""}}, {Route: "allowlist", Allow: []string{"93.184.216.34"}},
		{Route: "allowlist", Allow: []string{"a.*.com"}}, {Route: "allowlist", Allow: []string{"-a.com"}},
	} {
		c.MAC = testMAC
		if _, err := New(context.Background(), c, wire{}, Direct{}); err == nil {
			t.Errorf("%+v was taken", c)
		}
	}
	if _, err := New(context.Background(), Config{MAC: "x", Route: "offline"}, wire{}, Direct{}); err == nil {
		t.Error("bad MAC address was taken")
	}
}

func dhcp(kind byte, options ...byte) []byte {
	q := make([]byte, 240)
	q[0], q[1], q[2] = 1, 1, 6
	copy(q[4:], "\x01\x02\x03\x04")
	copy(q[28:], guestMAC[:])
	copy(q[236:], dhcpMagic)
	return append(append(append(q, 53, 1, kind), options...), 255)
}

func TestDHCP(t *testing.T) {
	has := func(r []byte, option string) bool { return strings.Contains(string(r[240:]), option) }
	r := dhcpReply(dhcp(dhcpDiscover), guestMAC, true)
	if r == nil || r[242] != dhcpOffer || string(r[16:20]) != "\x0a\x58\x00\x02" || string(r[4:8]) != "\x01\x02\x03\x04" {
		t.Fatal(r)
	}
	if !has(r, "\x03\x04\x0a\x58\x00\x01") || !has(r, "\x06\x04\x0a\x58\x00\x01") {
		t.Fatal("no router or DNS server")
	}
	r = dhcpReply(dhcp(dhcpRequest, 50, 4, 10, 88, 0, 2, 54, 4, 10, 88, 0, 1), guestMAC, false)
	if r[242] != dhcpAck || has(r, "\x03\x04\x0a\x58") || !has(r, "\x06\x04\x0a\x58\x00\x01") {
		t.Fatal("offline, but with a way out:", r)
	}
	if r = dhcpReply(dhcp(dhcpRequest, 50, 4, 192, 168, 64, 5), guestMAC, true); r[242] != dhcpNak {
		t.Fatal(r)
	}
	other := guestMAC
	other[5]++
	for _, q := range [][]byte{nil, dhcp(dhcpDiscover)[:239], dhcp(dhcpDiscover, 50, 200, 1), dhcp(dhcpOffer), dhcp(dhcpRequest, 54, 4, 1, 2, 3, 4)} {
		if dhcpReply(q, guestMAC, true) != nil {
			t.Error("answered", q)
		}
	}
	if dhcpReply(dhcp(dhcpDiscover), other, true) != nil {
		t.Error("answered another adapter")
	}
}

// The gateway's network stack answers for every address, so the filter in front of it matters.
func TestFramesNotForTheGatewayAreDropped(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	w := wire{make(chan []byte), make(chan []byte, 100)}
	g, err := New(ctx, Config{MAC: testMAC, Route: "offline"}, w, &internet{})
	if err != nil {
		t.Fatal(err)
	}
	go g.Run()
	who := func(from [6]byte, sender, wanted string) []byte {
		f := append(append(append([]byte{}, broadcast[:]...), from[:]...), 8, 6, 0, 1, 8, 0, 6, 4, 0, 1)
		s, a := netip.MustParseAddr(sender).As4(), netip.MustParseAddr(wanted).As4()
		return append(append(append(append(f, from[:]...), s[:]...), make([]byte, 6)...), a[:]...)
	}
	ping := func(from, to string, change func([]byte)) []byte {
		f := make([]byte, 14+20+8)
		copy(f, gatewayMAC[:])
		copy(f[6:], guestMAC[:])
		f[12] = 8
		ip := header.IPv4(f[14:])
		ip.Encode(&header.IPv4Fields{TotalLength: 28, TTL: 64, Protocol: 1, SrcAddr: tcpip.AddrFrom4(netip.MustParseAddr(from).As4()),
			DstAddr: tcpip.AddrFrom4(netip.MustParseAddr(to).As4())})
		ip.SetChecksum(^ip.CalculateChecksum())
		header.ICMPv4(f[34:]).SetType(header.ICMPv4Echo)
		header.ICMPv4(f[34:]).SetChecksum(header.ICMPv4Checksum(f[34:], 0))
		if change != nil {
			change(f)
		}
		return f
	}
	stranger := [6]byte{2, 2, 2, 2, 2, 2}
	silent := [][]byte{
		who(stranger, "10.88.0.2", "10.88.0.1"),
		who(guestMAC, "0.0.0.0", "10.88.0.2"), // "is this address taken?"
		who(guestMAC, "10.88.0.2", "8.8.8.8"),
		ping("10.88.0.2", "8.8.8.8", nil),
		ping("192.168.1.5", "10.88.0.1", nil),
		ping("10.88.0.2", "10.88.0.1", func(f []byte) { f[14] = 0x4f }), // header longer than the frame
		ping("10.88.0.2", "10.88.0.1", func(f []byte) { f[16] = 9 }),    // total length too
		ping("10.88.0.2", "10.88.0.1", func(f []byte) { f[12], f[13] = 0x86, 0xdd }),
		make([]byte, 13), make([]byte, 14), make([]byte, 2000),
	}
	for i, f := range silent {
		w.in <- f
		select {
		case r := <-w.out:
			t.Errorf("frame %d was answered: %x", i, r)
		case <-time.After(50 * time.Millisecond):
		}
	}
	w.in <- who(guestMAC, "10.88.0.2", "10.88.0.1")
	select {
	case r := <-w.out:
		if [6]byte(r[6:12]) != gatewayMAC || r[21] != 2 {
			t.Fatalf("%x", r)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no answer to ARP for the gateway")
	}
	w.in <- ping("10.88.0.2", "10.88.0.1", nil)
	select {
	case r := <-w.out:
		// The gateway may ask for the guest's address first; it doesn't here, having just heard from it.
		if r[12] != 8 || r[34] != 0 {
			t.Fatalf("%x", r)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no answer to a ping of the gateway")
	}

	// UDP that isn't allowed: "port unreachable", so that programs don't wait.
	f := ping("10.88.0.2", "93.184.216.36", func(f []byte) {
		ip := header.IPv4(f[14:])
		f[23] = 17
		ip.SetChecksum(0)
		ip.SetChecksum(^ip.CalculateChecksum())
		copy(f[34:], []byte{0x30, 0x39, 1, 0xbb, 0, 8, 0, 0})
	})
	w.in <- f
	select {
	case r := <-w.out:
		if r[12] != 8 || r[23] != 1 || r[34] != 3 || r[35] != 3 || string(r[26:30]) != "\x5d\xb8\xd8\x24" {
			t.Fatalf("%x", r)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no answer to UDP that is refused")
	}
}

func FuzzReceive(f *testing.F) {
	f.Add([]byte{8, 0, 0x45}, true)
	f.Add(append([]byte{8, 0}, make([]byte, 60)...), false)
	w := wire{make(chan []byte), make(chan []byte, 1)}
	g, err := New(context.Background(), Config{MAC: testMAC, Route: "allowlist", Allow: []string{"example.com"}}, w, &internet{})
	if err != nil {
		f.Fatal(err)
	}
	f.Fuzz(func(t *testing.T, rest []byte, fix bool) {
		frame := append(append(append([]byte{}, gatewayMAC[:]...), guestMAC[:]...), rest...)
		if fix && len(frame) >= 34 { // past the first checks
			frame[12], frame[13], frame[14] = 8, 0, 0x45
			binary.BigEndian.PutUint16(frame[16:], uint16(len(frame)-14))
			copy(frame[26:], "\x0a\x58\x00\x02")
		}
		g.receive(frame)
		g.answer(context.Background(), rest)
		q := append(make([]byte, 0, 240+len(rest)), dhcp(dhcpDiscover)[:240]...)
		dhcpReply(append(q, rest...), guestMAC, true)
	})
}

// A guest that was suspended still knows the addresses it was told, and its new gateway must too.
func TestGrantsOutliveASuspend(t *testing.T) {
	c := Config{Route: "allowlist", Allow: []string{"example.com"}}
	g := boot(t, c)
	if code, a := g.ask("10.88.0.1:53", "example.com", dnsmessage.TypeA); code != 0 || len(a) != 1 {
		t.Fatal(code, a)
	}
	site := netip.MustParseAddr("93.184.216.34")
	c.Granted = g.g.Granted()
	if left := c.Granted[site]; len(c.Granted) != 1 || left < 3590 || left > 3600 {
		t.Fatal(c.Granted)
	}
	c.Granted[netip.MustParseAddr("192.168.1.1")] = 3600
	g = boot(t, c)
	g.refused("1.1.1.1:443")
	g.refused("192.168.1.1:443") // whatever the list says
	conn, err := g.dial("93.184.216.34:443")
	if err != nil {
		t.Fatal("the address it was told is refused:", err)
	}
	echoes(t, conn, 1000)
	if left := g.g.Granted()[site]; left < 590 || left > 600 {
		t.Error("granted for", left)
	}
}

// Suspending again and again doesn't make an address last.
func TestASuspendDoesNotExtendAGrant(t *testing.T) {
	site := netip.MustParseAddr("93.184.216.34")
	g := boot(t, Config{Route: "allowlist", Allow: []string{"example.com"},
		Granted: map[netip.Addr]int{site: 60, netip.MustParseAddr("93.184.216.35"): 0, netip.MustParseAddr("93.184.216.36"): -5}})
	if got := g.g.Granted(); len(got) != 1 || got[site] < 50 || got[site] > 60 {
		t.Fatal(got)
	}
	g.g.grants.mu.Lock()
	g.g.grants.now = func() time.Time { return time.Now().Add(time.Minute) }
	g.g.grants.mu.Unlock()
	g.refused("93.184.216.34:443")
}

// A resumed guest knows the gateway already and may connect before it asks for anything. The answer must come at
// once: Linux doesn't tell its hardware address to a gateway that asks for it in the name of a site.
func TestFirstFrameOfAResumedGuestIsAnswered(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	w := wire{make(chan []byte, 16), make(chan []byte, 16)}
	g, err := New(ctx, Config{MAC: testMAC, Route: "offline"}, w, nil)
	if err != nil {
		t.Fatal(err)
	}
	go g.Run()

	f := make([]byte, 14+20+20)
	copy(f, gatewayMAC[:])
	copy(f[6:], guestMAC[:])
	f[12] = 0x08
	from, to := tcpip.AddrFrom4(guestIP.As4()), tcpip.AddrFrom4([4]byte{1, 1, 1, 1})
	ip := header.IPv4(f[14:])
	ip.Encode(&header.IPv4Fields{TotalLength: 40, TTL: 64, Protocol: uint8(header.TCPProtocolNumber), SrcAddr: from, DstAddr: to})
	ip.SetChecksum(^ip.CalculateChecksum())
	syn := header.TCP(f[34:])
	syn.Encode(&header.TCPFields{SrcPort: 50000, DstPort: 443, SeqNum: 1, DataOffset: 20, Flags: header.TCPFlagSyn, WindowSize: 65535})
	syn.SetChecksum(^syn.CalculateChecksum(header.PseudoHeaderChecksum(header.TCPProtocolNumber, from, to, 20)))
	w.in <- f
	select {
	case a := <-w.out:
		if [6]byte(a[:6]) != guestMAC || a[12] != 0x08 || a[13] != 0 {
			t.Fatalf("not an answer: % x", a)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("no answer")
	}
}
