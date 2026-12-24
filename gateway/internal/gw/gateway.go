// Package gw is a VM's only way to a network: it speaks Ethernet with one guest, and makes the connections
// that the VM's settings allow from the Mac. Nothing else is connected to the guest's adapter.
package gw

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"sync"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/link/ethernet"
	"gvisor.dev/gvisor/pkg/tcpip/network/arp"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

var (
	gatewayIP  = netip.MustParseAddr("10.88.0.1")
	guestIP    = netip.MustParseAddr("10.88.0.2")
	gatewayMAC = [6]byte{0x02, 0x56, 0x49, 0x54, 0x00, 0x01}
	broadcast  = [6]byte{0xff, 0xff, 0xff, 0xff, 0xff, 0xff}
)

const (
	nicID       = 1
	maxFrame    = 1514
	dialTimeout = 20 * time.Second
	udpIdle     = 2 * time.Minute
	maxTCP      = 512
	// For each connection and direction. The guest can fill them all, by not reading; to a VM on the same Mac more
	// isn't faster.
	tcpBuffer = 256 << 10
	// A VPN's server is farther away than the guest, so each connection through it may need more, in each
	// direction; hence fewer of them.
	tunnelBuffer = 1 << 20
	maxTunnelTCP = 256
	maxDialing   = 256
	// How long the end of a connection that is closed may wait for a slow reader.
	maxLinger  = 2 * time.Minute
	maxUDP     = 1024
	maxLookups = 64
)

// Config is what the program that runs the VM sends.
type Config struct {
	MAC   string `json:"mac"`
	Route string `json:"route"` // "offline", "allowlist", "wireguard" or "socks5"
	// The only sites the guest may reach. With a tunnel or a proxy, none means every public address.
	Allow []string `json:"allow,omitempty"`
	// For a guest that was suspended: the addresses that Granted returned then. It still knows them.
	Granted   map[netip.Addr]int `json:"granted,omitempty"`
	WireGuard *WireGuard         `json:"wireguard,omitempty"`
	SOCKS5    *SOCKS5            `json:"socks5,omitempty"`
}

// Out makes the connections that are allowed.
type Out interface {
	Lookup(ctx context.Context, name string) ([]netip.Addr, error)
	Dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error)
}

// Direct connects from the Mac.
type Direct struct{}

func (Direct) Lookup(ctx context.Context, name string) ([]netip.Addr, error) {
	if !isName(name) { // it could be an address, which the resolver would return as it is
		return nil, &net.DNSError{Err: "not a name", Name: name, IsNotFound: true}
	}
	return net.DefaultResolver.LookupNetIP(ctx, "ip4", name+".") // the dot: no search domains
}

func (Direct) Dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error) {
	var d net.Dialer
	return d.DialContext(ctx, network, to.String())
}

type Gateway struct {
	ctx         context.Context
	mac         [6]byte
	online      bool
	tcpOnly     bool
	names       *Names // nil: no list
	out         Out
	macNetworks func() ([]netip.Prefix, error)
	grants      grants
	lookups     chan struct{}
	tcpSlots    chan struct{}
	linger      time.Duration
	udpSlots    chan struct{}
	link        *channel.Endpoint
	stack       *stack.Stack
	frames      io.ReadWriter
	writing     sync.Mutex
}

// New makes a gateway for the guest at the other end of frames: every Read and Write is one Ethernet frame.
func New(ctx context.Context, c Config, frames io.ReadWriter, out Out) (*Gateway, error) {
	mac, err := net.ParseMAC(c.MAC)
	if err != nil || len(mac) != 6 {
		return nil, fmt.Errorf("bad MAC address %q", c.MAC)
	}
	g := &Gateway{
		ctx: ctx, mac: [6]byte(mac), out: out, frames: frames, macNetworks: macNetworks,
		grants:   grants{until: map[netip.Addr]time.Time{}, now: time.Now},
		lookups:  make(chan struct{}, maxLookups),
		tcpSlots: make(chan struct{}, maxTCP),
		linger:   maxLinger,
		udpSlots: make(chan struct{}, maxUDP),
	}
	switch c.Route {
	case "offline":
		if len(c.Allow) > 0 {
			return nil, errors.New("offline, but with allowed sites")
		}
	case "allowlist", "wireguard", "socks5":
		g.online = true
		g.tcpOnly = c.Route == "socks5"
		if c.Route == "wireguard" {
			g.tcpSlots = make(chan struct{}, maxTunnelTCP)
		}
		if c.Route == "allowlist" || c.Allow != nil {
			names, err := ParseNames(c.Allow)
			if err != nil {
				return nil, err
			}
			g.names = &names
			for a, left := range c.Granted {
				g.grants.add(a, min(time.Duration(max(left, 0))*time.Second, resumedGrantTime))
			}
		}
	default:
		return nil, fmt.Errorf("unknown route %q", c.Route)
	}

	g.link = channel.New(1024, maxFrame, tcpip.LinkAddress(gatewayMAC[:]))
	g.stack = stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, arp.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol, icmp.NewProtocol4},
	})
	fail := func(what string, e tcpip.Error) error { return fmt.Errorf("%s: %s", what, e) }
	if e := g.stack.CreateNIC(nicID, ethernet.New(g.link)); e != nil {
		return nil, fail("network interface", e)
	}
	address := tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber,
		AddressWithPrefix: tcpip.AddressWithPrefix{Address: tcpip.AddrFrom4(gatewayIP.As4()), PrefixLen: 24}}
	if e := g.stack.AddProtocolAddress(nicID, address, stack.AddressProperties{}); e != nil {
		return nil, fail("address", e)
	}
	// The guest is known from the start. One that is resumed may connect before it has said where it is, and asking for
	// that in the name of a site gets no answer from Linux.
	if e := g.stack.AddStaticNeighbor(nicID, ipv4.ProtocolNumber, tcpip.AddrFrom4(guestIP.As4()), tcpip.LinkAddress(mac)); e != nil {
		return nil, fail("the guest's address", e)
	}
	// The gateway answers for every address the guest connects to.
	if e := g.stack.SetPromiscuousMode(nicID, true); e != nil {
		return nil, fail("promiscuous mode", e)
	}
	if e := g.stack.SetSpoofing(nicID, true); e != nil {
		return nil, fail("spoofing", e)
	}
	g.stack.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: nicID}})
	sack := tcpip.TCPSACKEnabled(true)
	if e := g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &sack); e != nil {
		return nil, fail("SACK", e)
	}
	send := tcpip.TCPSendBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tcpBuffer}
	if e := g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &send); e != nil {
		return nil, fail("send buffers", e)
	}
	receive := tcpip.TCPReceiveBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tcpBuffer}
	if e := g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &receive); e != nil {
		return nil, fail("receive buffers", e)
	}
	// After a connection ends its ports can't be used again for this long, and usually that is a minute, for packets that
	// are late. None are here, and a guest that takes a port again would get no answer.
	linger := tcpip.TCPTimeWaitTimeoutOption(100 * time.Millisecond)
	if e := g.stack.SetTransportProtocolOption(tcp.ProtocolNumber, &linger); e != nil {
		return nil, fail("closed connections", e)
	}
	g.stack.SetTransportProtocolHandler(tcp.ProtocolNumber, tcp.NewForwarder(g.stack, 0, maxDialing, g.tcp).HandlePacket)
	g.stack.SetTransportProtocolHandler(udp.ProtocolNumber, udp.NewForwarder(g.stack, g.udp).HandlePacket)
	return g, nil
}

// Run carries frames until the guest's end closes or the context ends.
func (g *Gateway) Run() error {
	go func() {
		for {
			p := g.link.ReadContext(g.ctx)
			if p == nil {
				return
			}
			v := p.ToView()
			p.DecRef()
			g.send(v.AsSlice())
			v.Release()
		}
	}()
	buf := make([]byte, 65536)
	for {
		n, err := g.frames.Read(buf)
		if err != nil {
			if g.ctx.Err() != nil {
				return nil
			}
			return err
		}
		g.receive(buf[:n])
	}
}

func (g *Gateway) send(frame []byte) {
	g.writing.Lock()
	defer g.writing.Unlock()
	g.frames.Write(frame) // a frame that can't be sent is lost, as on any network
}

// receive takes a frame from the guest. Only what the guest can need goes on: ARP for the gateway, DHCP, pings of
// the gateway, and TCP and UDP from the guest's own address. The network stack below answers
// for every address, so it must not see anything else.
func (g *Gateway) receive(f []byte) {
	if len(f) < 14 || len(f) > maxFrame || [6]byte(f[6:12]) != g.mac {
		return
	}
	if to := [6]byte(f[:6]); to != gatewayMAC && to != broadcast {
		return
	}
	switch p := f[14:]; uint16(f[12])<<8 | uint16(f[13]) {
	case 0x0806:
		if len(p) < 28 || netip.AddrFrom4([4]byte(p[24:28])) != gatewayIP || [6]byte(p[8:14]) != g.mac ||
			netip.AddrFrom4([4]byte(p[14:18])) != guestIP {
			return
		}
	case 0x0800:
		ip := header.IPv4(p)
		if !ip.IsValid(len(p)) {
			return
		}
		from, to := netip.AddrFrom4([4]byte(p[12:16])), netip.AddrFrom4([4]byte(p[16:20]))
		body := p[ip.HeaderLength():ip.TotalLength()]
		if ip.Protocol() == uint8(header.UDPProtocolNumber) && ip.FragmentOffset() == 0 && len(body) >= 8 &&
			uint16(body[0])<<8|uint16(body[1]) == 68 && uint16(body[2])<<8|uint16(body[3]) == 67 {
			if r := dhcpReply(body[8:], g.mac, g.online); r != nil {
				g.send(dhcpFrame(r))
			}
			return
		}
		if from != guestIP || to.IsMulticast() || to == netip.AddrFrom4([4]byte{255, 255, 255, 255}) || to == netip.MustParseAddr("10.88.0.255") {
			return
		}
		switch ip.Protocol() {
		case uint8(header.TCPProtocolNumber), uint8(header.UDPProtocolNumber):
		case uint8(header.ICMPv4ProtocolNumber):
			if to != gatewayIP {
				return
			}
		default:
			return
		}
	default:
		return
	}
	pkt := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(f)})
	g.link.InjectInbound(0, pkt)
	pkt.DecRef()
}

// dhcpFrame wraps a DHCP reply. Broadcast: there is one guest, and every client takes it so.
func dhcpFrame(payload []byte) []byte {
	f := make([]byte, 14+20+8+len(payload))
	copy(f, broadcast[:])
	copy(f[6:], gatewayMAC[:])
	f[12] = 0x08
	from, to := tcpip.AddrFrom4(gatewayIP.As4()), tcpip.AddrFrom4([4]byte{255, 255, 255, 255})
	ip := header.IPv4(f[14:])
	ip.Encode(&header.IPv4Fields{TotalLength: uint16(len(f) - 14), TTL: 64, Protocol: uint8(header.UDPProtocolNumber), SrcAddr: from, DstAddr: to})
	ip.SetChecksum(^ip.CalculateChecksum())
	header.UDP(f[34:]).Encode(&header.UDPFields{SrcPort: 67, DstPort: 68, Length: uint16(8 + len(payload))}) // no checksum: optional in IPv4
	copy(f[42:], payload)
	return f
}

func (g *Gateway) allowsName(name string) bool {
	if g.names == nil {
		return g.online && isName(canonical(name))
	}
	return g.names.Allows(name)
}

// allows says whether the guest may connect to an address: with a list only one it was given for an allowed name,
// and never one of the Mac's networks, which may have changed since.
func (g *Gateway) allows(a netip.Addr) bool {
	if !g.online || g.names != nil && !g.grants.has(a) {
		return false
	}
	local, err := g.macNetworks()
	return err == nil && isPublic(a, local)
}

func target(id stack.TransportEndpointID) netip.AddrPort {
	return netip.AddrPortFrom(netip.AddrFrom4(id.LocalAddress.As4()), id.LocalPort)
}

func (g *Gateway) tcp(r *tcp.ForwarderRequest) {
	to := target(r.ID())
	dns := to.Port() == 53
	if !dns && !g.allows(to.Addr()) {
		r.Complete(true)
		return
	}
	select {
	case g.tcpSlots <- struct{}{}:
		defer func() { <-g.tcpSlots }()
	default:
		r.Complete(true)
		return
	}
	var remote net.Conn
	if !dns {
		ctx, cancel := context.WithTimeout(g.ctx, dialTimeout)
		c, err := g.out.Dial(ctx, "tcp4", to)
		cancel()
		if err != nil {
			r.Complete(true)
			return
		}
		remote = c
	}
	var wq waiter.Queue
	ep, e := r.CreateEndpoint(&wq)
	if e != nil {
		r.Complete(true)
		if remote != nil {
			remote.Close()
		}
		if far, ok := remote.(stackConn); ok {
			far.ep.Abort()
		}
		return
	}
	r.Complete(false)
	ep.SocketOptions().SetKeepAlive(true)
	guest := stackConn{gonet.NewTCPConn(&wq, ep), ep}
	if dns {
		g.dnsOverTCP(guest)
		guest.finish(g.linger)
		return
	}
	// The connection's place is free again only when nothing of it is left in memory.
	join(guest, remote)
	guest.finish(g.linger)
	if far, ok := remote.(stackConn); ok {
		far.finish(g.linger)
	}
}

// stackConn is a connection of a network stack in this process. Closing it isn't the end: what was sent stays in memory
// until the other side has taken it, and that side may never do so.
type stackConn struct {
	*gonet.TCPConn
	ep tcpip.Endpoint
}

// finish waits until a closed connection is really gone, and ends it after some time.
func (c stackConn) finish(linger time.Duration) {
	limit := time.Now().Add(linger)
	for wait := time.Millisecond; time.Now().Before(limit); wait = min(2*wait, 250*time.Millisecond) {
		switch tcp.EndpointState(c.ep.State()) {
		case tcp.StateClose, tcp.StateError, tcp.StateTimeWait:
			return
		}
		time.Sleep(wait)
	}
	c.ep.Abort()
}

// join copies both ways until both are done, and passes on that one side has finished sending. Then it closes both.
func join(a, b net.Conn) {
	var wg sync.WaitGroup
	one := func(to, from net.Conn) {
		defer wg.Done()
		_, err := io.Copy(to, from)
		if w, ok := to.(interface{ CloseWrite() error }); ok && err == nil {
			w.CloseWrite()
			return
		}
		a.Close()
		b.Close()
	}
	wg.Add(2)
	go one(a, b)
	go one(b, a)
	wg.Wait()
	a.Close()
	b.Close()
}

// udp must not block: it runs in the frames' loop. False makes the stack say "port unreachable".
func (g *Gateway) udp(r *udp.ForwarderRequest) bool {
	to := target(r.ID())
	dns := to.Port() == 53
	if !dns && (g.tcpOnly || !g.allows(to.Addr())) {
		return false
	}
	select {
	case g.udpSlots <- struct{}{}:
	default:
		return false
	}
	var wq waiter.Queue
	ep, e := r.CreateEndpoint(&wq)
	if e != nil {
		<-g.udpSlots
		return false
	}
	guest := gonet.NewUDPConn(&wq, ep)
	go func() {
		defer func() { <-g.udpSlots }()
		if dns {
			g.dnsOverUDP(guest)
			return
		}
		defer guest.Close()
		ctx, cancel := context.WithTimeout(g.ctx, dialTimeout)
		remote, err := g.out.Dial(ctx, "udp4", to)
		cancel()
		if err != nil {
			return
		}
		defer remote.Close()
		relayDatagrams(guest, remote, udpIdle)
	}()
	return true
}

// relayDatagrams copies both ways until neither side has sent anything for idle, or one fails.
func relayDatagrams(a, b net.Conn, idle time.Duration) {
	done := make(chan struct{}, 2)
	touch := func() {
		t := time.Now().Add(idle)
		a.SetReadDeadline(t)
		b.SetReadDeadline(t)
	}
	touch()
	one := func(to, from net.Conn) {
		defer func() { done <- struct{}{} }()
		buf := make([]byte, 65536)
		for {
			n, err := from.Read(buf)
			if err != nil {
				return
			}
			touch()
			to.Write(buf[:n])
		}
	}
	go one(a, b)
	go one(b, a)
	<-done
	a.Close()
	b.Close()
	<-done
}
