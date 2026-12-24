package gw

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"strconv"
	"strings"
	"time"

	"golang.org/x/net/dns/dnsmessage"
	"golang.org/x/net/proxy"
	"golang.zx2c4.com/wireguard/conn"
	"golang.zx2c4.com/wireguard/device"
)

// WireGuard is a tunnel of the VM's own. Keys are in base64, as in WireGuard's files.
type WireGuard struct {
	PrivateKey   string       `json:"privateKey"`
	Address      netip.Addr   `json:"address"`
	DNS          []netip.Addr `json:"dns"`
	PublicKey    string       `json:"publicKey"`
	PresharedKey string       `json:"presharedKey,omitempty"`
	Endpoint     string       `json:"endpoint"`
	Keepalive    uint16       `json:"keepalive,omitempty"`
	MTU          int          `json:"mtu,omitempty"`
}

// SOCKS5 is a proxy. Names are looked up through it, over TCP, by the DNS server at DNS.
type SOCKS5 struct {
	Server   string     `json:"server"`
	Username string     `json:"username,omitempty"`
	Password string     `json:"password,omitempty"`
	DNS      netip.Addr `json:"dns"`
}

// NewOut makes the route that the settings name. It never makes another one in its place.
func NewOut(ctx context.Context, c Config) (Out, error) {
	if (c.WireGuard != nil) != (c.Route == "wireguard") || (c.SOCKS5 != nil) != (c.Route == "socks5") {
		return nil, errors.New("the route and its settings don't match")
	}
	switch c.Route {
	case "offline":
		return nowhere{}, nil
	case "allowlist":
		return Direct{}, nil
	case "wireguard":
		return newTunnel(ctx, *c.WireGuard)
	case "socks5":
		return newProxy(*c.SOCKS5)
	}
	return nil, fmt.Errorf("unknown route %q", c.Route)
}

type nowhere struct{}

func (nowhere) Lookup(context.Context, string) ([]netip.Addr, error) {
	return nil, errors.New("offline")
}

func (nowhere) Dial(context.Context, string, netip.AddrPort) (net.Conn, error) {
	return nil, errors.New("offline")
}

type tunnel struct {
	net *tunnelNet
	dns []netip.Addr
}

func newTunnel(ctx context.Context, w WireGuard) (Out, error) {
	if !w.Address.Is4() {
		return nil, errors.New("the tunnel needs an IPv4 address")
	}
	if len(w.DNS) == 0 {
		return nil, errors.New("the tunnel needs a DNS server")
	}
	for _, d := range w.DNS {
		if !d.Is4() {
			return nil, errors.New("the tunnel's DNS servers need IPv4 addresses")
		}
	}
	if w.MTU == 0 {
		w.MTU = 1420
	}
	if w.MTU < 576 || w.MTU > 1500 {
		return nil, fmt.Errorf("MTU %d is not between 576 and 1500", w.MTU)
	}
	private, err := key(w.PrivateKey)
	if err != nil {
		return nil, errors.New("the private key is not a WireGuard key")
	}
	public, err := key(w.PublicKey)
	if err != nil {
		return nil, errors.New("the server's public key is not a WireGuard key")
	}
	if _, _, err := splitEndpoint(w.Endpoint); err != nil {
		return nil, fmt.Errorf("the tunnel's server: %w", err)
	}
	var s strings.Builder
	fmt.Fprintf(&s, "private_key=%s\nreplace_peers=true\npublic_key=%s\n", private, public)
	if w.PresharedKey != "" {
		preshared, err := key(w.PresharedKey)
		if err != nil {
			return nil, errors.New("the preshared key is not a WireGuard key")
		}
		fmt.Fprintf(&s, "preshared_key=%s\n", preshared)
	}
	fmt.Fprintf(&s, "persistent_keepalive_interval=%d\nallowed_ip=0.0.0.0/0\n", w.Keepalive)

	inside, err := newTunnelNet(w.Address, w.MTU)
	if err != nil {
		return nil, err
	}
	// Errors from the library can quote its settings, and those are secret.
	d := device.NewDevice(inside, conn.NewDefaultBind(), &device.Logger{Verbosef: device.DiscardLogf, Errorf: device.DiscardLogf})
	if d.IpcSet(s.String()) != nil || d.Up() != nil {
		d.Close()
		return nil, errors.New("the tunnel could not be set up")
	}
	context.AfterFunc(ctx, d.Close)
	go follow(ctx, d, public, w.Endpoint, lookAgain, handshakeAge)
	return &tunnel{inside, w.DNS}, nil
}

const (
	lookAgain = 10 * time.Second
	// WireGuard makes a new handshake every two minutes while anything is sent.
	handshakeAge = 3 * time.Minute
)

// follow tells the tunnel where its server is, and looks its name up again while the server doesn't answer: the Mac
// may have been without network at first, and a server may move. Until it is found, the tunnel leads nowhere.
func follow(ctx context.Context, d *device.Device, public, server string, lookAgain, handshakeAge time.Duration) {
	var at netip.AddrPort
	var sent int64
	said := ""
	say := func(s string) {
		if s != said {
			fmt.Fprintln(os.Stderr, "vitrine-gateway: the tunnel's server", s)
			said = s
		}
	}
	for wait := lookAgain; ; {
		answered, total := state(d)
		waiting := total > sent && time.Since(answered) > handshakeAge // sent something, and got nothing back
		sent = total
		if time.Since(answered) < handshakeAge {
			say("answers")
			wait = lookAgain
		}
		if waiting && at.IsValid() {
			say("doesn't answer")
			wait = min(2*wait, 2*time.Minute)
		}
		if waiting || !at.IsValid() {
			found, err := resolve(ctx, server)
			if err != nil {
				say("was not found: " + err.Error())
			} else if d.IpcSet( // also the same as before: the tunnel follows its server to where answers come from
				fmt.Sprintf("public_key=%s\nupdate_only=true\nendpoint=%s\n", public, found)) == nil {
				at = found
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(wait):
		}
	}
}

// state is when the server last answered, and how much was sent to it.
func state(d *device.Device) (answered time.Time, sent int64) {
	get, _ := d.IpcGet()
	for line := range strings.Lines(get) {
		name, value, _ := strings.Cut(strings.TrimSpace(line), "=")
		n, _ := strconv.ParseInt(value, 10, 64)
		switch name {
		case "last_handshake_time_sec":
			answered = time.Unix(n, 0)
		case "tx_bytes":
			sent = n
		}
	}
	return
}

func (t *tunnel) Dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error) {
	return t.net.dial(ctx, network, to)
}

func (t *tunnel) Lookup(ctx context.Context, name string) ([]netip.Addr, error) {
	var last error
	for range 2 {
		for _, server := range t.dns {
			at := netip.AddrPortFrom(server, 53)
			found, err := lookupVia(ctx, t.Dial, "udp4", at, name)
			if errors.Is(err, errTruncated) {
				found, err = lookupVia(ctx, t.Dial, "tcp4", at, name)
			}
			var d *net.DNSError
			if err == nil || errors.As(err, &d) {
				return found, err
			}
			last = err
		}
	}
	return nil, last
}

type viaProxy struct {
	server string
	auth   *proxy.Auth
	dns    netip.Addr
}

func newProxy(s SOCKS5) (Out, error) {
	if _, _, err := splitEndpoint(s.Server); err != nil {
		return nil, fmt.Errorf("the proxy: %w", err)
	}
	if !s.DNS.Is4() {
		return nil, errors.New("the proxy needs a DNS server with an IPv4 address")
	}
	var auth *proxy.Auth
	if s.Username != "" || s.Password != "" {
		if len(s.Username) == 0 || len(s.Username) > 255 || len(s.Password) == 0 || len(s.Password) > 255 {
			return nil, errors.New("the proxy's user name and password need 1 to 255 bytes each")
		}
		auth = &proxy.Auth{User: s.Username, Password: s.Password}
	}
	return &viaProxy{s.Server, auth, s.DNS}, nil
}

// toProxy keeps the connection it makes: the one from the library can't say that a side has finished sending.
type toProxy struct{ made net.Conn }

func (d *toProxy) Dial(network, address string) (net.Conn, error) {
	return d.DialContext(context.Background(), network, address)
}

func (d *toProxy) DialContext(ctx context.Context, network, address string) (c net.Conn, err error) {
	var n net.Dialer
	c, err = n.DialContext(ctx, network, address)
	d.made = c
	return
}

// Dial takes TCP only: few proxies pass on UDP, and what doesn't get through must not go another way.
func (p *viaProxy) Dial(ctx context.Context, network string, to netip.AddrPort) (net.Conn, error) {
	if network != "tcp4" {
		return nil, errors.New("only TCP goes through a proxy")
	}
	var way toProxy
	d, err := proxy.SOCKS5("tcp", fullName(p.server), p.auth, &way)
	if err != nil {
		return nil, err
	}
	if _, err := d.(proxy.ContextDialer).DialContext(ctx, "tcp", to.String()); err != nil {
		return nil, err
	}
	return way.made, nil
}

func (p *viaProxy) Lookup(ctx context.Context, name string) ([]netip.Addr, error) {
	return lookupVia(ctx, p.Dial, "tcp4", netip.AddrPortFrom(p.dns, 53), name)
}

// key turns a key from base64 into the hexadecimal form that the library takes.
func key(s string) (string, error) {
	b, err := base64.StdEncoding.Strict().DecodeString(s)
	if err != nil || len(b) != 32 {
		return "", errors.New("not a key")
	}
	return hex.EncodeToString(b), nil
}

// dotted marks a name as complete, so that the Mac doesn't try it with its search domains added, and end up at another
// server. "localhost" and the like stay as they are.
func dotted(host string) string {
	if _, err := netip.ParseAddr(host); err != nil && strings.Contains(host, ".") && !strings.HasSuffix(host, ".") {
		return host + "."
	}
	return host
}

func fullName(server string) string {
	host, port, err := net.SplitHostPort(server)
	if err != nil {
		return server
	}
	return net.JoinHostPort(dotted(host), port)
}

func splitEndpoint(s string) (string, uint16, error) {
	host, port, err := net.SplitHostPort(s)
	if err != nil {
		return "", 0, errors.New("write it as name:port")
	}
	n, err := net.LookupPort("tcp", port)
	if err != nil || n == 0 || strings.Trim(port, "0123456789") != "" {
		return "", 0, errors.New("the port is not a number from 1 to 65535")
	}
	if _, err := netip.ParseAddr(host); err != nil && !isName(canonical(host)) {
		return "", 0, errors.New("the name is not valid")
	}
	return host, uint16(n), nil
}

// resolve finds a server's address with the Mac's own DNS: this one name is all that is asked outside the tunnel.
func resolve(ctx context.Context, s string) (netip.AddrPort, error) {
	host, port, err := splitEndpoint(s)
	if err != nil {
		return netip.AddrPort{}, err
	}
	if a, err := netip.ParseAddr(host); err == nil {
		return netip.AddrPortFrom(a, port), nil
	}
	ctx, cancel := context.WithTimeout(ctx, 8*time.Second)
	defer cancel()
	found, err := net.DefaultResolver.LookupNetIP(ctx, "ip", dotted(host))
	if err != nil || len(found) == 0 {
		return netip.AddrPort{}, errors.New("its address was not found")
	}
	for _, a := range found {
		if a.Unmap().Is4() {
			return netip.AddrPortFrom(a.Unmap(), port), nil
		}
	}
	return netip.AddrPortFrom(found[0], port), nil
}

var errTruncated = errors.New("DNS answer too long for UDP")

const dnsTry = 3 * time.Second

// lookupVia asks one DNS server for a name's IPv4 addresses. Go's own resolver isn't used, as it also reads the
// Mac's files (hosts, resolv.conf).
func lookupVia(ctx context.Context, dial func(context.Context, string, netip.AddrPort) (net.Conn, error),
	network string, server netip.AddrPort, name string) ([]netip.Addr, error) {
	if !isName(name) {
		return nil, &net.DNSError{Err: "not a name", Name: name, IsNotFound: true}
	}
	full, err := dnsmessage.NewName(name + ".")
	if err != nil {
		return nil, err
	}
	var id [2]byte
	rand.Read(id[:])
	question := dnsmessage.Question{Name: full, Type: dnsmessage.TypeA, Class: dnsmessage.ClassINET}
	query := dnsmessage.Message{Header: dnsmessage.Header{ID: binary.BigEndian.Uint16(id[:]), RecursionDesired: true},
		Questions: []dnsmessage.Question{question}}
	packed, err := query.Pack()
	if err != nil {
		return nil, err
	}
	stream := network == "tcp4"
	limit := dnsTry
	if stream {
		limit = dnsTimeout
	}
	ctx, cancel := context.WithTimeout(ctx, limit)
	defer cancel()
	c, err := dial(ctx, network, server)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	end, _ := ctx.Deadline()
	c.SetDeadline(end)
	if stream {
		packed = append(binary.BigEndian.AppendUint16(nil, uint16(len(packed))), packed...)
	}
	if _, err := c.Write(packed); err != nil {
		return nil, err
	}
	for {
		b := make([]byte, 65535)
		if stream {
			if _, err := io.ReadFull(c, b[:2]); err != nil {
				return nil, err
			}
			b = b[:binary.BigEndian.Uint16(b)]
			_, err = io.ReadFull(c, b)
		} else {
			var n int
			n, err = c.Read(b)
			b = b[:n]
		}
		if err != nil {
			return nil, err
		}
		var m dnsmessage.Message
		if m.Unpack(b) != nil || !m.Response || m.ID != query.ID || len(m.Questions) != 1 || m.Questions[0].Type != question.Type ||
			!strings.EqualFold(m.Questions[0].Name.String(), full.String()) {
			if stream {
				return nil, errors.New("bad DNS answer")
			}
			continue // somebody else's: wait for the right one
		}
		switch {
		case m.Truncated && !stream:
			return nil, errTruncated
		case m.RCode == dnsmessage.RCodeNameError:
			return nil, &net.DNSError{Err: "no such name", Name: name, IsNotFound: true}
		case m.RCode != dnsmessage.RCodeSuccess:
			return nil, fmt.Errorf("DNS server: %v", m.RCode)
		}
		var out []netip.Addr
		for _, r := range m.Answers {
			if a, ok := r.Body.(*dnsmessage.AResource); ok {
				out = append(out, netip.AddrFrom4(a.A))
			}
		}
		return out, nil
	}
}
