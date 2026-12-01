//go:build !windows

package remote

import (
	"bytes"
	"crypto/rand"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

func TestResolveGuestPath(t *testing.T) {
	home := "/home/u"
	for in, want := range map[string]string{
		"~":              "/home/u",
		"~/x":            "/home/u/x",
		"x/y":            "/home/u/x/y",
		"/abs/./p":       "/abs/p",
		"~/下載/a b.txt":   "/home/u/下載/a b.txt",
		"/tmp/trailing/": "/tmp/trailing",
	} {
		if got, err := ResolveGuestPath(in, home); err != nil || got != want {
			t.Errorf("%q → %q, %v; want %q", in, got, err, want)
		}
	}
	if _, err := ResolveGuestPath("", home); err == nil {
		t.Error("empty path accepted")
	}
}

func TestDestinationSemantics(t *testing.T) {
	dir := t.TempDir()
	if got, err := Destination(dir, "f"); err != nil || got != filepath.Join(dir, "f") {
		t.Errorf("into folder: %q %v", got, err)
	}
	if got, err := Destination(filepath.Join(dir, "new"), "f"); err != nil || got != filepath.Join(dir, "new") {
		t.Errorf("new path: %q %v", got, err)
	}
	if _, err := Destination(filepath.Join(dir, "missing", "x"), "f"); err == nil {
		t.Error("missing parent accepted")
	}
	for _, bad := range []string{"", ".", "..", "a/b"} {
		if _, err := Destination(dir, bad); err == nil {
			t.Errorf("name %q accepted", bad)
		}
	}
}

// send pushes content through a Receiver in MaxFileChunk pieces.
func push(t *testing.T, p protocol.FilePush, content io.Reader) error {
	t.Helper()
	r, err := NewReceiver(p, "/")
	if err != nil {
		return err
	}
	buf := make([]byte, protocol.MaxFileChunk)
	for seq := uint32(0); ; seq++ {
		n, rerr := io.ReadFull(content, buf)
		last := rerr != nil
		done, err := r.Write(protocol.FileChunk{ID: p.ID, Seq: seq, Last: last, Data: append([]byte{}, buf[:n]...)})
		if err != nil {
			r.Abort()
			return err
		}
		if done != last {
			t.Fatalf("done=%v at last=%v", done, last)
		}
		if last {
			return nil
		}
	}
}

func partials(t *testing.T, dir string) []string {
	ents, _ := os.ReadDir(dir)
	var out []string
	for _, e := range ents {
		if strings.HasPrefix(e.Name(), ".vitrine-partial") {
			out = append(out, e.Name())
		}
	}
	return out
}

func TestPushFileAtomic(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "f.txt")
	os.WriteFile(target, []byte("old"), 0o644)
	r, err := NewReceiver(protocol.FilePush{ID: 1, Path: target, Name: "f.txt", Kind: protocol.FileKindFile, Size: 3}, "/")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Write(protocol.FileChunk{ID: 1, Seq: 0, Data: []byte("ne")}); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(target); string(b) != "old" {
		t.Fatalf("target changed before the last chunk: %q", b)
	}
	if done, err := r.Write(protocol.FileChunk{ID: 1, Seq: 1, Last: true, Data: []byte("w")}); !done || err != nil {
		t.Fatal(done, err)
	}
	if b, _ := os.ReadFile(target); string(b) != "new" {
		t.Fatalf("got %q", b)
	}
	if p := partials(t, dir); len(p) != 0 {
		t.Errorf("left %v", p)
	}
}

func TestPushBoundarySizes(t *testing.T) {
	for _, size := range []int{0, protocol.MaxFileChunk, protocol.MaxFileChunk + 1} {
		dir := t.TempDir()
		data := make([]byte, size)
		rand.Read(data)
		p := protocol.FilePush{ID: 2, Path: dir, Name: "b.bin", Kind: protocol.FileKindFile, Size: int64(size), Mode: ptr(uint32(0o600))}
		if err := push(t, p, bytes.NewReader(data)); err != nil {
			t.Fatalf("size %d: %v", size, err)
		}
		got, _ := os.ReadFile(filepath.Join(dir, "b.bin"))
		if !bytes.Equal(got, data) {
			t.Errorf("size %d: content differs", size)
		}
		if fi, _ := os.Stat(filepath.Join(dir, "b.bin")); fi.Mode().Perm() != 0o600 {
			t.Errorf("mode %v", fi.Mode())
		}
	}
}

func TestPushSizeMismatchFails(t *testing.T) {
	dir := t.TempDir()
	p := protocol.FilePush{ID: 2, Path: dir, Name: "b", Kind: protocol.FileKindFile, Size: 10}
	if err := push(t, p, strings.NewReader("short")); err == nil {
		t.Error("short file accepted")
	}
	if _, err := os.Stat(filepath.Join(dir, "b")); err == nil {
		t.Error("short file placed")
	}
	if p := partials(t, dir); len(p) != 0 {
		t.Errorf("left %v", p)
	}
}

func TestOutOfOrderChunkFails(t *testing.T) {
	dir := t.TempDir()
	r, err := NewReceiver(protocol.FilePush{ID: 1, Path: dir, Name: "f", Kind: protocol.FileKindFile, Size: -1}, "/")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := r.Write(protocol.FileChunk{ID: 1, Seq: 1, Data: []byte("x")}); err == nil {
		t.Error("chunk 1 before 0 accepted")
	}
	r.Abort()
	if p := partials(t, dir); len(p) != 0 {
		t.Errorf("left %v", p)
	}
}

func TestPushExistingFolderRefused(t *testing.T) {
	dir := t.TempDir()
	os.Mkdir(filepath.Join(dir, "d"), 0o755)
	var tarball bytes.Buffer
	src := t.TempDir()
	os.Mkdir(filepath.Join(src, "d"), 0o755)
	if err := WriteTar(&tarball, filepath.Join(src, "d")); err != nil {
		t.Fatal(err)
	}
	// Destination is dir (an existing folder) → dir/d, which exists.
	err := push(t, protocol.FilePush{ID: 3, Path: dir, Name: "d", Kind: protocol.FileKindTar, Size: -1}, &tarball)
	if err == nil {
		t.Error("existing folder overwritten")
	}
}

// pull reads a Sender to the end.
func pull(t *testing.T, path string) (protocol.FileHeader, []byte) {
	t.Helper()
	h, next, closeFn, err := NewSender(protocol.FilePull{ID: 5, Path: path}, "/")
	if err != nil {
		t.Fatal(err)
	}
	defer closeFn()
	var out bytes.Buffer
	for seq := uint32(0); ; seq++ {
		c, err := next()
		if err != nil {
			t.Fatal(err)
		}
		if c.Seq != seq || c.ID != 5 || len(c.Data) > protocol.MaxFileChunk {
			t.Fatalf("chunk %+v", c.Seq)
		}
		out.Write(c.Data)
		if c.Last {
			return h, out.Bytes()
		}
	}
}

func TestPullFileBoundarySizes(t *testing.T) {
	for _, size := range []int{0, protocol.MaxFileChunk, 2*protocol.MaxFileChunk + 5} {
		f := filepath.Join(t.TempDir(), "x.bin")
		data := make([]byte, size)
		rand.Read(data)
		os.WriteFile(f, data, 0o640)
		h, got := pull(t, f)
		if h.Kind != protocol.FileKindFile || h.Name != "x.bin" || h.Size != int64(size) || h.Mode == nil || *h.Mode != 0o640 {
			t.Errorf("header %+v", h)
		}
		if !bytes.Equal(got, data) {
			t.Errorf("size %d differs", size)
		}
	}
}

func TestPushFolderRoundTrip(t *testing.T) {
	src := filepath.Join(t.TempDir(), "tree")
	os.MkdirAll(filepath.Join(src, "sub", "empty"), 0o755)
	os.WriteFile(filepath.Join(src, "sub", "a.txt"), []byte("A"), 0o644)
	os.Symlink("sub/a.txt", filepath.Join(src, "link"))
	h, tarball := pull(t, src)
	if h.Kind != protocol.FileKindTar || h.Name != "tree" || h.Size != -1 {
		t.Fatalf("header %+v", h)
	}
	dst := t.TempDir()
	if err := push(t, protocol.FilePush{ID: 6, Path: filepath.Join(dst, "copy"), Name: "tree", Kind: protocol.FileKindTar, Size: -1}, bytes.NewReader(tarball)); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(dst, "copy", "link")); string(b) != "A" {
		t.Errorf("link reads %q", b)
	}
	if fi, err := os.Stat(filepath.Join(dst, "copy", "sub", "empty")); err != nil || !fi.IsDir() {
		t.Errorf("empty dir: %v", err)
	}
	if p := partials(t, dst); len(p) != 0 {
		t.Errorf("left %v", p)
	}
}

func ptr[T any](v T) *T { return &v }
