package gw

import (
	"errors"
	"fmt"
	"net"
	"net/netip"
	"strings"
	"sync"
	"time"
)

// Names is the list of sites a guest may reach: "example.com" is that name, "*.example.com" the names below it.
type Names struct {
	exact map[string]bool
	below []string // ".example.com"
}

func ParseNames(list []string) (Names, error) {
	n := Names{exact: map[string]bool{}}
	for _, s := range list {
		name, below := strings.CutPrefix(canonical(s), "*.")
		if !isName(name) {
			return Names{}, fmt.Errorf("%q is not a site's name; write example.com or *.example.com", s)
		}
		if below {
			n.below = append(n.below, "."+name)
		} else {
			n.exact[name] = true
		}
	}
	if len(list) == 0 {
		return Names{}, errors.New("the list of allowed sites is empty")
	}
	return n, nil
}

func (n Names) Allows(name string) bool {
	name = canonical(name)
	// The guest can put any bytes into a query. "::ffff:1.1.1.1%x.example.com" ends like an allowed name, but Go's
	// resolver takes it for an address.
	if !isName(name) {
		return false
	}
	if n.exact[name] {
		return true
	}
	for _, b := range n.below {
		if len(name) > len(b) && strings.HasSuffix(name, b) {
			return true
		}
	}
	return false
}

func canonical(name string) string { return strings.ToLower(strings.TrimSuffix(name, ".")) }

func isName(s string) bool {
	if len(s) == 0 || len(s) > 253 {
		return false
	}
	labels := strings.Split(s, ".")
	for _, l := range labels {
		if len(l) == 0 || len(l) > 63 || l[0] == '-' || l[len(l)-1] == '-' {
			return false
		}
		for _, c := range []byte(l) {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-' || c == '_') {
				return false
			}
		}
	}
	// An address isn't a name: nothing would ever be looked up for it.
	return strings.Trim(labels[len(labels)-1], "0123456789") != ""
}

var special = func() (out []netip.Prefix) {
	for _, s := range []string{
		"0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16", "172.16.0.0/12",
		"192.0.0.0/24", "192.0.2.0/24", "192.88.99.0/24", "192.168.0.0/16", "198.18.0.0/15",
		"198.51.100.0/24", "203.0.113.0/24", "224.0.0.0/3",
	} {
		out = append(out, netip.MustParsePrefix(s))
	}
	return
}()

// isPublic says whether a is an IPv4 address on the internet: not private, not special, and not on
// a network the Mac itself is on (local), which can have public addresses too.
func isPublic(a netip.Addr, local []netip.Prefix) bool {
	if !a.Is4() {
		return false
	}
	for _, p := range special {
		if p.Contains(a) {
			return false
		}
	}
	for _, p := range local {
		if p.Contains(a) {
			return false
		}
	}
	return true
}

// macNetworks are the networks of the Mac's interfaces.
func macNetworks() ([]netip.Prefix, error) {
	addrs, err := net.InterfaceAddrs()
	if err != nil {
		return nil, err
	}
	var out []netip.Prefix
	for _, a := range addrs {
		if p, err := netip.ParsePrefix(a.String()); err == nil && p.Addr().Is4() {
			out = append(out, p.Masked())
		}
	}
	return out, nil
}

// grants are the addresses the guest was told for allowed names.
type grants struct {
	mu    sync.Mutex
	until map[netip.Addr]time.Time
	now   func() time.Time
}

const (
	grantTime = time.Hour // programs keep an address longer than its TTL
	// After a suspend, however long: enough for what the guest remembers to run out, not for the address to be another's.
	resumedGrantTime = 10 * time.Minute
	maxGrants        = 4096
)

func (g *grants) add(a netip.Addr, d time.Duration) {
	g.mu.Lock()
	defer g.mu.Unlock()
	now := g.now()
	if _, known := g.until[a]; !known && len(g.until) >= maxGrants {
		var first netip.Addr
		for k, t := range g.until {
			if !first.IsValid() || t.Before(g.until[first]) {
				first = k
			}
		}
		delete(g.until, first)
	}
	g.until[a] = now.Add(d)
}

// Granted are the addresses the guest may use now because it was told them for allowed names, and for how many seconds.
func (g *Gateway) Granted() map[netip.Addr]int {
	g.grants.mu.Lock()
	defer g.grants.mu.Unlock()
	now, out := g.grants.now(), map[netip.Addr]int{}
	for a, t := range g.grants.until {
		if left := int(t.Sub(now) / time.Second); left > 0 {
			out[a] = left
		}
	}
	return out
}

func (g *grants) has(a netip.Addr) bool {
	g.mu.Lock()
	defer g.mu.Unlock()
	t, ok := g.until[a]
	if ok && !g.now().Before(t) {
		delete(g.until, a)
		return false
	}
	return ok
}
