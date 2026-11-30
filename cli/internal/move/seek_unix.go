//go:build linux || darwin || freebsd

package move

import (
	"errors"
	"fmt"
	"os"

	"golang.org/x/sys/unix"
)

// seekExtents walks f's data with SEEK_DATA and SEEK_HOLE. The constants
// differ by OS (Linux: 3/4, macOS: 4/3), so they come from x/sys/unix.
// ok is false when the filesystem doesn't support them.
func seekExtents(f *os.File, size int64) (exts []extent, ok bool, err error) {
	rc, err := f.SyscallConn()
	if err != nil {
		return nil, false, err
	}
	ok = true
	var opErr error
	cerr := rc.Control(func(fd uintptr) {
		off := int64(0)
		for off < size {
			data, err := unix.Seek(int(fd), off, unix.SEEK_DATA)
			if err != nil {
				switch {
				case errors.Is(err, unix.ENXIO):
					return // no data from off on
				case unsupportedSeek(err):
					ok = false
				default:
					opErr = err
				}
				return
			}
			if data >= size {
				return
			}
			hole, err := unix.Seek(int(fd), data, unix.SEEK_HOLE)
			switch {
			case err == nil:
			case errors.Is(err, unix.ENXIO):
				hole = size // the file shrank under us
			case unsupportedSeek(err):
				ok = false
				return
			default:
				opErr = err
				return
			}
			hole = min(hole, size)
			if hole <= data {
				opErr = fmt.Errorf("SEEK_HOLE from %d answered %d", data, hole)
				return
			}
			exts = append(exts, extent{data, hole})
			off = hole
		}
	})
	if cerr != nil {
		return nil, false, cerr
	}
	if opErr != nil {
		return nil, false, &os.PathError{Op: "seek", Path: f.Name(), Err: opErr}
	}
	if !ok {
		return nil, false, nil
	}
	return exts, true, nil
}

func unsupportedSeek(err error) bool {
	return errors.Is(err, unix.EINVAL) || errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.EOPNOTSUPP)
}
