package gw

import (
	"context"
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"time"

	"golang.org/x/net/dns/dnsmessage"
)

const (
	dnsTimeout = 10 * time.Second
	dnsTTL     = 60
	maxAnswers = 16
)

// answer answers one DNS query, or returns nil if it isn't one. Only allowed names are looked up, and
// the addresses in the answer become reachable.
func (g *Gateway) answer(ctx context.Context, query []byte) []byte {
	var p dnsmessage.Parser
	h, err := p.Start(query)
	if err != nil || h.Response {
		return nil
	}
	reply := dnsmessage.Header{ID: h.ID, Response: true, OpCode: h.OpCode, RecursionDesired: h.RecursionDesired, RecursionAvailable: true}
	q, err := p.Question()
	if err != nil {
		reply.RCode = dnsmessage.RCodeFormatError
		return build(reply, nil, nil)
	}
	if h.OpCode != 0 || q.Class != dnsmessage.ClassINET {
		reply.RCode = dnsmessage.RCodeNotImplemented
		return build(reply, &q, nil)
	}
	name := q.Name.String()
	if !g.allowsName(name) {
		reply.RCode = dnsmessage.RCodeNameError
		return build(reply, &q, nil)
	}
	if q.Type != dnsmessage.TypeA {
		return build(reply, &q, nil) // the name exists, without such a record
	}
	select {
	case g.lookups <- struct{}{}:
		defer func() { <-g.lookups }()
	default:
		reply.RCode = dnsmessage.RCodeServerFailure
		return build(reply, &q, nil)
	}
	ctx, cancel := context.WithTimeout(ctx, dnsTimeout)
	defer cancel()
	found, err := g.out.Lookup(ctx, canonical(name))
	local, localErr := g.macNetworks()
	if err != nil || localErr != nil {
		reply.RCode = dnsmessage.RCodeServerFailure
		var d *net.DNSError
		if errors.As(err, &d) && d.IsNotFound {
			reply.RCode = dnsmessage.RCodeNameError
		}
		return build(reply, &q, nil)
	}
	var usable []netip.Addr
	for _, a := range found {
		if a = a.Unmap(); isPublic(a, local) && len(usable) < maxAnswers {
			g.grants.add(a, grantTime)
			usable = append(usable, a)
		}
	}
	return build(reply, &q, usable)
}

func build(h dnsmessage.Header, q *dnsmessage.Question, addrs []netip.Addr) []byte {
	b := dnsmessage.NewBuilder(nil, h)
	b.EnableCompression()
	if q != nil {
		if b.StartQuestions() != nil || b.Question(*q) != nil {
			return nil
		}
		if b.StartAnswers() != nil {
			return nil
		}
		for _, a := range addrs {
			r := dnsmessage.ResourceHeader{Name: q.Name, Class: dnsmessage.ClassINET, TTL: dnsTTL}
			if b.AResource(r, dnsmessage.AResource{A: a.As4()}) != nil {
				return nil
			}
		}
	}
	m, err := b.Finish()
	if err != nil {
		return nil
	}
	return m
}

func (g *Gateway) dnsOverUDP(c net.Conn) {
	defer c.Close()
	buf := make([]byte, 2048)
	for {
		c.SetReadDeadline(time.Now().Add(dnsTimeout))
		n, err := c.Read(buf)
		if err != nil {
			return
		}
		if m := g.answer(g.ctx, buf[:n]); m != nil {
			c.Write(m)
		}
	}
}

func (g *Gateway) dnsOverTCP(c net.Conn) {
	defer c.Close()
	for {
		c.SetDeadline(time.Now().Add(2 * dnsTimeout))
		var size [2]byte
		if _, err := io.ReadFull(c, size[:]); err != nil {
			return
		}
		q := make([]byte, binary.BigEndian.Uint16(size[:]))
		if _, err := io.ReadFull(c, q); err != nil {
			return
		}
		m := g.answer(g.ctx, q)
		if m == nil {
			return
		}
		if _, err := c.Write(append(binary.BigEndian.AppendUint16(nil, uint16(len(m))), m...)); err != nil {
			return
		}
	}
}
