package win

import "testing"

func m32(w, h int) mode { return mode{W: w, H: h, Bits: 32, Freq: 60} }

func TestClosestMode(t *testing.T) {
	common := []mode{m32(1024, 768), m32(1280, 800), m32(1440, 900), m32(1920, 1080)}
	cases := []struct {
		name  string
		modes []mode
		w, h  int
		want  mode
	}{
		{"exact match", common, 1280, 800, m32(1280, 800)},
		{"largest that fits", common, 1600, 1000, m32(1440, 900)},
		{"nothing fits: smallest", []mode{m32(1280, 800), m32(800, 600), m32(1024, 768)}, 640, 480, m32(800, 600)},
		{"lower bit depth ignored",
			[]mode{{W: 1920, H: 1080, Bits: 16, Freq: 60}, m32(1280, 800)}, 1920, 1080, m32(1280, 800)},
		{"equal area: closest aspect", // 1600/1000 = 1.6: 1350×800 (1.69) beats 1200×900 (1.33)
			[]mode{m32(1200, 900), m32(1350, 800)}, 1600, 1000, m32(1350, 800)},
		{"equal area, other order",
			[]mode{m32(1350, 800), m32(1200, 900)}, 1200, 900, m32(1200, 900)},
		{"nothing fits, equal area: closest aspect",
			[]mode{m32(1350, 800), m32(1200, 900)}, 400, 300, m32(1200, 900)},
		{"same size: higher frequency",
			[]mode{{W: 1280, H: 800, Bits: 32, Freq: 60}, {W: 1280, H: 800, Bits: 32, Freq: 75}}, 1280, 800,
			mode{W: 1280, H: 800, Bits: 32, Freq: 75}},
	}
	for _, c := range cases {
		got, ok := closestMode(c.modes, c.w, c.h)
		if !ok || got != c.want {
			t.Errorf("%s: closestMode = %+v, %v; want %+v", c.name, got, ok, c.want)
		}
	}
	// The mode list viogpu3d offers on Windows 11 Arm.
	var real []mode
	for _, s := range [][2]int{{640, 480}, {800, 600}, {1024, 768}, {1280, 720}, {1280, 768}, {1280, 960},
		{1280, 1024}, {1360, 768}, {1400, 1050}, {1440, 900}, {1600, 1200}, {1680, 1050}, {1792, 1344},
		{1856, 1392}, {1920, 1080}, {1920, 1200}, {1920, 1440}, {2048, 1152}, {2560, 1080}, {3840, 2160},
		{4096, 2160}, {5120, 2160}} {
		real = append(real, m32(s[0], s[1]))
	}
	realCases := []struct {
		name string
		w, h int
		want mode
	}{
		// Aspect-fitted, 2048×1152 shows 2905×1634; the larger 1920×1440 only 2179×1634.
		{"full-screen request: a small mode with a better aspect loses", 3024, 1774, m32(2048, 1152)},
		{"wide window: most shown area", 3024, 1634, m32(2048, 1152)},
		{"higher resolution within the fill tolerance wins", 2000, 1250, m32(1920, 1200)},
		{"16:10 request", 1600, 1000, m32(1440, 900)},
		{"exact match beats a near-equal 1360x768", 1920, 1080, m32(1920, 1080)},
		{"4:3 request", 1600, 1200, m32(1600, 1200)},
	}
	for _, c := range realCases {
		if got, ok := closestMode(real, c.w, c.h); !ok || got != c.want {
			t.Errorf("%s: closestMode(%dx%d) = %+v, %v; want %+v", c.name, c.w, c.h, got, ok, c.want)
		}
	}
	// Same aspect, both fill the request: the larger mode wins the tie.
	if got, _ := closestMode([]mode{m32(1920, 1080), m32(2048, 1152)}, 2560, 1440); got != m32(2048, 1152) {
		t.Errorf("16:9 tie: got %+v, want 2048x1152", got)
	}
	if _, ok := closestMode(nil, 1024, 768); ok {
		t.Error("empty list: want false")
	}
}

func TestPlanDisplayMode(t *testing.T) {
	modes := []mode{m32(1024, 768), m32(1280, 800), m32(1440, 900)}
	cases := []struct {
		name    string
		current mode
		w, h    int
		want    mode
		apply   bool
	}{
		{"already at the closest mode", m32(1440, 900), 1600, 1000, m32(1440, 900), false},
		{"current frequency reported as hardware default",
			mode{W: 1440, H: 900, Bits: 32, Freq: 1}, 1600, 1000, m32(1440, 900), false},
		{"current frequency 0", mode{W: 1440, H: 900, Bits: 32}, 1600, 1000, m32(1440, 900), false},
		{"different size", m32(1024, 768), 1600, 1000, m32(1440, 900), true},
		{"different depth", mode{W: 1440, H: 900, Bits: 16, Freq: 60}, 1600, 1000, m32(1440, 900), true},
		{"different frequency ignored", mode{W: 1440, H: 900, Bits: 32, Freq: 30}, 1600, 1000, m32(1440, 900), false},
	}
	for _, c := range cases {
		got, apply, ok := planDisplayMode(modes, c.current, c.w, c.h)
		if !ok || got != c.want || apply != c.apply {
			t.Errorf("%s: plan = %+v apply %v ok %v; want %+v apply %v", c.name, got, apply, ok, c.want, c.apply)
		}
	}
	if _, apply, ok := planDisplayMode(nil, m32(1024, 768), 1600, 1000); ok || apply {
		t.Error("no modes: want no plan")
	}
}

func TestModeList(t *testing.T) {
	got := modeList([]mode{m32(1024, 768), m32(1280, 800), m32(1024, 768), {W: 800, H: 600, Bits: 16, Freq: 60}})
	if want := "1024x768@32/60, 1280x800@32/60, 800x600@16/60"; got != want {
		t.Errorf("modeList = %q, want %q", got, want)
	}
}
