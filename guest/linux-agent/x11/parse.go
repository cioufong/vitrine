package x11

import (
	"encoding/binary"
	"strconv"
	"strings"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// Platform-independent helpers (tested on any OS).

// parseXftDPI extracts Xft.dpi from RESOURCE_MANAGER contents (0 if absent).
func parseXftDPI(resources string) float64 {
	for _, line := range strings.Split(resources, "\n") {
		k, v, ok := strings.Cut(line, ":")
		if ok && strings.TrimSpace(k) == "Xft.dpi" {
			if f, err := strconv.ParseFloat(strings.TrimSpace(v), 64); err == nil {
				return f
			}
		}
	}
	return 0
}

// xsettingsInt finds an integer in a _XSETTINGS_SETTINGS property (0 if it is
// absent or the data is damaged). Format: byte order, 3 unused, serial, count;
// then per setting type, 1 unused, name length, name, serial, value, with names
// and strings padded to 4 bytes.
func xsettingsInt(data []byte, name string) int32 {
	if len(data) < 12 {
		return 0
	}
	var order binary.ByteOrder = binary.LittleEndian
	if data[0] == 1 {
		order = binary.BigEndian
	}
	padded := func(n uint64) uint64 { return (n + 3) &^ 3 }
	size := uint64(len(data))
	at := uint64(12)
	for i := order.Uint32(data[8:]); i > 0; i-- {
		if at+4 > size {
			return 0
		}
		kind, length := data[at], uint64(order.Uint16(data[at+2:]))
		value := at + 4 + padded(length) + 4
		if value+4 > size {
			return 0
		}
		switch kind {
		case 0: // integer
			if string(data[at+4:at+4+length]) == name {
				return int32(order.Uint32(data[value:]))
			}
			at = value + 4
		case 1: // string
			at = value + 4 + padded(uint64(order.Uint32(data[value:])))
		case 2: // color
			at = value + 8
		default:
			return 0
		}
	}
	return 0
}

// inheritOwner fills in pid/appName for menus that carry neither (many
// toolkits set no WM_CLASS / _NET_WM_PID on override-redirect popups). A popup
// almost always belongs to the focused application, so it inherits from the
// focused window; the host can then group it with that app.
func inheritOwner(wins []protocol.WindowInfo) {
	var owner *protocol.WindowInfo
	for i := range wins {
		if wins[i].IsFocused {
			owner = &wins[i]
			break
		}
	}
	if owner == nil {
		return
	}
	for i := range wins {
		w := &wins[i]
		if w.Kind == protocol.KindMenu && w.PID == 0 && w.AppName == "" {
			w.PID, w.AppName = owner.PID, owner.AppName
		}
	}
}

// textChunks splits text into chunks of at most chunk runes, keeping only the
// first maxRunes runes. It also returns the original rune count.
func textChunks(text string, maxRunes, chunk int) ([]string, int) {
	runes := []rune(text)
	total := len(runes)
	if len(runes) > maxRunes {
		runes = runes[:maxRunes]
	}
	var out []string
	for i := 0; i < len(runes); i += chunk {
		out = append(out, string(runes[i:min(i+chunk, len(runes))]))
	}
	return out, total
}

// wmClass returns the class part of WM_CLASS ("instance\0Class\0").
func wmClass(v string) string {
	parts := strings.Split(strings.TrimRight(v, "\x00"), "\x00")
	return parts[len(parts)-1]
}
