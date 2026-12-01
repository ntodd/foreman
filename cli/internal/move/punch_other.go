//go:build !linux

package move

import (
	"context"
	"errors"
	"os"

	"golang.org/x/sys/unix"
)

// punchHole makes [off, off+length) of f read as zeros. Off Linux it
// writes them: the boxes run Linux, and this keeps tests honest on a Mac.
func punchHole(f *os.File, off, length int64) error { return zeroFill(f, off, length) }

func kernelCopy(context.Context, *os.File, *os.File, int64, int64) (int64, error) {
	return 0, errNoKernelCopy
}

// dirSyncUnsupported: macOS can't F_FULLFSYNC a directory on every
// filesystem.
func dirSyncUnsupported(err error) bool {
	return errors.Is(err, unix.EINVAL) || errors.Is(err, unix.ENOTSUP) || errors.Is(err, unix.ENOTTY)
}
