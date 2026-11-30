package move

import (
	"context"
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

// punchHole frees [off, off+length) of f, which then reads as zeros, and
// keeps its size. Where the filesystem can't punch, it writes zeros.
func punchHole(f *os.File, off, length int64) error {
	rc, err := f.SyscallConn()
	if err != nil {
		return err
	}
	var opErr error
	if err := rc.Control(func(fd uintptr) {
		for {
			opErr = unix.Fallocate(int(fd), unix.FALLOC_FL_PUNCH_HOLE|unix.FALLOC_FL_KEEP_SIZE, off, length)
			if !errors.Is(opErr, unix.EINTR) {
				return
			}
		}
	}); err != nil {
		return err
	}
	if opErr == nil {
		return nil
	}
	if errors.Is(opErr, unix.EOPNOTSUPP) || errors.Is(opErr, unix.ENOSYS) {
		return zeroFill(f, off, length)
	}
	return &os.PathError{Op: "fallocate", Path: f.Name(), Err: opErr}
}

// kernelCopy copies [off, off+length) from src to the same place in dst
// with copy_file_range, which can share blocks (reflink) where the
// filesystem allows and otherwise copies without a trip through user
// space. It returns how much it copied, and errNoKernelCopy if the rest
// has to be copied another way.
func kernelCopy(ctx context.Context, dst, src *os.File, off, length int64) (int64, error) {
	rrc, err := src.SyscallConn()
	if err != nil {
		return 0, err
	}
	wrc, err := dst.SyscallConn()
	if err != nil {
		return 0, err
	}
	var copied int64
	var opErr error
	cerr := rrc.Control(func(rfd uintptr) {
		werr := wrc.Control(func(wfd uintptr) {
			for copied < length {
				if err := ctx.Err(); err != nil {
					opErr = err
					return
				}
				roff, woff := off+copied, off+copied
				n, err := unix.CopyFileRange(int(rfd), &roff, int(wfd), &woff, int(min(length-copied, 64<<20)), 0)
				switch {
				case errors.Is(err, unix.EINTR):
					continue
				case errors.Is(err, unix.ENOSYS), errors.Is(err, unix.EXDEV), errors.Is(err, unix.EOPNOTSUPP),
					errors.Is(err, unix.EINVAL), errors.Is(err, unix.EBADF), errors.Is(err, unix.EPERM):
					opErr = errNoKernelCopy
					return
				case err != nil:
					opErr = &os.PathError{Op: "copy_file_range", Path: src.Name(), Err: err}
					return
				case n == 0:
					return // src ends early
				}
				copied += int64(n)
			}
		})
		if werr != nil {
			opErr = werr
		}
	})
	if cerr != nil {
		return copied, cerr
	}
	return copied, opErr
}

func dirSyncUnsupported(error) bool { return false }
