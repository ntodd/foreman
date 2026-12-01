package move

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"strings"

	"golang.org/x/sys/unix"
)

// blockSize is the unit disks are compared and sent in.
const blockSize = 1 << 20

// maxFileSize bounds offsets and sizes from the wire.
const maxFileSize = 1 << 42

var zeroBlock = make([]byte, blockSize)

func allZero(p []byte) bool {
	for len(p) > 0 {
		n := min(len(p), blockSize)
		if !bytes.Equal(p[:n], zeroBlock[:n]) {
			return false
		}
		p = p[n:]
	}
	return true
}

// checkName accepts a file name that is relative, clean, and stays below
// the directory it's joined to.
func checkName(name string) error {
	if name == "" || len(name) > 255 || !filepath.IsLocal(name) || path.Clean(name) != name ||
		strings.ContainsAny(name, "\\\x00") || name == "." {
		return fmt.Errorf("file name %q isn't a clean relative path below the VM directory", name)
	}
	return nil
}

// openInDir opens name below dir without following a symlink at any step.
// With create, missing directories are made 0700 on the way.
func openInDir(dir, name string, flags int, perm uint32, create bool) (*os.File, error) {
	if err := checkName(name); err != nil {
		return nil, err
	}
	dfd, err := unix.Open(dir, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_CLOEXEC, 0)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: dir, Err: err}
	}
	parts := strings.Split(name, "/")
	walked := dir
	for _, part := range parts[:len(parts)-1] {
		walked = filepath.Join(walked, part)
		if create {
			if err := unix.Mkdirat(dfd, part, 0o700); err != nil && !errors.Is(err, unix.EEXIST) {
				unix.Close(dfd)
				return nil, &os.PathError{Op: "mkdir", Path: walked, Err: err}
			}
		}
		next, err := unix.Openat(dfd, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		unix.Close(dfd)
		if err != nil {
			return nil, &os.PathError{Op: "open", Path: walked, Err: notFollowing(err)}
		}
		dfd = next
	}
	full := filepath.Join(dir, name)
	// O_NONBLOCK keeps a planted FIFO from hanging the open; it is
	// cleared again before the file is used.
	fd, err := unix.Openat(dfd, parts[len(parts)-1], flags|unix.O_NOFOLLOW|unix.O_CLOEXEC|unix.O_NONBLOCK, perm)
	unix.Close(dfd)
	if err != nil {
		return nil, &os.PathError{Op: "open", Path: full, Err: notFollowing(err)}
	}
	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		unix.Close(fd)
		return nil, &os.PathError{Op: "stat", Path: full, Err: err}
	}
	if st.Mode&unix.S_IFMT != unix.S_IFREG {
		unix.Close(fd)
		return nil, fmt.Errorf("%s isn't a regular file", full)
	}
	if err := unix.SetNonblock(fd, false); err != nil {
		unix.Close(fd)
		return nil, &os.PathError{Op: "fcntl", Path: full, Err: err}
	}
	return os.NewFile(uintptr(fd), full), nil
}

// notFollowing explains the errors O_NOFOLLOW gives for a symlink.
func notFollowing(err error) error {
	if errors.Is(err, unix.ELOOP) || errors.Is(err, unix.ENOTDIR) || errors.Is(err, unix.EMLINK) {
		return fmt.Errorf("%w (symlinks aren't followed)", err)
	}
	return err
}

// syncDir fsyncs a directory so the entries in it last.
func syncDir(dir string) error {
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	if err := d.Sync(); err != nil && !dirSyncUnsupported(err) {
		return err
	}
	return nil
}

// extent is a byte range [start, end) of a file.
type extent struct{ start, end int64 }

// dataExtents lists the ranges of f below size that may hold data. Where
// the filesystem can't say (no SEEK_DATA), all of it may.
func dataExtents(f *os.File, size int64) ([]extent, error) {
	if size <= 0 {
		return nil, nil
	}
	exts, ok, err := seekExtents(f, size)
	if err != nil {
		return nil, err
	}
	if !ok {
		return []extent{{0, size}}, nil
	}
	return exts, nil
}

// zeroFill writes zeros over [off, off+length), but not past the end of
// the file: the rest is already zero, or will be after the truncate that
// ends the file.
func zeroFill(f *os.File, off, length int64) error {
	fi, err := f.Stat()
	if err != nil {
		return err
	}
	end := min(off+length, fi.Size())
	for off < end {
		n := min(int64(blockSize), end-off)
		if _, err := f.WriteAt(zeroBlock[:n], off); err != nil {
			return err
		}
		off += n
	}
	return nil
}

// errNoKernelCopy means copy_file_range isn't available here.
var errNoKernelCopy = errors.New("no in-kernel copy")

// copySparse makes dst a copy of src in which src's holes, and its blocks
// of zeros, stay holes. dst must be empty.
func copySparse(ctx context.Context, dst, src *os.File) error {
	fi, err := src.Stat()
	if err != nil {
		return err
	}
	size := fi.Size()
	if err := dst.Truncate(size); err != nil {
		return err
	}
	exts, err := dataExtents(src, size)
	if err != nil {
		return err
	}
	kernel := true
	buf := make([]byte, blockSize)
	for _, e := range exts {
		off := e.start
		if kernel {
			n, err := kernelCopy(ctx, dst, src, off, e.end-off)
			off += n
			if err != nil {
				if !errors.Is(err, errNoKernelCopy) {
					return err
				}
				kernel = false
			}
		}
		for off < e.end {
			if err := ctx.Err(); err != nil {
				return err
			}
			n, err := src.ReadAt(buf[:min(int64(blockSize), e.end-off)], off)
			if n > 0 && !allZero(buf[:n]) {
				if _, err := dst.WriteAt(buf[:n], off); err != nil {
					return err
				}
			}
			off += int64(n)
			if err == io.EOF {
				return nil // src shrank under us; dst keeps the size it had
			}
			if err != nil {
				return err
			}
		}
	}
	return nil
}
