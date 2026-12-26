package jobs

import (
	"bytes"
	"os"
	"strconv"
	"unsafe"

	"golang.org/x/sys/unix"
)

// Only the tests run on a Mac; macOS guests have an agent of their own.

var itoa = strconv.Itoa

func openPTY() (master *ptyMaster, slave *os.File, err error) {
	fd, err := unix.Open("/dev/ptmx", unix.O_RDWR|unix.O_NOCTTY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	var name [128]byte
	for _, req := range []uint{unix.TIOCPTYGRANT, unix.TIOCPTYUNLK, unix.TIOCPTYGNAME} {
		if _, _, e := unix.Syscall(unix.SYS_IOCTL, uintptr(fd), uintptr(req), uintptr(unsafe.Pointer(&name))); e != 0 {
			unix.Close(fd)
			return nil, nil, e
		}
	}
	path, _, _ := bytes.Cut(name[:], []byte{0})
	slave, err = os.OpenFile(string(path), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		unix.Close(fd)
		return nil, nil, err
	}
	if master, err = newMaster(fd); err != nil {
		unix.Close(fd)
		slave.Close()
		return nil, nil, err
	}
	return master, slave, nil
}

func processes() []int {
	var all []int
	list, _ := unix.SysctlKinfoProcSlice("kern.proc.all")
	for _, p := range list {
		all = append(all, int(p.Proc.P_pid))
	}
	return all
}
