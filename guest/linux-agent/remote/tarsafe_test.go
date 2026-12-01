//go:build !windows

package remote

import (
	"archive/tar"
	"bytes"
	"os"
	"path/filepath"
	"testing"
)

type entry struct {
	name, link string
	typ        byte
	body       string
}

func tarOf(t *testing.T, entries ...entry) *bytes.Buffer {
	t.Helper()
	var b bytes.Buffer
	tw := tar.NewWriter(&b)
	for _, e := range entries {
		h := &tar.Header{Name: e.name, Linkname: e.link, Typeflag: e.typ, Mode: 0o644, Size: int64(len(e.body))}
		if e.typ != tar.TypeReg {
			h.Size = 0
		}
		if err := tw.WriteHeader(h); err != nil {
			t.Fatal(err)
		}
		tw.Write([]byte(e.body))
	}
	tw.Close()
	return &b
}

func TestExtractTarRejects(t *testing.T) {
	cases := map[string][]entry{
		"absolute":        {{name: "/tmp/evil", typ: tar.TypeReg, body: "x"}},
		"dotdot":          {{name: "d/../../evil", typ: tar.TypeReg, body: "x"}},
		"symlink escape":  {{name: "d", typ: tar.TypeDir}, {name: "d/l", link: "../../outside", typ: tar.TypeSymlink}},
		"absolute link":   {{name: "l", link: "/etc", typ: tar.TypeSymlink}},
		"through symlink": {{name: "l", link: ".", typ: tar.TypeSymlink}, {name: "l/f", typ: tar.TypeReg, body: "x"}},
		"device":          {{name: "dev", typ: tar.TypeChar}},
		"duplicate":       {{name: "f", typ: tar.TypeReg, body: "1"}, {name: "f", typ: tar.TypeReg, body: "2"}},
	}
	for name, entries := range cases {
		parent := t.TempDir()
		dir := filepath.Join(parent, "in")
		os.Mkdir(dir, 0o755)
		if err := ExtractTar(tarOf(t, entries...), dir); err == nil {
			t.Errorf("%s: accepted", name)
		}
		if _, err := os.Lstat(filepath.Join(parent, "evil")); err == nil {
			t.Errorf("%s: wrote outside the destination", name)
		}
	}
}

func TestExtractTarWritesTree(t *testing.T) {
	dir := t.TempDir()
	err := ExtractTar(tarOf(t,
		entry{name: "top/", typ: tar.TypeDir},
		entry{name: "top/a.txt", typ: tar.TypeReg, body: "hello"},
		entry{name: "top/empty/", typ: tar.TypeDir},
		entry{name: "top/link", link: "a.txt", typ: tar.TypeSymlink},
	), dir)
	if err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "top/link")); string(b) != "hello" {
		t.Errorf("link reads %q", b)
	}
	if fi, err := os.Stat(filepath.Join(dir, "top/empty")); err != nil || !fi.IsDir() {
		t.Errorf("empty dir: %v", err)
	}
}
