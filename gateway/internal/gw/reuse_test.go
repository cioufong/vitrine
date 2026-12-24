package gw

import (
	"io"
	"net"
	"testing"
	"time"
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
