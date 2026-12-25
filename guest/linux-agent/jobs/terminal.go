package jobs

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// A terminal is a job whose command has a pseudo-terminal: it can be typed
// into, and come back to. Its output has no end to keep the start of, so it is
// written in parts and the newest two are kept.

const (
	// maxInput is the most one request types.
	maxInput = 64 << 10
	// inputWait is how long the program has to read what is typed.
	inputWait = 5 * time.Second
	maxSize   = 1000
)

// partBytes is when a new part begins (a variable for tests).
var partBytes int64 = 8 << 20

var (
	errBadSize = fmt.Errorf("a terminal needs a size, 2 to %d columns and rows", maxSize)
	errEnded   = errors.New("the terminal has ended")
)

// windowSize is what sizeFile has. Set is different every time, so that the
// same size again counts as new: full-screen programs then draw themselves.
type windowSize struct {
	Cols int   `json:"cols"`
	Rows int   `json:"rows"`
	Set  int64 `json:"set"`
}

func (s windowSize) ok() bool {
	return s.Cols >= 2 && s.Cols <= maxSize && s.Rows >= 2 && s.Rows <= maxSize
}

// write types into a terminal and sets its size.
func write(ctx context.Context, folder string, info protocol.JobInfo, req protocol.JobRequest) error {
	switch {
	case !info.Terminal:
		return errors.New("this job has no terminal to type into")
	case info.State != protocol.JobRunning:
		return errEnded
	case len(req.Input) > maxInput:
		return fmt.Errorf("at most %d bytes at once", maxInput)
	}
	if req.Cols != 0 || req.Rows != 0 {
		size := windowSize{Cols: req.Cols, Rows: req.Rows, Set: time.Now().UnixNano()}
		if !size.ok() {
			return errBadSize
		}
		if err := writeJSON(filepath.Join(folder, sizeFile), size); err != nil {
			return err
		}
	}
	if len(req.Input) == 0 {
		return nil
	}
	return typeInput(ctx, folder, req.Input)
}

// followSize applies the terminal's size, now and whenever it is set, until done.
func followSize(folder string, done <-chan struct{}, apply func(cols, rows int)) {
	var last windowSize
	for {
		var now windowSize
		if readJSON(filepath.Join(folder, sizeFile), &now) == nil && now.ok() && now != last {
			if now.Cols == last.Cols && now.Rows == last.Rows {
				// The program only hears of a size that is another one.
				apply(now.Cols, now.Rows-1)
				time.Sleep(poll / 2)
			}
			apply(now.Cols, now.Rows)
			last = now
		}
		select {
		case <-done:
			return
		case <-time.After(poll):
		}
	}
}

type part struct {
	start, size int64
	path        string
}

func (p part) end() int64 { return p.start + p.size }

// parts returns the parts of a terminal's output that are kept, oldest first.
func parts(folder string) []part {
	var all []part
	entries, _ := os.ReadDir(folder)
	for _, e := range entries {
		name, ok := strings.CutPrefix(e.Name(), partPrefix)
		if !ok {
			continue
		}
		start, err := strconv.ParseInt(name, 10, 64)
		if err != nil {
			continue
		}
		// Not DirEntry's size: Windows doesn't keep that up to date while the file is written.
		path := filepath.Join(folder, e.Name())
		if st, err := os.Stat(path); err == nil {
			all = append(all, part{start, st.Size(), path})
		}
	}
	slices.SortFunc(all, func(a, b part) int { return cmp.Compare(a.start, b.start) })
	// One that could not be removed is of no use without what came after it.
	for i := len(all) - 1; i > 0; i-- {
		if all[i-1].end() != all[i].start {
			return all[i:]
		}
	}
	return all
}

// partWriter writes a terminal's output. Like cappedFile it never fails: a full
// disk must not end the program.
type partWriter struct {
	folder string
	f      *os.File
	part
}

func newPartWriter(folder string) (*partWriter, error) {
	w := &partWriter{folder: folder}
	return w, w.next(0)
}

func (w *partWriter) next(start int64) error {
	path := filepath.Join(w.folder, fmt.Sprintf("%s%016d", partPrefix, start))
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o600)
	if err != nil {
		return err
	}
	if w.f != nil {
		w.f.Close()
		for _, old := range parts(w.folder) {
			if old.start < w.start {
				os.Remove(old.path)
			}
		}
	}
	w.f, w.part = f, part{start: start, path: path}
	return nil
}

func (w *partWriter) Write(p []byte) (int, error) {
	if w.size >= partBytes {
		w.next(w.end()) // if it can't, this one goes on
	}
	n, _ := w.f.Write(p)
	w.size += int64(n)
	return len(p), nil
}

func (w *partWriter) close() { w.f.Close() }

func readTerminal(folder string, req protocol.JobRequest, res *protocol.JobResult) error {
	err := readParts(folder, req, res)
	if errors.Is(err, os.ErrNotExist) { // the oldest part went just then
		err = readParts(folder, req, res)
	}
	return err
}

func readParts(folder string, req protocol.JobRequest, res *protocol.JobResult) error {
	kept := parts(folder)
	if len(kept) == 0 {
		return nil
	}
	oldest, size := kept[0].start, kept[len(kept)-1].end()
	limit := int64(max(1, min(req.MaxBytes, MaxRead)))
	res.OutputSize, res.OutputTruncated = size, oldest > 0
	read := func(from, count int64) ([]byte, error) {
		var out bytes.Buffer
		for _, p := range kept {
			if from+count <= p.start || from >= p.end() {
				continue
			}
			f, err := os.Open(p.path)
			if err != nil {
				return nil, err
			}
			at := max(from, p.start)
			_, err = io.Copy(&out, io.NewSectionReader(f, at-p.start, min(from+count, p.end())-at))
			f.Close()
			if err != nil {
				return nil, err
			}
		}
		return out.Bytes(), nil
	}
	var err error
	if req.Offset != nil {
		res.Offset = max(oldest, min(*req.Offset, size))
		res.Output, err = read(res.Offset, min(limit, size-res.Offset))
		return err
	}
	// The end, not from the middle of a line or an escape sequence, with the modes that hold there.
	all, err := read(oldest, size-oldest)
	if err != nil {
		return err
	}
	cut := max(0, len(all)-int(min(limit, tailBytes)))
	if cut > 0 {
		if i := bytes.IndexAny(all[cut:], "\n\x1b"); i >= 0 {
			cut += i
			if all[cut] == '\n' {
				cut++
			}
		}
	}
	res.Offset, res.Output, res.TerminalState = oldest+int64(cut), all[cut:], modes(all[:cut])
	return nil
}

// waitForOutput returns once there is output past offset, or the job ended.
func waitForOutput(ctx context.Context, folder string, info protocol.JobInfo, offset int64, wait time.Duration) protocol.JobInfo {
	began := time.Now()
	for info.State == protocol.JobRunning && time.Since(began) < wait && ctx.Err() == nil && outputSize(folder) <= offset {
		// Soon after something was typed its echo is due.
		if time.Since(began) < time.Second {
			time.Sleep(poll / 20)
		} else {
			time.Sleep(poll / 4)
		}
		if now, ok := inspect(folder); ok {
			info = now
		}
	}
	return info
}

func outputSize(folder string) int64 {
	if p := parts(folder); len(p) > 0 {
		return p[len(p)-1].end()
	}
	if st, err := os.Stat(filepath.Join(folder, outputFile)); err == nil {
		return st.Size()
	}
	return 0
}

// keptModes are the private modes (CSI ? n h) that matter to whoever comes
// back: cursor keys, wrapping, the cursor, the other screen, the mouse, pasting.
var keptModes = []string{"1049", "1047", "47", "1", "7", "25", "1000", "1002", "1003", "1004", "1005", "1006", "1015", "2004"}

// modes returns the sequences that bring a fresh terminal into the modes that
// hold after data.
func modes(data []byte) []byte {
	set := map[string]byte{}
	keypad := false
	for {
		i := bytes.IndexByte(data, 0x1b)
		if i < 0 || i+1 >= len(data) {
			break
		}
		kind := data[i+1]
		data = data[i+2:]
		switch kind {
		case '=', '>':
			keypad = kind == '='
		case 'c': // a full reset
			set, keypad = map[string]byte{}, false
		case '[':
			end := bytes.IndexFunc(data, func(r rune) bool { return r < 0x30 || r > 0x3f })
			if end < 1 || data[0] != '?' || (data[end] != 'h' && data[end] != 'l') {
				continue
			}
			for _, n := range strings.Split(string(data[1:end]), ";") {
				if slices.Contains(keptModes, n) {
					set[n] = data[end]
				}
			}
			data = data[end+1:]
		}
	}
	var out bytes.Buffer
	for _, n := range keptModes {
		if v := set[n]; v != 0 && v != map[string]byte{"7": 'h', "25": 'h'}[n] && (v == 'h' || n == "7" || n == "25") {
			fmt.Fprintf(&out, "\x1b[?%s%c", n, v)
		}
	}
	if keypad {
		out.WriteString("\x1b=")
	}
	return out.Bytes()
}
