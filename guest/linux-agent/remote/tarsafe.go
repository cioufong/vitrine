package remote

import (
	"archive/tar"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
)

// safeName checks a tar entry name (always "/"-separated) and returns it
// cleaned: relative, no "..", not empty.
func safeName(name string) (string, error) {
	if strings.Contains(name, `\`) {
		name = strings.ReplaceAll(name, `\`, "/")
	}
	if name == "" || path.IsAbs(name) || filepath.VolumeName(name) != "" {
		return "", fmt.Errorf("unsafe path %q in archive", name)
	}
	for _, part := range strings.Split(name, "/") {
		if part == ".." {
			return "", fmt.Errorf("unsafe path %q in archive", name)
		}
	}
	clean := path.Clean(name)
	if clean == "." {
		return "", fmt.Errorf("unsafe path %q in archive", name)
	}
	return clean, nil
}

// realParents fails unless every folder between dir and rel exists as a real
// folder (not a symlink), so nothing is ever written through a link.
func realParents(dir, rel string) error {
	cur := dir
	parts := strings.Split(rel, "/")
	for _, part := range parts[:len(parts)-1] {
		cur = filepath.Join(cur, part)
		fi, err := os.Lstat(cur)
		if err != nil {
			return fmt.Errorf("%s: parent folder missing from archive", rel)
		}
		if !fi.IsDir() {
			return fmt.Errorf("%s: goes through a link or file", rel)
		}
	}
	return nil
}

// ExtractTar unpacks regular files, folders and symlinks from r into dir.
// It refuses absolute paths, "..", other entry types, duplicates and anything
// that would be written through a symlink. Symlinks pointing outside dir are
// left out and returned. Ownership is not restored.
func ExtractTar(r io.Reader, dir string) (skipped []string, err error) {
	err = extractTar(r, dir, &skipped)
	return skipped, err
}

func extractTar(r io.Reader, dir string, skipped *[]string) error {
	tr := tar.NewReader(r)
	for {
		h, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
		if h.Typeflag == tar.TypeXGlobalHeader {
			continue
		}
		rel, err := safeName(h.Name)
		if err != nil {
			return err
		}
		if err := realParents(dir, rel); err != nil {
			return err
		}
		target := filepath.Join(dir, filepath.FromSlash(rel))
		perm := fs.FileMode(h.Mode) & 0o777
		switch h.Typeflag {
		case tar.TypeDir:
			if fi, err := os.Lstat(target); err == nil {
				if !fi.IsDir() {
					return fmt.Errorf("%s: already exists", rel)
				}
				continue
			}
			if err := os.Mkdir(target, 0o755); err != nil {
				return err
			}
		case tar.TypeReg, tar.TypeRegA:
			f, err := os.OpenFile(target, os.O_WRONLY|os.O_CREATE|os.O_EXCL, perm|0o600)
			if err != nil {
				return fmt.Errorf("%s: %w", rel, err)
			}
			_, err = io.Copy(f, tr)
			if cerr := f.Close(); err == nil {
				err = cerr
			}
			if err != nil {
				return err
			}
		case tar.TypeSymlink:
			link := filepath.ToSlash(h.Linkname)
			if link == "" {
				return fmt.Errorf("%s: empty link", rel)
			}
			if path.IsAbs(link) || filepath.VolumeName(h.Linkname) != "" {
				*skipped = append(*skipped, rel)
				continue
			}
			if resolved := path.Clean(path.Join(path.Dir(rel), link)); resolved == ".." || strings.HasPrefix(resolved, "../") {
				*skipped = append(*skipped, rel)
				continue
			}
			if err := os.Symlink(filepath.FromSlash(link), target); err != nil {
				return fmt.Errorf("%s: %w", rel, err)
			}
		default:
			return fmt.Errorf("%s: unsupported entry type %q in archive", rel, h.Typeflag)
		}
	}
}

// WriteTar writes src (a folder) to w as a tar stream whose entries start with
// src's name. Regular files, folders and symlinks are kept; other kinds
// (sockets, devices) are skipped.
func WriteTar(w io.Writer, src string) error {
	tw := tar.NewWriter(w)
	base := filepath.Dir(src)
	err := filepath.WalkDir(src, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		info, err := d.Info()
		if err != nil {
			return err
		}
		link := ""
		switch {
		case info.Mode()&fs.ModeSymlink != 0:
			if link, err = os.Readlink(p); err != nil {
				return err
			}
		case info.IsDir(), info.Mode().IsRegular():
		default:
			return nil
		}
		h, err := tar.FileInfoHeader(info, link)
		if err != nil {
			return err
		}
		rel, err := filepath.Rel(base, p)
		if err != nil {
			return err
		}
		h.Name = filepath.ToSlash(rel)
		if info.IsDir() {
			h.Name += "/"
		}
		h.Uid, h.Gid, h.Uname, h.Gname = 0, 0, "", ""
		if err := tw.WriteHeader(h); err != nil {
			return err
		}
		if info.Mode().IsRegular() {
			f, err := os.Open(p)
			if err != nil {
				return err
			}
			_, err = io.Copy(tw, f)
			f.Close()
			return err
		}
		return nil
	})
	if err != nil {
		return err
	}
	return tw.Close()
}
