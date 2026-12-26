package jobs

import (
	"bytes"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

// A code page like 950: a lead byte from 0x81, then any. 0xA4 0xA4 is 中, 0xA4 0xE5 is 文, others are □.
var testPage = codePage{
	lead: func(b byte) bool { return b >= 0x81 },
	decode: func(b []byte) ([]byte, bool) {
		var out []byte
		for len(b) > 0 {
			switch {
			case b[0] < 0x80:
				out, b = append(out, b[0]), b[1:]
			case len(b) == 1:
				return append(out, '?'), true
			default:
				c := "□"
				if b[0] == 0xA4 && b[1] == 0xA4 {
					c = "中"
				} else if b[0] == 0xA4 && b[1] == 0xE5 {
					c = "文"
				}
				out, b = append(out, c...), b[2:]
			}
		}
		return out, true
	},
}

func TestTextWriterDoesNotCutCharacters(t *testing.T) {
	const big5 = "\xA4\xA4\xA4\xE5" // 中文
	for name, c := range map[string]struct{ in, want string }{
		"UTF-8":          {"第一步 完成\n第二步\n", "第一步 完成\n第二步\n"},
		"code page":      {"a " + big5 + " b\n" + big5 + "\n", "a 中文 b\n中文\n"},
		"both":           {"第一步\n" + big5 + "\n完成", "第一步\n中文\n完成"},
		"without an end": {"x" + big5, "x中文"},
		"like UTF-8":     {"\xC4\xB3" + big5 + "\n", ""}, // 0xC4 0xB3 is one in both
	} {
		// Every place where a program may pause.
		for cut := 0; cut <= len(c.in); cut++ {
			var out bytes.Buffer
			w := &textWriter{page: testPage, w: &out}
			w.Write([]byte(c.in[:cut]))
			w.mu.Lock()
			w.w.Write(w.begin()) // as when lineWait is over
			w.mu.Unlock()
			w.Write([]byte(c.in[cut:]))
			w.finish()
			if name == "like UTF-8" {
				if !strings.HasSuffix(out.String(), "中文\n") {
					t.Errorf("%s, cut at %d: %q", name, cut, out.String())
				}
			} else if out.String() != c.want {
				t.Errorf("%s, cut at %d: %q", name, cut, out.String())
			}
		}
	}
}

func TestTextWriterLongLineAndPrompt(t *testing.T) {
	var out bytes.Buffer
	w := &textWriter{page: testPage, w: &out}
	long := strings.Repeat("步", 100_000)
	for b := []byte(long); len(b) > 0; {
		n := min(4096, len(b))
		w.Write(b[:n])
		b = b[n:]
	}
	w.finish()
	if out.String() != long || !utf8.Valid(out.Bytes()) {
		t.Error("a long line changed")
	}

	got := make(chan string, 1)
	w = &textWriter{page: testPage, w: writerFunc(func(p []byte) { got <- string(p) })}
	w.Write([]byte("Name: "))
	select {
	case s := <-got:
		if s != "Name: " {
			t.Errorf("%q", s)
		}
	case <-time.After(10 * time.Second):
		t.Error("a prompt never came")
	}
}

type writerFunc func([]byte)

func (f writerFunc) Write(p []byte) (int, error) { f(p); return len(p), nil }
