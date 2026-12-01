package transport

import "testing"

// Only the host (CID 2) may connect over vsock: with vsock_loopback, a local
// process in the guest would connect from CID 1.
func TestOnlyHostPeerAccepted(t *testing.T) {
	for cid, want := range map[uint32]bool{2: true, 1: false, 3: false, 0xFFFFFFFF: false} {
		if got := fromHost(cid); got != want {
			t.Errorf("fromHost(%d) = %v, want %v", cid, got, want)
		}
	}
}
