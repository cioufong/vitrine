package jobs

import (
	"bytes"
	"io"
	"sync"
	"time"
	"unicode/utf8"
)

const (
	lineWait = 300 * time.Millisecond
	maxLine  = 64 << 10
)

// codePage is the system's, in which console programs write to a pipe.
type codePage struct {
	decode func([]byte) ([]byte, bool)
	// lead says that a byte is the first of two that make a character.
	lead func(byte) bool
}

// textWriter makes UTF-8 of output whose lines are either that or in the code
// page. A line without an end, such as a prompt, waits a moment for the rest;
// what then comes is read as the beginning of the line was.
type textWriter struct {
	page codePage

	mu      sync.Mutex
	w       io.Writer
	pending []byte
	timer   *time.Timer
	line    lineKind // of the line whose beginning is written already
}

type lineKind int

const (
	lineUnknown lineKind = iota // nothing but ASCII so far
	lineUTF8
	lineCodePage
)

func (t *textWriter) Write(p []byte) (int, error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.timer != nil {
		t.timer.Stop()
	}
	t.pending = append(t.pending, p...)
	var out []byte
	for {
		i := bytes.IndexByte(t.pending, '\n')
		if i < 0 {
			break
		}
		text, _ := t.convert(t.pending[:i+1], true)
		out = append(out, text...)
		t.pending = t.pending[i+1:]
		t.line = lineUnknown
	}
	if len(t.pending) > maxLine {
		out = append(out, t.begin()...)
	}
	t.pending = bytes.Clone(t.pending)
	if len(out) > 0 {
		t.w.Write(out)
	}
	if len(t.pending) > 0 {
		t.timer = time.AfterFunc(lineWait, func() {
			t.mu.Lock()
			defer t.mu.Unlock()
			if text := t.begin(); len(text) > 0 {
				t.w.Write(text)
			}
		})
	}
	return len(p), nil
}

// begin takes what there is of a line, but for a character that isn't whole.
func (t *textWriter) begin() []byte {
	text, n := t.convert(t.pending, false)
	t.pending = t.pending[n:]
	return text
}

// finish writes the rest, whole or not.
func (t *textWriter) finish() {
	t.mu.Lock()
	defer t.mu.Unlock()
	if len(t.pending) > 0 {
		text, _ := t.convert(t.pending, true)
		t.w.Write(text)
		t.pending = nil
	}
}

// convert returns the text of b, which is of one line, and how much of b that
// is. Unless ended, b may stop inside a character.
func (t *textWriter) convert(b []byte, ended bool) ([]byte, int) {
	if t.line != lineCodePage {
		n := len(b)
		if !ended {
			n = wholeUTF8(b)
		}
		// Also when it seemed to be UTF-8 so far: some characters of a code page look like that.
		if utf8.Valid(b[:n]) {
			if bytes.ContainsFunc(b[:n], func(r rune) bool { return r >= utf8.RuneSelf }) {
				t.line = lineUTF8
			}
			return b[:n], n
		}
		t.line = lineCodePage
	}
	n := len(b)
	if !ended {
		n = 0
		for n < len(b) {
			size := 1
			if t.page.lead(b[n]) {
				size = 2
			}
			if n+size > len(b) {
				break
			}
			n += size
		}
	}
	if n == 0 {
		return nil, 0
	}
	if text, ok := t.page.decode(b[:n]); ok {
		return text, n
	}
	return b[:n], n
}

// wholeUTF8 is the length of b without the beginning of a character at its end.
func wholeUTF8(b []byte) int {
	for n := 1; n < utf8.UTFMax && n <= len(b); n++ {
		if last := b[len(b)-n:]; utf8.RuneStart(last[0]) {
			if !utf8.FullRune(last) {
				return len(b) - n
			}
			break
		}
	}
	return len(b)
}
