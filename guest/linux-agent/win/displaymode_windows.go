//go:build windows

package win

import (
	"errors"
	"fmt"
	"unsafe"

	"github.com/cioufong/vitrine/guest/linux-agent/agent"
)

var (
	_ agent.DisplayModeSetter = (*Backend)(nil)
	_ agent.DisplayModeLogger = (*Backend)(nil)
)

// maxDisplayModes bounds the enumeration in case a driver never says "no more".
const maxDisplayModes = 4096

// SetDisplayModeLogf implements agent.DisplayModeLogger.
func (b *Backend) SetDisplayModeLogf(fn func(format string, args ...any)) {
	b.modeMu.Lock()
	b.modeLogf = fn
	b.modeMu.Unlock()
}

func (b *Backend) displayLogf(format string, args ...any) {
	b.modeMu.Lock()
	fn := b.modeLogf
	b.modeMu.Unlock()
	if fn == nil {
		fn = b.opts.Logf
	}
	fn(format, args...)
}

// SetDisplayMode implements agent.DisplayModeSetter: it switches the primary
// display to the mode closest to w×h (see closestMode), unless that already
// is the current one. The change is dynamic, not saved in the registry: the
// host asks again on every connection.
func (b *Backend) SetDisplayMode(w, h int) error {
	modes := displayModes() // every time: the driver can be swapped while the agent runs
	b.modesLogged.Do(func() {
		list := modeList(modes)
		if list == "" {
			list = "none"
		}
		b.displayLogf("display modes: %s", list)
	})
	cur, ok := enumDisplaySettings(enumCurrentSettings)
	if !ok {
		return errors.New("current display mode unavailable")
	}
	target, apply, ok := planDisplayMode(modes, cur, w, h)
	if !ok {
		return errors.New("the display offers no modes")
	}
	if !apply {
		return nil
	}
	dm := devMode{
		Size:             uint16(unsafe.Sizeof(devMode{})),
		Fields:           dmPelsWidth | dmPelsHeight | dmBitsPerPel | dmDisplayFrequency,
		BitsPerPel:       uint32(target.Bits),
		PelsWidth:        uint32(target.W),
		PelsHeight:       uint32(target.H),
		DisplayFrequency: uint32(target.Freq),
	}
	r, _, _ := procChangeDisplaySettingsExW.Call(0, uintptr(unsafe.Pointer(&dm)), 0, 0, 0)
	if code := int32(r); code != 0 {
		return fmt.Errorf("ChangeDisplaySettingsEx %dx%d@%d/%d: %s",
			target.W, target.H, target.Bits, target.Freq, dispChangeName(code))
	}
	b.displayLogf("display mode %dx%d (asked %dx%d)", target.W, target.H, w, h)
	return nil
}

// displayModes lists the modes the primary display's driver offers.
func displayModes() []mode {
	var modes []mode
	for i := uintptr(0); i < maxDisplayModes; i++ {
		m, ok := enumDisplaySettings(i)
		if !ok {
			break
		}
		modes = append(modes, m)
	}
	return modes
}

// enumDisplaySettings reads mode i of the primary display, or the current
// mode for enumCurrentSettings.
func enumDisplaySettings(i uintptr) (mode, bool) {
	dm := devMode{Size: uint16(unsafe.Sizeof(devMode{}))}
	// Called directly (not through boolCall) so //go:uintptrescapes on Call keeps dm alive on the heap.
	if r, _, _ := procEnumDisplaySettingsExW.Call(0, i, uintptr(unsafe.Pointer(&dm)), 0); int32(r) == 0 {
		return mode{}, false
	}
	return mode{W: int(dm.PelsWidth), H: int(dm.PelsHeight), Bits: int(dm.BitsPerPel), Freq: int(dm.DisplayFrequency)}, true
}

// dispChangeName names a ChangeDisplaySettingsEx result (winuser.h DISP_CHANGE_*).
func dispChangeName(code int32) string {
	switch code {
	case 1:
		return "DISP_CHANGE_RESTART"
	case -1:
		return "DISP_CHANGE_FAILED"
	case -2:
		return "DISP_CHANGE_BADMODE"
	case -3:
		return "DISP_CHANGE_NOTUPDATED"
	case -4:
		return "DISP_CHANGE_BADFLAGS"
	case -5:
		return "DISP_CHANGE_BADPARAM"
	case -6:
		return "DISP_CHANGE_BADDUALVIEW"
	}
	return fmt.Sprintf("DISP_CHANGE %d", code)
}
