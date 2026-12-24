package gw

import (
	"context"
	"errors"
	"fmt"
	"math/rand/v2"
	"net"
	"net/netip"
	"os"
	"sync/atomic"
	"time"

	"golang.zx2c4.com/wireguard/tun"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
	"gvisor.dev/gvisor/pkg/waiter"
)

// tunnelNet is the gateway's end of a WireGuard tunnel: a network stack whose only link the tunnel is. (WireGuard's
// own netstack package has no way to limit the buffers.)
type tunnelNet struct {
	ctx     context.Context
	end     context.CancelFunc
	mtu     int
	address tcpip.Address
	link    *channel.Endpoint
	stack   *stack.Stack
	events  chan tun.Event
	port    atomic.Uint32
}

func newTunnelNet(address netip.Addr, mtu int) (*tunnelNet, error) {
	ctx, end := context.WithCancel(context.Background())
	t := &tunnelNet{ctx: ctx, end: end, mtu: mtu, address: tcpip.AddrFrom4(address.As4()), link: channel.New(1024, uint32(mtu), ""), events: make(chan tun.Event, 1),
		stack: stack.New(stack.Options{
			NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
			TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol, udp.NewProtocol},
		})}
	sack := tcpip.TCPSACKEnabled(true)
	send := tcpip.TCPSendBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tunnelBuffer}
	receive := tcpip.TCPReceiveBufferSizeRangeOption{Min: tcp.MinBufferSize, Default: tcpBuffer, Max: tunnelBuffer}
	linger := tcpip.TCPTimeWaitTimeoutOption(10 * time.Second) // a minute of a busy guest's closed connections is a lot of memory
	for _, o := range []tcpip.SettableTransportProtocolOption{&sack, &send, &receive, &linger} {
		if e := t.stack.SetTransportProtocolOption(tcp.ProtocolNumber, o); e != nil {
			return nil, fmt.Errorf("the tunnel's network stack: %v", e)
		}
	}
	if e := t.stack.CreateNIC(1, t.link); e != nil {
		return nil, fmt.Errorf("the tunnel's network stack: %v", e)
	}
	if e := t.stack.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber,
		AddressWithPrefix: t.address.WithPrefix()}, stack.AddressProperties{}); e != nil {
		return nil, fmt.Errorf("the tunnel's address: %v", e)
	}
	t.stack.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	t.events <- tun.EventUp
	t.port.Store(rand.Uint32())
	return t, nil
}

const firstPort = 16384

func (t *tunnelNet) dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error) {
	at := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFrom4(to.Addr().As4()), Port: to.Port()}
	if network == "udp4" {
		return gonet.DialUDP(t.stack, nil, &at, ipv4.ProtocolNumber)
	}
	// Ports are taken one after the other. A server doesn't always answer when a port that it has just seen comes
	// again, and with ports by chance, as the stack picks them, that happens to one connection in a hundred.
	var wq waiter.Queue
	ep, e := t.stack.NewEndpoint(tcp.ProtocolNumber, ipv4.ProtocolNumber, &wq)
	if e != nil {
		return nil, errors.New(e.String())
	}
	for try := 0; ; try++ {
		e = ep.Bind(tcpip.FullAddress{NIC: 1, Addr: t.address, Port: uint16(firstPort + t.port.Add(1)%(1<<16-firstPort))})
		if e == nil {
			break
		}
		if _, used := e.(*tcpip.ErrPortInUse); !used || try == 100 {
			ep.Close()
			return nil, errors.New(e.String())
		}
	}
	entry, ready := waiter.NewChannelEntry(waiter.WritableEvents)
	wq.EventRegister(&entry)
	defer wq.EventUnregister(&entry)
	e = ep.Connect(at)
	if _, started := e.(*tcpip.ErrConnectStarted); started {
		select {
		case <-ctx.Done():
			ep.Abort()
			return nil, ctx.Err()
		case <-ready:
			e = ep.LastError()
		}
	}
	if e != nil {
		ep.Close()
		return nil, errors.New(e.String())
	}
	return stackConn{gonet.NewTCPConn(&wq, ep), ep}, nil
}

// What follows is a tun.Device: Read takes a packet that goes into the tunnel, and Write one that came out of it.

func (t *tunnelNet) Read(packets [][]byte, sizes []int, offset int) (int, error) {
	p := t.link.ReadContext(t.ctx)
	if p == nil {
		return 0, os.ErrClosed
	}
	defer p.DecRef()
	v := p.ToView()
	defer v.Release()
	sizes[0] = copy(packets[0][offset:], v.AsSlice())
	return 1, nil
}

func (t *tunnelNet) Write(packets [][]byte, offset int) (int, error) {
	for _, b := range packets {
		if b = b[offset:]; len(b) > 0 && b[0]>>4 == 4 {
			p := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(b)})
			t.link.InjectInbound(ipv4.ProtocolNumber, p)
			p.DecRef()
		}
	}
	return len(packets), nil
}

func (t *tunnelNet) Close() error {
	if t.ctx.Err() == nil {
		t.end()
		close(t.events)
		t.stack.Close()
	}
	return nil
}

func (t *tunnelNet) File() *os.File           { return nil }
func (t *tunnelNet) MTU() (int, error)        { return t.mtu, nil }
func (t *tunnelNet) Name() (string, error)    { return "tunnel", nil }
func (t *tunnelNet) Events() <-chan tun.Event { return t.events }
func (t *tunnelNet) BatchSize() int           { return 1 }
