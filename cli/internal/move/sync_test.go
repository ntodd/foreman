package move

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

const mib = 1 << 20

func TestColdSyncCopiesASparseFileAndKeepsItSparse(t *testing.T) {
	src := t.TempDir()
	dst := filepath.Join(t.TempDir(), "staging")
	path := filepath.Join(src, "data.raw")
	size := int64(40*mib + 12345)
	makeSparse(t, path, size)
	writeAt(t, path, 0, pattern(1, mib))
	writeAt(t, path, 3*mib+100, []byte("hello"))
	writeAt(t, path, 7*mib, make([]byte, mib)) // allocated, but zeros
	writeAt(t, path, 10*mib, pattern(2, mib))
	writeAt(t, path, size-500, pattern(3, 500))

	h := newHarness(t)
	moveID, token := randomID(), randomToken(t)
	files := []FileSpec{{Name: "data.raw"}}
	h.expect(t, Expectation{MoveID: moveID, Token: token, Dir: dst, Files: files, Mode: ModeCold})

	var wire atomic.Int64
	events := &eventLog{}
	s := newTestSender(t, SendConfig{Connect: h.addr, MoveID: moveID, Token: token, Dir: src, Files: files, Mode: ModeCold}, events, &wire)
	if err := s.run(context.Background()); err != nil {
		t.Fatalf("send: %v", err)
	}
	h.events.waitFor(t, "received", moveID)

	got := filepath.Join(dst, "data.raw")
	assertSameFile(t, path, got)

	// Four blocks hold data (0, 3, 10 and the last); the zero block and
	// the holes don't travel.
	if n := wire.Load(); n > 4*mib+64<<10 {
		t.Errorf("sent %d bytes, want about 4 MiB", n)
	}
	if allocated(t, path) < size/4 {
		if a := allocated(t, got); a > size/4 {
			t.Errorf("the copy takes %d bytes on disk for a %d byte file", a, size)
		}
	} else {
		t.Log("this filesystem doesn't keep holes; skipping the sparseness check")
	}

	fi, err := os.Stat(got)
	if err != nil {
		t.Fatal(err)
	}
	if perm := fi.Mode().Perm(); perm != 0o600 {
		t.Errorf("received file mode %v, want 0600", perm)
	}
	di, err := os.Stat(dst)
	if err != nil {
		t.Fatal(err)
	}
	if perm := di.Mode().Perm(); perm != 0o700 {
		t.Errorf("staging dir mode %v, want 0700", perm)
	}
}

func TestBaseFileSendsOnlyTheBlocksThatDiffer(t *testing.T) {
	pristine := filepath.Join(t.TempDir(), "pristine.raw")
	makeSparse(t, pristine, 16*mib)
	for i := range 12 {
		writeAt(t, pristine, int64(i)*mib, pattern(byte(10+i), mib))
	}

	src := t.TempDir()
	root := filepath.Join(src, "root.raw")
	copyFile(t, pristine, root)
	writeAt(t, root, 2*mib, pattern(99, mib))      // changed
	writeAt(t, root, 5*mib, make([]byte, mib))     // zeroed where the base has data
	writeAt(t, root, 13*mib+7, []byte("new data")) // data where the base has a hole

	h := newHarness(t)
	moveID, token := randomID(), randomToken(t)
	dst := filepath.Join(t.TempDir(), "staging")
	files := []FileSpec{{Name: "root.raw", Base: pristine}}
	h.expect(t, Expectation{MoveID: moveID, Token: token, Dir: dst, Files: files, Mode: ModeCold})

	var wire atomic.Int64
	s := newTestSender(t, SendConfig{Connect: h.addr, MoveID: moveID, Token: token, Dir: src, Files: files, Mode: ModeCold}, &eventLog{}, &wire)
	if err := s.run(context.Background()); err != nil {
		t.Fatalf("send: %v", err)
	}
	h.events.waitFor(t, "received", moveID)
	assertSameFile(t, root, filepath.Join(dst, "root.raw"))

	// Blocks 2 and 13 are new; block 5 is a ZERO frame.
	n := wire.Load()
	if n > 2*mib+64<<10 || n < 2*mib {
		t.Errorf("sent %d bytes, want just over 2 MiB", n)
	}
}

func TestBaseFileLargerThanTheDisk(t *testing.T) {
	pristine := filepath.Join(t.TempDir(), "pristine.raw")
	makeSparse(t, pristine, 8*mib+300)
	for i := range 9 {
		writeAt(t, pristine, int64(i)*mib, pattern(byte(40+i), min(mib, 8*mib+300-i*mib)))
	}
	src := t.TempDir()
	root := filepath.Join(src, "root.raw")
	copyFile(t, pristine, root)
	f, err := os.OpenFile(root, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(5*mib + 10); err != nil {
		t.Fatal(err)
	}
	f.Close()

	h := newHarness(t)
	moveID, token := randomID(), randomToken(t)
	dst := filepath.Join(t.TempDir(), "staging")
	files := []FileSpec{{Name: "root.raw", Base: pristine}}
	h.expect(t, Expectation{MoveID: moveID, Token: token, Dir: dst, Files: files, Mode: ModeCold})
	s := newTestSender(t, SendConfig{Connect: h.addr, MoveID: moveID, Token: token, Dir: src, Files: files, Mode: ModeCold}, &eventLog{}, nil)
	if err := s.run(context.Background()); err != nil {
		t.Fatalf("send: %v", err)
	}
	h.events.waitFor(t, "received", moveID)
	assertSameFile(t, root, filepath.Join(dst, "root.raw"))
}

func TestLaterPassSendsOnlyWhatChanged(t *testing.T) {
	src := t.TempDir()
	path := filepath.Join(src, "data.raw")
	makeSparse(t, path, 32*mib)
	for i := range 10 {
		writeAt(t, path, int64(i)*mib, pattern(byte(i+1), mib))
	}

	h := newHarness(t)
	moveID, token := randomID(), randomToken(t)
	dst := filepath.Join(t.TempDir(), "staging")
	files := []FileSpec{{Name: "data.raw"}}
	live := &LiveSpec{MigrateSocket: filepath.Join(t.TempDir(), "migrate.sock")}
	h.expect(t, Expectation{MoveID: moveID, Token: token, Dir: dst, Files: files, Mode: ModeLive, Live: live})

	var wire atomic.Int64
	s := newTestSender(t, SendConfig{
		Connect: h.addr, MoveID: moveID, Token: token, Dir: src, Files: files, Mode: ModeLive,
		Live: &LiveSpec{APISocket: "/nonexistent/api.sock", MigrateSocket: "/nonexistent/migrate.sock"},
	}, &eventLog{}, &wire)
	ctx, cancel := context.WithCancelCause(context.Background())
	defer cancel(nil)
	if err := s.start(ctx, cancel); err != nil {
		t.Fatalf("connect: %v", err)
	}
	defer s.close()

	if err := s.diskPass(ctx, phaseDisks); err != nil {
		t.Fatalf("first pass: %v", err)
	}
	got := filepath.Join(dst, "data.raw")
	assertSameFile(t, path, got)

	writeAt(t, path, 3*mib, pattern(77, mib))     // changed
	writeAt(t, path, 4*mib, make([]byte, mib))    // zeroed
	punch(t, path, 6*mib, mib)                    // punched
	writeAt(t, path, 20*mib+5, []byte("new"))     // new data in a hole
	writeAt(t, path, 32*mib, pattern(78, mib+10)) // grown

	before := wire.Load()
	if err := s.diskPass(ctx, phaseDisksAgain); err != nil {
		t.Fatalf("second pass: %v", err)
	}
	assertSameFile(t, path, got)
	// Blocks 3, 20, 32 and 33 (10 bytes) are data; 4 and 6 are ZERO frames.
	if n := wire.Load() - before; n > 3*mib+64<<10 || n < 3*mib {
		t.Errorf("second pass sent %d bytes, want just over 3 MiB", n)
	}

	// Shrinking drops the tail; nothing else moves.
	f, err := os.OpenFile(path, os.O_RDWR, 0)
	if err != nil {
		t.Fatal(err)
	}
	if err := f.Truncate(9*mib + 3); err != nil {
		t.Fatal(err)
	}
	f.Close()
	before = wire.Load()
	if err := s.diskPass(ctx, phaseFinalSync); err != nil {
		t.Fatalf("third pass: %v", err)
	}
	assertSameFile(t, path, got)
	// The last block (9) is now short, so it goes again.
	if n := wire.Load() - before; n > mib+64<<10 {
		t.Errorf("third pass sent %d bytes, want about 1 MiB", n)
	}

	before = wire.Load()
	if err := s.diskPass(ctx, phaseFinalSync); err != nil {
		t.Fatalf("fourth pass: %v", err)
	}
	if n := wire.Load() - before; n > 4<<10 {
		t.Errorf("a pass with no changes sent %d bytes", n)
	}
}

func TestReceiverRefusesFilesOutsideTheExpectation(t *testing.T) {
	cases := []struct {
		name  string
		mode  string
		files []string
		want  string
	}{
		{"extra file", ModeCold, []string{"data.raw", "other.raw"}, "other.raw"},
		{"escaping name", ModeCold, []string{"../x"}, "../x"},
		{"absolute name", ModeCold, []string{"/etc/passwd"}, "/etc/passwd"},
		{"missing file", ModeCold, []string{}, "data.raw"},
		{"wrong mode", ModeLive, []string{"data.raw"}, "live"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			h := newHarness(t)
			exp := coldExpectation(t)
			h.expect(t, exp)

			fc := dialHarness(t, h)
			if err := clientHandshake(fc, exp.MoveID, decodeToken(t, exp.Token)); err != nil {
				t.Fatal(err)
			}
			body, _ := json.Marshal(manifest{Mode: tc.mode, Files: tc.files})
			if err := fc.send(tManifest, body); err != nil {
				t.Fatal(err)
			}
			typ, payload, err := fc.read(maxFrame)
			if err != nil {
				t.Fatalf("reading the answer: %v", err)
			}
			if typ != tError {
				t.Fatalf("the manifest was accepted (frame %#x)", typ)
			}
			if !strings.Contains(string(payload), tc.want) {
				t.Errorf("refusal %q doesn't mention %q", payload, tc.want)
			}
			ev := h.events.waitFor(t, "failed", exp.MoveID)
			if ev.Reason == "" {
				t.Error("failed event without a reason")
			}
			if entries, _ := os.ReadDir(exp.Dir); len(entries) > 0 {
				t.Errorf("a refused move left files behind: %v", entries)
			}
		})
	}
}

func TestReceiverRefusesSymlinks(t *testing.T) {
	outside := filepath.Join(t.TempDir(), "outside.raw")
	writeAt(t, outside, 0, []byte("keep me"))

	cases := []struct {
		name  string
		file  string
		plant func(t *testing.T, staging string)
	}{
		{"file", "data.raw", func(t *testing.T, staging string) {
			if err := os.Symlink(outside, filepath.Join(staging, "data.raw")); err != nil {
				t.Fatal(err)
			}
		}},
		{"directory", "snapshot/config.json", func(t *testing.T, staging string) {
			if err := os.Symlink(filepath.Dir(outside), filepath.Join(staging, "snapshot")); err != nil {
				t.Fatal(err)
			}
		}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			src := t.TempDir()
			writeAt(t, filepath.Join(src, tc.file), 0, pattern(5, 1000))
			staging := filepath.Join(t.TempDir(), "staging")
			if err := os.MkdirAll(staging, 0o700); err != nil {
				t.Fatal(err)
			}
			tc.plant(t, staging)

			h := newHarness(t)
			moveID, token := randomID(), randomToken(t)
			files := []FileSpec{{Name: tc.file}}
			h.expect(t, Expectation{MoveID: moveID, Token: token, Dir: staging, Files: files, Mode: ModeSuspended})
			s := newTestSender(t, SendConfig{Connect: h.addr, MoveID: moveID, Token: token, Dir: src, Files: files, Mode: ModeSuspended}, &eventLog{}, nil)
			if err := s.run(context.Background()); err == nil {
				t.Fatal("the move went through a symlink")
			}
			h.events.waitFor(t, "failed", moveID)
			if data, _ := os.ReadFile(outside); string(data) != "keep me" {
				t.Errorf("the symlink target changed to %q", data)
			}
		})
	}
}

func TestNamesMustStayInsideTheDirectory(t *testing.T) {
	for _, name := range []string{"", "../x", "a/../../x", "/abs", "./data.raw", "a//b", "snapshot/", "."} {
		if err := checkName(name); err == nil {
			t.Errorf("checkName(%q) accepted it", name)
		}
	}
	for _, name := range []string{"data.raw", "root.raw", "snapshot/config.json", "snapshot/memory-ranges"} {
		if err := checkName(name); err != nil {
			t.Errorf("checkName(%q): %v", name, err)
		}
	}

	h := newHarness(t)
	exp := coldExpectation(t)
	exp.Files = []FileSpec{{Name: "../x"}}
	if err := h.srv.Expect(exp); err == nil {
		t.Error("Expect accepted ../x")
	}
	if _, err := newSender(SendConfig{Connect: "127.0.0.1:1", MoveID: exp.MoveID, Token: exp.Token, Dir: t.TempDir(), Files: exp.Files, Mode: ModeCold}, (&eventLog{}).add, (&syncBuffer{}).logf); err == nil {
		t.Error("newSender accepted ../x")
	}
}

func TestSparseCopyKeepsHoles(t *testing.T) {
	dir := t.TempDir()
	base := filepath.Join(dir, "base.raw")
	makeSparse(t, base, 64*mib)
	writeAt(t, base, 0, pattern(1, mib))
	writeAt(t, base, 40*mib, pattern(2, 2*mib))

	exts, err := func() ([]extent, error) {
		f, err := os.Open(base)
		if err != nil {
			return nil, err
		}
		defer f.Close()
		return dataExtents(f, 64*mib)
	}()
	if err != nil {
		t.Fatal(err)
	}
	var covered int64
	for _, e := range exts {
		covered += e.end - e.start
	}
	sparse := allocated(t, base) < 16*mib
	if sparse && covered > 16*mib {
		t.Errorf("extents cover %d bytes of a file with 3 MiB of data: %v", covered, exts)
	}

	out := filepath.Join(dir, "copy.raw")
	dst, err := os.Create(out)
	if err != nil {
		t.Fatal(err)
	}
	src, err := os.Open(base)
	if err != nil {
		t.Fatal(err)
	}
	if err := copySparse(context.Background(), dst, src); err != nil {
		t.Fatal(err)
	}
	src.Close()
	dst.Close()
	assertSameFile(t, base, out)
	if sparse && allocated(t, out) > 16*mib {
		t.Errorf("the copy takes %d bytes on disk", allocated(t, out))
	}
}
