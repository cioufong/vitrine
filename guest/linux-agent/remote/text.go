package remote

import (
	"bytes"
	"unicode/utf8"
)

// toUTF8 decodes the lines of b that aren't UTF-8. Windows' own commands write in the system's code page and others in
// UTF-8, also within one output. What decode can't read stays as it is. cut says that b ends where the limit was, which may be inside a character.
func toUTF8(b []byte, cut bool, decode func([]byte) ([]byte, bool)) []byte {
	if utf8.Valid(b) {
		return b
	}
	var out []byte
	for _, line := range bytes.SplitAfter(b, []byte{'\n'}) {
		text := line
		if cut && !bytes.HasSuffix(line, []byte{'\n'}) {
			text = withoutCutCharacter(line)
		}
		if !utf8.Valid(text) {
			if d, ok := decode(line); ok {
				text = d
			} else {
				text = line
			}
		}
		out = append(out, text...)
	}
	return out
}

// withoutCutCharacter drops the beginning of a UTF-8 character at the end of b.
func withoutCutCharacter(b []byte) []byte {
	for n := 1; n < utf8.UTFMax && n <= len(b); n++ {
		if utf8.RuneStart(b[len(b)-n]) {
			if !utf8.FullRune(b[len(b)-n:]) {
				return b[:len(b)-n]
			}
			break
		}
	}
	return b
}
