package remote

import (
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path/filepath"

	"github.com/cioufong/vitrine/guest/linux-agent/protocol"
)

// Receiver writes one pushed file or folder: into a hidden ".vitrine-partial-…"
// item next to the destination, moved into place only after the last chunk.
type Receiver struct {
	push    protocol.FilePush
	final   string
	tmp     string // partial file, or folder the tar is unpacked into
	file    *os.File
	pw      *io.PipeWriter
	untar   chan error
	next    uint32
	written int64
	done    bool
	// Skipped lists links in a pushed folder that pointed outside it and were left out.
	Skipped []string
}

// NewReceiver prepares to receive push, with paths relative to home.
func NewReceiver(push protocol.FilePush, home string) (*Receiver, error) {
	resolved, err := ResolveGuestPath(push.Path, home)
	if err != nil {
		return nil, err
	}
	final, err := Destination(resolved, push.Name)
	if err != nil {
		return nil, err
	}
	r := &Receiver{push: push, final: final}
	pattern := fmt.Sprintf(".vitrine-partial-%d-*", push.ID)
	switch push.Kind {
	case protocol.FileKindFile:
		if fi, err := os.Stat(final); err == nil && fi.IsDir() {
			return nil, fmt.Errorf("%s is a folder", final)
		}
		if r.file, err = os.CreateTemp(filepath.Dir(final), pattern); err != nil {
			return nil, err
		}
		r.tmp = r.file.Name()
	case protocol.FileKindTar:
		if fi, err := os.Lstat(final); err == nil && !fi.IsDir() {
			return nil, fmt.Errorf("%s already exists and isn't a folder", final)
		}
		if r.tmp, err = os.MkdirTemp(filepath.Dir(final), pattern); err != nil {
			return nil, err
		}
		pr, pw := io.Pipe()
		r.pw, r.untar = pw, make(chan error, 1)
		go func() {
			var err error
			r.Skipped, err = ExtractTar(pr, r.tmp)
			if err == nil {
				_, err = io.Copy(io.Discard, pr) // tar padding after the end marker
			}
			pr.CloseWithError(err)
			r.untar <- err
		}()
	default:
		return nil, fmt.Errorf("unknown kind %q", push.Kind)
	}
	return r, nil
}

// Write takes the next chunk; done is true once the item is in place.
func (r *Receiver) Write(c protocol.FileChunk) (done bool, err error) {
	if r.done {
		return false, errors.New("transfer already finished")
	}
	if c.Seq != r.next {
		return false, fmt.Errorf("chunk %d arrived, expected %d", c.Seq, r.next)
	}
	r.next++
	if r.file != nil {
		_, err = r.file.Write(c.Data)
	} else {
		_, err = r.pw.Write(c.Data)
	}
	if err != nil {
		return false, err
	}
	r.written += int64(len(c.Data))
	if !c.Last {
		return false, nil
	}
	if err := r.finish(); err != nil {
		return false, err
	}
	r.done = true
	return true, nil
}

func (r *Receiver) finish() error {
	if r.file != nil {
		err := r.file.Close()
		r.file = nil
		if err != nil {
			return err
		}
		if r.push.Size >= 0 && r.written != r.push.Size {
			return fmt.Errorf("received %d bytes of %d", r.written, r.push.Size)
		}
		mode := fs.FileMode(0o644)
		if r.push.Mode != nil {
			mode = fs.FileMode(*r.push.Mode) & 0o777
		}
		if err := os.Chmod(r.tmp, mode); err != nil {
			return err
		}
		if err := os.Rename(r.tmp, r.final); err != nil {
			return err
		}
		r.tmp = ""
		return nil
	}
	r.pw.Close()
	if err := <-r.untar; err != nil {
		r.untar = nil
		return err
	}
	r.untar = nil
	ents, err := os.ReadDir(r.tmp)
	if err != nil {
		return err
	}
	if len(ents) != 1 {
		return fmt.Errorf("archive has %d top-level items, expected 1", len(ents))
	}
	if err := Merge(filepath.Join(r.tmp, ents[0].Name()), r.final); err != nil {
		return err
	}
	return os.RemoveAll(r.tmp)
}

// Merge moves src to dst. When both are real folders, their contents merge
// (same-named files are replaced, each with one rename); a folder never
// replaces a file or link, a file never replaces a folder, and nothing is
// written through a link already at dst.
func Merge(src, dst string) error {
	sfi, err := os.Lstat(src)
	if err != nil {
		return err
	}
	dfi, err := os.Lstat(dst)
	if errors.Is(err, fs.ErrNotExist) {
		return os.Rename(src, dst)
	}
	if err != nil {
		return err
	}
	switch {
	case sfi.IsDir() && dfi.IsDir():
		ents, err := os.ReadDir(src)
		if err != nil {
			return err
		}
		for _, e := range ents {
			if err := Merge(filepath.Join(src, e.Name()), filepath.Join(dst, e.Name())); err != nil {
				return err
			}
		}
		return nil
	case sfi.IsDir() || dfi.IsDir():
		return fmt.Errorf("%s: a folder and a file (or link) have the same name", dst)
	default:
		return os.Rename(src, dst) // file or link over file or link: replaced
	}
}

// Abort stops the transfer and deletes what was partly written.
func (r *Receiver) Abort() {
	if r.file != nil {
		r.file.Close()
		r.file = nil
	}
	if r.pw != nil {
		r.pw.CloseWithError(errors.New("transfer aborted"))
		if r.untar != nil {
			<-r.untar
			r.untar = nil
		}
	}
	if r.tmp != "" {
		os.RemoveAll(r.tmp)
		r.tmp = ""
	}
}

// NewSender opens pull's path for sending: a file as-is, a folder as a tar
// stream. next returns the chunks in order (the last one has Last set);
// closeFn releases what is open.
func NewSender(pull protocol.FilePull, home string) (header protocol.FileHeader, next func() (protocol.FileChunk, error), closeFn func(), err error) {
	resolved, err := ResolveGuestPath(pull.Path, home)
	if err != nil {
		return header, nil, nil, err
	}
	fi, err := os.Stat(resolved)
	if err != nil {
		return header, nil, nil, err
	}
	header = protocol.FileHeader{ID: pull.ID, Name: filepath.Base(resolved)}
	var src io.ReadCloser
	switch {
	case fi.Mode().IsRegular():
		f, err := os.Open(resolved)
		if err != nil {
			return header, nil, nil, err
		}
		mode := uint32(fi.Mode().Perm())
		header.Kind, header.Size, header.Mode, src = protocol.FileKindFile, fi.Size(), &mode, f
	case fi.IsDir():
		pr, pw := io.Pipe()
		go func() { pw.CloseWithError(WriteTar(pw, resolved)) }()
		header.Kind, header.Size, src = protocol.FileKindTar, -1, pr
	default:
		return header, nil, nil, fmt.Errorf("%s is not a file or folder", resolved)
	}
	buf := make([]byte, protocol.MaxFileChunk)
	var seq uint32
	finished := false
	next = func() (protocol.FileChunk, error) {
		if finished {
			return protocol.FileChunk{}, errors.New("transfer already finished")
		}
		n, err := io.ReadFull(src, buf)
		last := errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF)
		if err != nil && !last {
			return protocol.FileChunk{}, err
		}
		c := protocol.FileChunk{ID: pull.ID, Seq: seq, Last: last, Data: append([]byte{}, buf[:n]...)}
		seq++
		finished = last
		return c, nil
	}
	return header, next, func() { src.Close() }, nil
}
