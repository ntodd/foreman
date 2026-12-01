package move

import (
	"bufio"
	"context"
	"encoding/json"
	"io"
	"net"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// proc runs Serve or Send in-process with piped stdin and stdout.
type proc struct {
	stdin  *io.PipeWriter
	events *eventLog
	lines  chan map[string]any
	stderr *syncBuffer
	done   chan error
}

func startProc(t *testing.T, name string, run func(context.Context, io.Reader, io.Writer, io.Writer) error) *proc {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	p := &proc{stdin: inW, events: &eventLog{}, lines: make(chan map[string]any, 1000), stderr: &syncBuffer{}, done: make(chan error, 1)}
	go func() {
		err := run(context.Background(), inR, outW, p.stderr)
		outW.Close()
		p.done <- err
	}()
	go func() {
		sc := bufio.NewScanner(outR)
		for sc.Scan() {
			var ev Event
			if err := json.Unmarshal(sc.Bytes(), &ev); err != nil {
				t.Errorf("%s wrote a line that isn't an event: %q", name, sc.Text())
				continue
			}
			var raw map[string]any
			json.Unmarshal(sc.Bytes(), &raw)
			p.lines <- raw
			p.events.add(ev)
		}
	}()
	t.Cleanup(func() {
		inW.Close()
		if t.Failed() {
			t.Logf("%s stderr:\n%s", name, p.stderr)
		}
	})
	return p
}

func (p *proc) send(t *testing.T, v any) {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := p.stdin.Write(append(b, '\n')); err != nil {
		t.Fatalf("writing %s: %v", b, err)
	}
}

func (p *proc) wait(t *testing.T) error {
	t.Helper()
	select {
	case err := <-p.done:
		return err
	case <-time.After(30 * time.Second):
		t.Fatal("the process never exited")
		return nil
	}
}

func TestServeAndSendMoveASuspendedVM(t *testing.T) {
	pristine := filepath.Join(t.TempDir(), "pristine.raw")
	makeSparse(t, pristine, 8*mib)
	for i := range 6 {
		writeAt(t, pristine, int64(i)*mib, pattern(byte(30+i), mib))
	}

	src := t.TempDir()
	makeSparse(t, filepath.Join(src, "data.raw"), 64*mib)
	writeAt(t, filepath.Join(src, "data.raw"), 5*mib, pattern(1, 3*mib))
	copyFile(t, pristine, filepath.Join(src, "root.raw"))
	writeAt(t, filepath.Join(src, "root.raw"), mib, pattern(2, 100))
	writeAt(t, filepath.Join(src, "snapshot/config.json"), 0, []byte(`{"cpus":{"boot_vcpus":2}}`))
	writeAt(t, filepath.Join(src, "snapshot/state.json"), 0, []byte(`{"snapshots":{}}`))
	makeSparse(t, filepath.Join(src, "snapshot/memory-ranges"), 32*mib)
	writeAt(t, filepath.Join(src, "snapshot/memory-ranges"), 0, pattern(3, 4096))
	writeAt(t, filepath.Join(src, "snapshot/memory-ranges"), 20*mib, pattern(4, mib))

	names := []string{"data.raw", "root.raw", "snapshot/config.json", "snapshot/state.json", "snapshot/memory-ranges"}
	files := make([]FileSpec, len(names))
	for i, n := range names {
		files[i] = FileSpec{Name: n}
		if n == "root.raw" {
			files[i].Base = pristine
		}
	}
	dst := filepath.Join(t.TempDir(), "staging")
	moveID := randomID()
	token := randomToken(t)

	serve := startProc(t, "serve", Serve)
	serve.send(t, map[string]any{"listen": "127.0.0.1:0"})
	listening := serve.events.waitFor(t, "listening", "")
	if _, _, err := net.SplitHostPort(listening.Address); err != nil || strings.HasSuffix(listening.Address, ":0") {
		t.Fatalf("listening on %q", listening.Address)
	}

	send := startProc(t, "send", Send)
	// The sender starts first and has to wait for the expectation.
	send.send(t, map[string]any{
		"connect": listening.Address, "move_id": moveID, "token": token,
		"dir": src, "files": files, "mode": "suspended",
	})
	time.Sleep(300 * time.Millisecond)
	serve.send(t, map[string]any{"expect": map[string]any{
		"move_id": moveID, "token": token, "dir": dst, "files": files, "mode": "suspended",
	}})

	if err := send.wait(t); err != nil {
		t.Fatalf("send: %v", err)
	}
	sent := send.events.waitFor(t, "sent", "")
	if sent.MoveID != moveID {
		t.Errorf("sent event = %+v", sent)
	}
	serve.events.waitFor(t, "received", moveID)
	for _, n := range names {
		assertSameFile(t, filepath.Join(src, n), filepath.Join(dst, n))
	}

	// Every line is one flat JSON object naming its event.
	for len(serve.lines) > 0 {
		line := <-serve.lines
		if _, ok := line["event"].(string); !ok {
			t.Errorf("serve line without an event: %v", line)
		}
		if line["event"] == "progress" {
			if line["phase"] != "disks" || line["move_id"] != moveID {
				t.Errorf("progress line = %v", line)
			}
			if _, ok := line["bytes"].(float64); !ok {
				t.Errorf("progress without bytes: %v", line)
			}
		}
	}

	serve.stdin.Close()
	if err := serve.wait(t); err != nil {
		t.Errorf("serve: %v", err)
	}
}

func TestServeCancelsAnExpectedMove(t *testing.T) {
	serve := startProc(t, "serve", Serve)
	serve.send(t, map[string]any{"listen": "127.0.0.1:0"})
	listening := serve.events.waitFor(t, "listening", "")
	moveID, token := randomID(), randomToken(t)
	serve.send(t, map[string]any{"expect": map[string]any{
		"move_id": moveID, "token": token, "dir": filepath.Join(t.TempDir(), "staging"),
		"files": []FileSpec{{Name: "data.raw"}}, "mode": "cold",
	}})

	// A sender that connects and then stalls mid-move.
	conn, err := net.Dial("tcp", listening.Address)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	fc := newFrameConn(conn)
	if err := clientHandshake(fc, moveID, decodeToken(t, token)); err != nil {
		t.Fatal(err)
	}
	body, _ := json.Marshal(manifest{Mode: ModeCold, Files: []string{"data.raw"}})
	fc.send(tManifest, body)
	if typ, _, err := fc.read(maxFrame); err != nil || typ != tReady {
		t.Fatalf("manifest answer %#x, %v", typ, err)
	}

	serve.send(t, map[string]any{"cancel": moveID})
	ev := serve.events.waitFor(t, "failed", moveID)
	if ev.Reason != "cancelled" {
		t.Errorf("failed reason = %q", ev.Reason)
	}
	if _, _, err := fc.read(maxFrame); err == nil {
		t.Error("the cancelled session is still open")
	}

	// Cancelling a move that isn't there is an error, not a failure.
	serve.send(t, map[string]any{"cancel": "nope"})
	serve.events.waitFor(t, "error", "nope")

	serve.stdin.Close()
	if err := serve.wait(t); err != nil {
		t.Errorf("serve: %v", err)
	}
}

func TestServeRejectsBadCommands(t *testing.T) {
	serve := startProc(t, "serve", Serve)
	serve.send(t, map[string]any{"listen": "127.0.0.1:0"})
	serve.events.waitFor(t, "listening", "")

	serve.stdin.Write([]byte("not json\n"))
	serve.send(t, map[string]any{"expect": map[string]any{
		"move_id": "bad", "token": "short", "dir": "/tmp/x", "files": []FileSpec{{Name: "data.raw"}}, "mode": "cold",
	}})
	ev := serve.events.waitFor(t, "failed", "bad")
	if !strings.Contains(ev.Reason, "token") {
		t.Errorf("failed reason = %q", ev.Reason)
	}
	if _, ok := serve.events.find("error", ""); !ok {
		t.Error("no error event for a line that isn't JSON")
	}
	serve.stdin.Close()
	serve.wait(t)
}

func TestSendCancels(t *testing.T) {
	// Nothing listens here, so the sender keeps retrying.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	addr := ln.Addr().String()
	ln.Close()

	send := startProc(t, "send", Send)
	send.send(t, map[string]any{
		"connect": addr, "move_id": "m1", "token": randomToken(t),
		"dir": t.TempDir(), "files": []FileSpec{{Name: "data.raw"}}, "mode": "cold",
	})
	// data.raw doesn't exist: that fails at once.
	if err := send.wait(t); err == nil {
		t.Fatal("send succeeded without its file")
	}
	ev := send.events.waitFor(t, "failed", "")
	if ev.Handover == nil || *ev.Handover {
		t.Errorf("failed event = %+v, want handover false", ev)
	}

	src := t.TempDir()
	writeAt(t, filepath.Join(src, "data.raw"), 0, []byte("x"))
	send = startProc(t, "send", Send)
	send.send(t, map[string]any{
		"connect": addr, "move_id": "m2", "token": randomToken(t),
		"dir": src, "files": []FileSpec{{Name: "data.raw"}}, "mode": "cold",
	})
	time.Sleep(200 * time.Millisecond)
	send.send(t, map[string]any{"cancel": true})
	if err := send.wait(t); err == nil {
		t.Fatal("a cancelled send succeeded")
	}
	ev = send.events.waitFor(t, "failed", "")
	if ev.Reason != "cancelled" || ev.MoveID != "m2" {
		t.Errorf("failed event = %+v", ev)
	}
}
