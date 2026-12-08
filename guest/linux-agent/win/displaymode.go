package win

import (
	"fmt"
	"math"
	"strings"
)

// fillTolerance is how far (absolute, as a share of the view) below the best
// fill a fitting mode may be and still win by being larger.
const fillTolerance = 0.05

// mode is one display mode a driver offers: size in pixels, bit depth and
// refresh rate in Hz (0 or 1 means the hardware default).
type mode struct{ W, H, Bits, Freq int }

// closestMode picks the mode to show a w×h host view with, among modes at the
// highest bit depth offered. The host aspect-fits the guest screen into its
// view; a fitting mode's fill is the share of the view it covers once scaled
// to fit (it depends on the aspect ratio only). Every fitting mode within
// fillTolerance of the best fill is a candidate, and the largest of those
// wins (so resolution counts, not just aspect); then the aspect ratio closest
// to w/h, then the higher refresh rate. When none fits it takes the smallest
// (equal areas: closest aspect, then higher rate). False when there are no
// modes.
func closestMode(modes []mode, w, h int) (mode, bool) {
	bits := 0
	for _, m := range modes {
		bits = max(bits, m.Bits)
	}
	want := float64(w) / float64(max(h, 1))
	aspect := func(m mode) float64 { return math.Abs(float64(m.W)/float64(max(m.H, 1)) - want) }
	// fill is the share of the w×h view m covers once scaled to fit inside it.
	fill := func(m mode) float64 {
		s := min(float64(w)/float64(max(m.W, 1)), float64(h)/float64(max(m.H, 1)))
		return s * s * float64(m.W) * float64(m.H) / (float64(max(w, 1)) * float64(max(h, 1)))
	}
	// better breaks ties: area (larger when largest, else smaller), then
	// aspect, then refresh rate.
	better := func(a, b mode, largest bool) bool {
		if aa, ab := a.W*a.H, b.W*b.H; aa != ab {
			return (aa > ab) == largest
		}
		if da, db := aspect(a), aspect(b); da != db {
			return da < db
		}
		return a.Freq > b.Freq
	}
	var fit, rest []mode
	bestFill := 0.0
	for _, m := range modes {
		switch {
		case m.Bits != bits:
		case m.W <= w && m.H <= h:
			fit = append(fit, m)
			bestFill = max(bestFill, fill(m))
		default:
			rest = append(rest, m)
		}
	}
	pick := func(cands []mode, largest bool, ok func(mode) bool) (mode, bool) {
		var best mode
		found := false
		for _, m := range cands {
			if ok(m) && (!found || better(m, best, largest)) {
				best, found = m, true
			}
		}
		return best, found
	}
	if len(fit) > 0 {
		return pick(fit, true, func(m mode) bool { return fill(m) >= bestFill-fillTolerance })
	}
	return pick(rest, false, func(mode) bool { return true })
}

// sameMode compares a chosen mode with the current one by size and bit depth
// only. The refresh rate is ignored: a virtual display driver may report its
// own rate (or 0/1, "hardware default") whatever was set, and treating that as
// a difference would re-apply the mode on every host request.
func sameMode(a, b mode) bool {
	return a.W == b.W && a.H == b.H && a.Bits == b.Bits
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
