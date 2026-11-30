package move

import (
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"os"
	"slices"
	"sync"
)

// block is one 1 MiB block of a file, read and hashed.
type block struct {
	idx  int64
	n    int    // bytes of the block inside the file
	buf  []byte // blockSize long; zeros past n
	zero bool
	sum  [sha256.Size]byte
	err  error
	done chan struct{}
}

var blockPool = sync.Pool{New: func() any {
	b := make([]byte, blockSize)
	return &b
}}

// numBlocks is how many blocks hold a file of size bytes.
func numBlocks(size int64) int64 { return (size + blockSize - 1) / blockSize }

// passBlocks is every block a pass has to look at: the blocks in the data
// extents, and the blocks the receiver holds data in (known), in order.
func passBlocks(exts []extent, known map[int64][sha256.Size]byte, size int64) []int64 {
	n := numBlocks(size)
	var idxs []int64
	for _, e := range exts {
		for i := e.start / blockSize; i < n && i*blockSize < e.end; i++ {
			idxs = append(idxs, i)
		}
	}
	for i := range known {
		if i < n {
			idxs = append(idxs, i)
		}
	}
	slices.Sort(idxs)
	return slices.Compact(idxs)
}

// scanBlocks reads and hashes the blocks idxs of f with several
// goroutines, and calls fn with each, in order, on the calling goroutine.
// size is the file's size when the pass began: blocks are cut off there,
// and read as zeros past the end if the file shrank since.
func scanBlocks(ctx context.Context, f *os.File, size int64, idxs []int64, workers int, fn func(*block) error) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	jobs := make(chan *block)
	ordered := make(chan *block, 2*workers)

	go func() {
		defer close(ordered)
		defer close(jobs)
		for _, idx := range idxs {
			b := &block{idx: idx, buf: *blockPool.Get().(*[]byte), done: make(chan struct{})}
			select {
			case ordered <- b:
			case <-ctx.Done():
				blockPool.Put(&b.buf)
				return
			}
			select {
			case jobs <- b:
			case <-ctx.Done():
				b.err = ctx.Err()
				close(b.done)
				return
			}
		}
	}()

	var wg sync.WaitGroup
	for range workers {
		wg.Go(func() {
			for b := range jobs {
				if err := ctx.Err(); err != nil {
					b.err = err
				} else {
					fillBlock(f, size, b)
				}
				close(b.done)
			}
		})
	}

	var firstErr error
	for b := range ordered {
		<-b.done
		if firstErr == nil {
			if b.err != nil {
				firstErr = b.err
			} else {
				firstErr = fn(b)
			}
			if firstErr != nil {
				cancel()
			}
		}
		blockPool.Put(&b.buf)
	}
	wg.Wait()
	return firstErr
}

// fillBlock reads block b of f and hashes it zero-padded to blockSize.
func fillBlock(f *os.File, size int64, b *block) {
	off := b.idx * blockSize
	want := int(max(0, min(blockSize, size-off)))
	got, err := f.ReadAt(b.buf[:want], off)
	if err != nil && !errors.Is(err, io.EOF) {
		b.err = err
		return
	}
	clear(b.buf[got:])
	b.n = want
	b.zero = allZero(b.buf[:want])
	if !b.zero {
		b.sum = sha256.Sum256(b.buf)
	}
}

// hashFile hashes every block of the file at path that holds data, which
// is what a receiver holds after copying it with copySparse.
func hashFile(ctx context.Context, path string, workers int) (map[int64][sha256.Size]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	fi, err := f.Stat()
	if err != nil {
		return nil, err
	}
	exts, err := dataExtents(f, fi.Size())
	if err != nil {
		return nil, err
	}
	known := map[int64][sha256.Size]byte{}
	err = scanBlocks(ctx, f, fi.Size(), passBlocks(exts, nil, fi.Size()), workers, func(b *block) error {
		if !b.zero {
			known[b.idx] = b.sum
		}
		return nil
	})
	return known, err
}
