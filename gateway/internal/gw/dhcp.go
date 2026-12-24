package gw

import (
	"bytes"
	"encoding/binary"
	"net/netip"
)

const (
	dhcpDiscover = 1
	dhcpOffer    = 2
	dhcpRequest  = 3
	dhcpAck      = 5
	dhcpNak      = 6
	dhcpInform   = 8
)

var dhcpMagic = []byte{99, 130, 83, 99}

// dhcpReply answers one DHCP message (a UDP payload) from the guest, or returns nil. The guest is always
// offered guestIP. A router is named only if there is a way out. A DNS server always is, though offline it knows
// no name: Ubuntu waits two minutes at every start for a network that has one.
func dhcpReply(q []byte, mac [6]byte, wayOut bool) []byte {
	if len(q) < 240 || q[0] != 1 || q[1] != 1 || q[2] != 6 || !bytes.Equal(q[28:34], mac[:]) || !bytes.Equal(q[236:240], dhcpMagic) {
		return nil
	}
	var kind byte
	var wanted, server netip.Addr
	for o := q[240:]; len(o) > 0 && o[0] != 255; {
		if o[0] == 0 {
			o = o[1:]
			continue
		}
		if len(o) < 2 || len(o) < 2+int(o[1]) {
			return nil
		}
		v := o[2 : 2+int(o[1])]
		switch {
		case o[0] == 53 && len(v) == 1:
			kind = v[0]
		case o[0] == 50 && len(v) == 4:
			wanted = netip.AddrFrom4([4]byte(v))
		case o[0] == 54 && len(v) == 4:
			server = netip.AddrFrom4([4]byte(v))
		}
		o = o[2+int(o[1]):]
	}
	if server.IsValid() && server != gatewayIP {
		return nil
	}
	answer := byte(dhcpAck)
	switch kind {
	case dhcpDiscover:
		answer = dhcpOffer
	case dhcpRequest:
		if !wanted.IsValid() {
			wanted = netip.AddrFrom4([4]byte(q[12:16])) // renewing
		}
		if wanted != guestIP {
			answer = dhcpNak // left over from another network
		}
	case dhcpInform:
	default:
		return nil
	}

	r := make([]byte, 240, 300)
	r[0], r[1], r[2] = 2, 1, 6
	copy(r[4:8], q[4:8])     // transaction
	copy(r[10:12], q[10:12]) // flags
	copy(r[28:44], q[28:44]) // hardware address
	copy(r[236:], dhcpMagic)
	option := func(code byte, v ...byte) { r = append(append(r, code, byte(len(v))), v...) }
	gw := gatewayIP.As4()
	option(53, answer)
	option(54, gw[:]...)
	if answer != dhcpNak {
		if kind == dhcpInform {
			copy(r[12:16], q[12:16])
		} else {
			ip := guestIP.As4()
			copy(r[16:20], ip[:])
			option(51, binary.BigEndian.AppendUint32(nil, 86400)...)
		}
		option(1, 255, 255, 255, 0)
		if wayOut {
			option(3, gw[:]...)
		}
		option(6, gw[:]...)
	}
	r = append(r, 255)
	for len(r) < 300 {
		r = append(r, 0)
	}
	return r
}
