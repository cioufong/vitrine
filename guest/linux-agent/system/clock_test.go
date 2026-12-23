//go:build !windows

package system

import "testing"

func TestZoneNames(t *testing.T) {
	for zone, want := range map[string]bool{
		"Asia/Taipei": true, "UTC": true, "Etc/GMT+8": true, "America/Argentina/Buenos_Aires": true,
		"": false, "../etc/passwd": false, "/UTC": false, "UTC; reboot": false,
	} {
		if ianaZone.MatchString(zone) != want {
			t.Errorf("%q: %v", zone, !want)
		}
	}
}
