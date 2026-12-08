package win

import (
	"fmt"
	"math"
	"strings"
)

// mode is one display mode a driver offers: size in pixels, bit depth and
// refresh rate in Hz (0 or 1 means the hardware default).
type mode struct{ W, H, Bits, Freq int }

// closestMode picks the mode to show a w×h host view with, among modes at the
// highest bit depth offered: the largest that fits inside w×h, else the
// smallest. Equal areas go to the aspect ratio closest to w/h, then to the
// higher refresh rate. False when there are no modes.
func closestMode(modes []mode, w, h int) (mode, bool) {
	bits := 0
	for _, m := range modes {
		bits = max(bits, m.Bits)
	}
	want := float64(w) / float64(max(h, 1))
	aspect := func(m mode) float64 { return math.Abs(float64(m.W)/float64(max(m.H, 1)) - want) }
	// better reports whether a should win over b when both are equally
	// eligible; fit selects the largest area, otherwise the smallest.
	better := func(a, b mode, fit bool) bool {
		if aa, ab := a.W*a.H, b.W*b.H; aa != ab {
			return (aa > ab) == fit
		}
		if da, db := aspect(a), aspect(b); da != db {
			return da < db
		}
		return a.Freq > b.Freq
	}
	var best mode
	found, fits := false, false
	for _, m := range modes {
		if m.Bits != bits {
			continue
		}
		f := m.W <= w && m.H <= h
		switch {
		case !found, f && !fits:
			best, found, fits = m, true, f
		case f == fits && better(m, best, f):
			best = m
		}
	}
	return best, found
}

// sameMode compares a chosen mode with the current one. The refresh rate only
// counts when both report a real rate: the current settings may say 0 or 1
// ("hardware default"), and treating that as a difference would re-apply the
// mode on every host request.
func sameMode(a, b mode) bool {
	if a.W != b.W || a.H != b.H || a.Bits != b.Bits {
		return false
	}
	return a.Freq <= 1 || b.Freq <= 1 || a.Freq == b.Freq
}

// planDisplayMode chooses the mode for a w×h request and whether to switch to
// it: never when it already is the current mode, since the host repeats the
// request on every layout and a closest mode rarely equals the view size.
func planDisplayMode(modes []mode, current mode, w, h int) (target mode, apply, ok bool) {
	target, ok = closestMode(modes, w, h)
	if !ok {
		return mode{}, false, false
	}
	return target, !sameMode(target, current), true
}

// modeList formats modes as "WxH@bits/Hz", without duplicates, in the order given.
func modeList(modes []mode) string {
	seen := map[mode]bool{}
	var parts []string
	for _, m := range modes {
		if !seen[m] {
			seen[m] = true
			parts = append(parts, fmt.Sprintf("%dx%d@%d/%d", m.W, m.H, m.Bits, m.Freq))
		}
	}
	return strings.Join(parts, ", ")
}
