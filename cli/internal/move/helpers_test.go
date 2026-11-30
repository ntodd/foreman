package move

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"
)

// eventLog collects events from either side of a move. hook, when set, is
// called with each event on the goroutine that emitted it.
type eventLog struct {
	mu     sync.Mutex
	events []Event
	hook   func(Event)
}

func (l *eventLog) add(ev Event) {
	l.mu.Lock()
	l.events = append(l.events, ev)
	hook := l.hook
	l.mu.Unlock()
	if hook != nil {
		hook(ev)
	}
}

func (l *eventLog) setHook(hook func(Event)) {
	l.mu.Lock()
	l.hook = hook
	l.mu.Unlock()
}

func (l *eventLog) all() []Event {
	l.mu.Lock()
	defer l.mu.Unlock()
	return append([]Event(nil), l.events...)
}

func (l *eventLog) find(kind, moveID string) (Event, bool) {
	for _, ev := range l.all() {
		if ev.Event == kind && (moveID == "" || ev.MoveID == moveID) {
			return ev, true
		}
	}
	return Event{}, false
}

func (l *eventLog) waitFor(t *testing.T, kind, moveID string) Event {
	t.Helper()
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		if ev, ok := l.find(kind, moveID); ok {
			return ev
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("no %q event for move %q; events: %+v", kind, moveID, l.all())
	return Event{}
}

func (l *eventLog) kinds() []string {
	var out []string
	for _, ev := range l.all() {
		if ev.Event != "progress" {
			out = append(out, ev.Event)
		}
	}
	return out
}

// syncBuffer is a log destination that outlives the test safely.
type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) logf(format string, args ...any) {
	s.mu.Lock()
	defer s.mu.Unlock()
	fmt.Fprintf(&s.b, format+"\n", args...)
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

// harness is a destination server listening on loopback.
type harness struct {
	srv    *Server
	addr   string
	events *eventLog
	logs   *syncBuffer
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	h := &harness{events: &eventLog{}, logs: &syncBuffer{}}
	h.srv = NewServer(h.events.add, h.logs.logf)
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	h.addr = ln.Addr().String()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		h.srv.Serve(ctx, ln)
	}()
	t.Cleanup(func() {
		cancel()
		<-done
		h.srv.Wait()
		if t.Failed() {
			t.Logf("destination log:\n%s", h.logs)
		}
	})
	return h
}

func (h *harness) expect(t *testing.T, e Expectation) {
	t.Helper()
	if err := h.srv.Expect(e); err != nil {
		t.Fatalf("Expect: %v", err)
	}
}

// countingConn counts the bytes a sender puts on the wire.
type countingConn struct {
	net.Conn
	written *atomic.Int64
}

func (c countingConn) Write(p []byte) (int, error) {
	n, err := c.Conn.Write(p)
	c.written.Add(int64(n))
	return n, err
}

// newTestSender builds a sender for cfg whose connection is counted in
// wire, and whose events go to events.
func newTestSender(t *testing.T, cfg SendConfig, events *eventLog, wire *atomic.Int64) *sender {
	t.Helper()
	logs := &syncBuffer{}
	s, err := newSender(cfg, events.add, logs.logf)
	if err != nil {
		t.Fatalf("newSender: %v", err)
	}
	s.connectTimeout = 5 * time.Second
	if wire != nil {
		s.dial = func(ctx context.Context) (net.Conn, error) {
			var d net.Dialer
			c, err := d.DialContext(ctx, "tcp", cfg.Connect)
			if err != nil {
				return nil, err
			}
			return countingConn{Conn: c, written: wire}, nil
		}
	}
	t.Cleanup(func() {
		if t.Failed() {
			t.Logf("sender log:\n%s", logs)
		}
	})
	return s
}

func randomToken(t *testing.T) string {
	t.Helper()
	b := make([]byte, 32)
	rand.Read(b)
	return base64.StdEncoding.EncodeToString(b)
}

func randomID() string {
	b := make([]byte, 8)
	rand.Read(b)
	return "move-" + hex.EncodeToString(b)
}

func decodeToken(t *testing.T, token string) []byte {
	t.Helper()
	b, err := base64.StdEncoding.DecodeString(token)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// shortTempDir is a directory short enough for unix socket paths, which
// macOS caps at 104 bytes.
func shortTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("/tmp", "fmv")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(dir) })
	return dir
}

// pattern is a block of deterministic, non-zero bytes.
func pattern(seed byte, n int) []byte {
	out := make([]byte, 0, n+sha256.Size)
	sum := sha256.Sum256([]byte{seed})
	for len(out) < n {
		out = append(out, sum[:]...)
		sum = sha256.Sum256(sum[:])
	}
	return out[:n]
}

func writeAt(t *testing.T, path string, off int64, data []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteAt(data, off); err != nil {
		t.Fatal(err)
	}
}

func makeSparse(t *testing.T, path string, size int64) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := f.Truncate(size); err != nil {
		t.Fatal(err)
	}
}

func copyFile(t *testing.T, from, to string) {
	t.Helper()
	data, err := os.ReadFile(from)
	if err != nil {
		t.Fatal(err)
	}
	makeSparse(t, to, int64(len(data)))
	// Write only the non-zero blocks so the copy stays sparse.
	for off := 0; off < len(data); off += blockSize {
		end := min(off+blockSize, len(data))
		if !allZero(data[off:end]) {
			writeAt(t, to, int64(off), data[off:end])
		}
	}
}

func punch(t *testing.T, path string, off, length int64) {
	t.Helper()
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if err := punchHole(f, off, length); err != nil {
		t.Fatal(err)
	}
}

// allocated is how much disk a file takes, as opposed to its size.
func allocated(t *testing.T, path string) int64 {
	t.Helper()
	fi, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return fi.Sys().(*syscall.Stat_t).Blocks * 512
}

func assertSameFile(t *testing.T, want, got string) {
	t.Helper()
	a, err := os.Open(want)
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close()
	b, err := os.Open(got)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close()
	ai, _ := a.Stat()
	bi, _ := b.Stat()
	if ai.Size() != bi.Size() {
		t.Fatalf("%s is %d bytes, want %d", got, bi.Size(), ai.Size())
	}
	bufA := make([]byte, blockSize)
	bufB := make([]byte, blockSize)
	for off := int64(0); ; off += blockSize {
		na, errA := io.ReadFull(a, bufA)
		nb, _ := io.ReadFull(b, bufB)
		if na != nb || !bytes.Equal(bufA[:na], bufB[:nb]) {
			t.Fatalf("%s differs from %s in the block at %d", got, want, off)
		}
		if errA != nil {
			return
		}
	}
}

func readRange(t *testing.T, path string, off int64, n int) []byte {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	buf := make([]byte, n)
	if _, err := f.ReadAt(buf, off); err != nil && err != io.EOF {
		t.Fatal(err)
	}
	return buf
}
