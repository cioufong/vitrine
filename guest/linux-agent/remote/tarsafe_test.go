//go:build !windows

package remote

import (
	"archive/tar"
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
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
		"through symlink": {{name: "l", link: ".", typ: tar.TypeSymlink}, {name: "l/f", typ: tar.TypeReg, body: "x"}},
		"device":          {{name: "dev", typ: tar.TypeChar}},
		"duplicate":       {{name: "f", typ: tar.TypeReg, body: "1"}, {name: "f", typ: tar.TypeReg, body: "2"}},
	}
	for name, entries := range cases {
		parent := t.TempDir()
		dir := filepath.Join(parent, "in")
		os.Mkdir(dir, 0o755)
		if _, err := ExtractTar(tarOf(t, entries...), dir); err == nil {
			t.Errorf("%s: accepted", name)
		}
		if _, err := os.Lstat(filepath.Join(parent, "evil")); err == nil {
			t.Errorf("%s: wrote outside the destination", name)
		}
	}
}

// Links pointing outside the folder (a venv's bin/python3 -> /usr/bin/python3)
// are left out and reported, and the rest is copied.
func TestExtractTarSkipsEscapingLinks(t *testing.T) {
	parent := t.TempDir()
	dir := filepath.Join(parent, "in")
	os.Mkdir(dir, 0o755)
	skipped, err := ExtractTar(tarOf(t,
		entry{name: "d/", typ: tar.TypeDir},
		entry{name: "d/f", typ: tar.TypeReg, body: "x"},
		entry{name: "d/abs", link: "/usr/bin/python3", typ: tar.TypeSymlink},
		entry{name: "d/up", link: "../../outside", typ: tar.TypeSymlink},
		entry{name: "d/ok", link: "f", typ: tar.TypeSymlink},
	), dir)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Join(skipped, ",") != "d/abs,d/up" {
		t.Errorf("skipped %v", skipped)
	}
	for _, gone := range []string{"d/abs", "d/up"} {
		if _, err := os.Lstat(filepath.Join(dir, gone)); err == nil {
			t.Errorf("%s was created", gone)
		}
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "d", "ok")); string(b) != "x" {
		t.Errorf("inside link reads %q", b)
	}
}

func TestExtractTarWritesTree(t *testing.T) {
	dir := t.TempDir()
	_, err := ExtractTar(tarOf(t,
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

// The host (and macOS agent) create folder archives with the system tar
// (bsdtar on macOS); the result must unpack here.
func TestExtractSystemTarOutput(t *testing.T) {
	tarBin, err := exec.LookPath("tar")
	if err != nil {
		t.Skip("no tar")
	}
	src := filepath.Join(t.TempDir(), "tree")
	os.MkdirAll(filepath.Join(src, "sub", "empty"), 0o755)
	os.WriteFile(filepath.Join(src, "sub", "下載 "+strings.Repeat("長", 60)+".txt"), []byte("A"), 0o644)
	os.Symlink("sub", filepath.Join(src, "link"))
	out, err := exec.Command(tarBin, "-c", "-f", "-", "-C", filepath.Dir(src), "tree").Output()
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	if _, err := ExtractTar(bytes.NewReader(out), dir); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "tree", "link", "下載 "+strings.Repeat("長", 60)+".txt")); string(b) != "A" {
		t.Errorf("got %q", b)
	}
}
