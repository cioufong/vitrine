package remote

import (
	"bytes"
	"testing"
)

func TestToUTF8(t *testing.T) {
	// "中文" and "檔" in code page 950.
	decode := func(b []byte) ([]byte, bool) {
		if bytes.Contains(b, []byte{0xff}) {
			return nil, false
		}
		b = bytes.ReplaceAll(b, []byte("\xa4\xa4\xa4\xe5"), []byte("中文"))
		return bytes.ReplaceAll(b, []byte("\xc0\xc9"), []byte("檔")), true
	}
	for _, c := range []struct {
		in, want string
		cut      bool
	}{
		{"", "", false},
		{"plain\r\n", "plain\r\n", false},
		{"中文\n", "中文\n", false},
		{"\xa4\xa4\xa4\xe5\r\n中文 as UTF-8\r\n\xc0\xc9", "中文\r\n中文 as UTF-8\r\n檔", false},
		{"\xff\n\xc0\xc9\n", "\xff\n檔\n", false},
		{"中文"[:5], "中", true}, // cut inside a UTF-8 character: not another code page
		{"中\n文"[:5], "中\n", true},
	} {
		if got := toUTF8([]byte(c.in), c.cut, decode); string(got) != c.want {
			t.Errorf("%q: got %q, want %q", c.in, got, c.want)
		}
	}
}
