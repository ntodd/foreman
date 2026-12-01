package move

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// These fakes speak Cloud Hypervisor's migration protocol on their own,
// without the package's parser, so the relay is checked against an
// independent reading of vm-migration/src/protocol.rs (v54.1).

// startRequest is Start as CH v54.1 sends it: the sender's protocol
// version (0) in the first two header bytes, no payload. The trailing
// header bytes are set to check the relay passes them on untouched.
func startRequest() []byte {
	var hdr [16]byte
	binary.LittleEndian.PutUint16(hdr[0:2], cmdStart)
	binary.LittleEndian.PutUint16(hdr[2:4], 0)
	copy(hdr[4:8], []byte{0xaa, 0xbb, 0xcc, 0xdd})
	return hdr[:]
}

// memoryRequest builds a Memory request: a table of (gpa, length) ranges
// and then the bytes of every range, in table order.
func memoryRequest(ranges [][2]uint64, seed byte) []byte {
	var table []byte
	var total uint64
	for _, r := range ranges {
		table = binary.LittleEndian.AppendUint64(table, r[0])
		table = binary.LittleEndian.AppendUint64(table, r[1])
		total += r[1]
	}
	var hdr [16]byte
	binary.LittleEndian.PutUint16(hdr[0:2], cmdMemory)
	binary.LittleEndian.PutUint64(hdr[8:16], uint64(len(table)))
	out := append(hdr[:], table...)
	return append(out, pattern(seed, int(total))...)
}

func simpleRequest(cmd uint16, payload []byte) []byte {
	var hdr [16]byte
	binary.LittleEndian.PutUint16(hdr[0:2], cmd)
	binary.LittleEndian.PutUint64(hdr[8:16], uint64(len(payload)))
	return append(hdr[:], payload...)
}

func okResponse() []byte {
	var r [16]byte
	binary.LittleEndian.PutUint16(r[0:2], 1)
	return r[:]
}

// readFakeRequest reads one whole request off a CH connection.
func readFakeRequest(r io.Reader) (uint16, []byte, error) {
	var hdr [16]byte
	if _, err := io.ReadFull(r, hdr[:]); err != nil {
		return 0, nil, err
	}
	cmd := binary.LittleEndian.Uint16(hdr[0:2])
	length := binary.LittleEndian.Uint64(hdr[8:16])
	body := make([]byte, length)
	if _, err := io.ReadFull(r, body); err != nil {
		return cmd, nil, err
	}
	if cmd == cmdMemory {
		var total uint64
		for i := 0; i+16 <= len(body); i += 16 {
			total += binary.LittleEndian.Uint64(body[i+8 : i+16])
		}
		mem := make([]byte, total)
		if _, err := io.ReadFull(r, mem); err != nil {
			return cmd, nil, err
		}
		body = append(body, mem...)
	}
	return cmd, append(hdr[:], body...), nil
}

// fakeDestCH listens where the destination VMM would and records what
// arrives.
type fakeDestCH struct {
	mu       sync.Mutex
	got      [][]byte
	cmds     []uint16
	onState  func()
	hangUpAt uint16
	done     chan struct{}
}

func startFakeDestCH(t *testing.T, path string, onState func(), hangUpAt uint16) *fakeDestCH {
	t.Helper()
	ln, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	f := &fakeDestCH{onState: onState, hangUpAt: hangUpAt, done: make(chan struct{})}
	go func() {
		defer close(f.done)
		defer ln.Close()
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		for {
			cmd, raw, err := readFakeRequest(conn)
			if err != nil {
				return
			}
			if cmd == cmdState && f.onState != nil {
				f.onState()
			}
			f.mu.Lock()
			f.cmds = append(f.cmds, cmd)
			f.got = append(f.got, raw)
			f.mu.Unlock()
			if cmd == f.hangUpAt {
				return
			}
			if _, err := conn.Write(okResponse()); err != nil {
				return
			}
			if cmd == cmdComplete || cmd == cmdCompletePaused {
				return
			}
		}
	}()
	t.Cleanup(func() {
		ln.Close()
		<-f.done
	})
	return f
}

func (f *fakeDestCH) received() ([]uint16, [][]byte) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]uint16(nil), f.cmds...), append([][]byte(nil), f.got...)
}

// fakeSourceCH serves the VMM API on apiSocket. When asked to send the
// VM, it connects to the destination URL and plays script.
type fakeSourceCH struct {
	mu        sync.Mutex
	body      map[string]any
	statuses  []uint16
	err       error
	done      chan struct{}
	script    [][]byte
	beforeIdx map[int]func()
}

func startFakeSourceCH(t *testing.T, apiSocket string, script [][]byte, before map[int]func()) *fakeSourceCH {
	t.Helper()
	f := &fakeSourceCH{done: make(chan struct{}), script: script, beforeIdx: before}
	ln, err := net.Listen("unix", apiSocket)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("PUT /api/v1/vm.send-migration", func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		f.mu.Lock()
		f.body = body
		f.mu.Unlock()
		url, _ := body["destination_url"].(string)
		path, ok := strings.CutPrefix(url, "unix:")
		if !ok {
			http.Error(w, "unix only", http.StatusBadRequest)
			return
		}
		go f.play(path)
		w.WriteHeader(http.StatusNoContent)
	})
	srv := &http.Server{Handler: mux}
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Close() })
	return f
}

func (f *fakeSourceCH) play(path string) {
	defer close(f.done)
	conn, err := net.Dial("unix", path)
	if err != nil {
		f.fail(err)
		return
	}
	defer conn.Close()
	for i, req := range f.script {
		if fn := f.beforeIdx[i]; fn != nil {
			fn()
		}
		if _, err := conn.Write(req); err != nil {
			f.fail(fmt.Errorf("writing request %d: %w", i, err))
			return
		}
		var resp [16]byte
		if _, err := io.ReadFull(conn, resp[:]); err != nil {
			f.fail(fmt.Errorf("reading response %d: %w", i, err))
			return
		}
		status := binary.LittleEndian.Uint16(resp[0:2])
		f.mu.Lock()
		f.statuses = append(f.statuses, status)
		f.mu.Unlock()
		if status != 1 {
			return
		}
	}
}

func (f *fakeSourceCH) fail(err error) {
	f.mu.Lock()
	f.err = err
	f.mu.Unlock()
}

func (f *fakeSourceCH) wait(t *testing.T) ([]uint16, error) {
	t.Helper()
	select {
	case <-f.done:
	case <-time.After(30 * time.Second):
		t.Fatal("the fake source VMM never finished")
	}
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]uint16(nil), f.statuses...), f.err
}

// liveSetup is a source VM directory, a staging directory and the sockets
// for both VMMs.
type liveSetup struct {
	h          *harness
	moveID     string
	token      string
	srcDir     string
	dstDir     string
	sockets    string
	srcDisk    string
	dstDisk    string
	apiSocket  string
	srcMigrate string
	dstMigrate string
	files      []FileSpec
}

func newLiveSetup(t *testing.T) *liveSetup {
	t.Helper()
	ls := &liveSetup{h: newHarness(t), moveID: randomID(), token: randomToken(t)}
	ls.srcDir = t.TempDir()
	ls.dstDir = filepath.Join(t.TempDir(), "staging")
	ls.sockets = shortTempDir(t)
	ls.apiSocket = filepath.Join(ls.sockets, "api.sock")
	ls.srcMigrate = filepath.Join(ls.sockets, "out.sock")
	ls.dstMigrate = filepath.Join(ls.sockets, "in.sock")
	ls.srcDisk = filepath.Join(ls.srcDir, "data.raw")
	ls.dstDisk = filepath.Join(ls.dstDir, "data.raw")
	makeSparse(t, ls.srcDisk, 16*mib)
	for i := range 4 {
		writeAt(t, ls.srcDisk, int64(i)*mib, pattern(byte(i+1), mib))
	}
	ls.files = []FileSpec{{Name: "data.raw"}}
	ls.h.expect(t, Expectation{
		MoveID: ls.moveID, Token: ls.token, Dir: ls.dstDir, Files: ls.files, Mode: ModeLive,
		Live: &LiveSpec{MigrateSocket: ls.dstMigrate},
	})
	return ls
}

func (ls *liveSetup) sender(t *testing.T, events *eventLog) *sender {
	return newTestSender(t, SendConfig{
		Connect: ls.h.addr, MoveID: ls.moveID, Token: ls.token, Dir: ls.srcDir, Files: ls.files, Mode: ModeLive,
		Live: &LiveSpec{APISocket: ls.apiSocket, MigrateSocket: ls.srcMigrate, DowntimeMS: 300},
	}, events, nil)
}

func (ls *liveSetup) answerVerdicts(t *testing.T, ok bool, reason string) {
	ls.h.events.setHook(func(ev Event) {
		if ev.Event == "config" {
			if err := ls.h.srv.Verdict(ev.MoveID, ok, reason); err != nil {
				t.Errorf("Verdict: %v", err)
			}
		}
	})
}

var testConfig = []byte(`{"vm_config":{"cpus":{"boot_vcpus":2},"disks":[{"path":"/srv/foreman/vms/x/data.raw"}]},"memory_manager_data":{"memory_ranges":[]},"memory_mode":"Precopy"}`)

func liveScript() [][]byte {
	return [][]byte{
		startRequest(),
		simpleRequest(cmdConfig, testConfig),
		memoryRequest([][2]uint64{{0x1000, 8192}, {0x100000, 3 * mib}}, 7),
		memoryRequest([][2]uint64{{0x2000, 4096}}, 8),
		simpleRequest(cmdState, []byte(`{"snapshots":{"vm":"state"}}`)),
		simpleRequest(cmdComplete, nil),
	}
}

func TestLiveMoveRelaysTheMigrationAndSyncsDisksBeforeState(t *testing.T) {
	ls := newLiveSetup(t)
	ls.answerVerdicts(t, true, "")

	// The guest writes to its disk after the last memory pass, as if it
	// was flushing on the way to the pause.
	changed := pattern(200, mib)
	var stateSawChange bool
	script := liveScript()
	src := startFakeSourceCH(t, ls.apiSocket, script, map[int]func(){
		4: func() { writeAt(t, ls.srcDisk, 9*mib, changed) },
	})
	dst := startFakeDestCH(t, ls.dstMigrate, func() {
		stateSawChange = bytes.Equal(readRange(t, ls.dstDisk, 9*mib, mib), changed)
	}, 0)

	events := &eventLog{}
	s := ls.sender(t, events)
	if err := s.run(context.Background()); err != nil {
		t.Fatalf("send: %v (handover %v)", err, s.handover)
	}
	// The switch is timed from State on, final disk sync included.
	if s.pauseMS < s.finalSyncMS || s.pauseMS < 0 {
		t.Fatalf("pause %d ms, final sync %d ms", s.pauseMS, s.finalSyncMS)
	}

	statuses, err := src.wait(t)
	if err != nil {
		t.Fatalf("source VMM: %v", err)
	}
	if len(statuses) != len(script) {
		t.Fatalf("source VMM got %d answers, want %d", len(statuses), len(script))
	}
	<-dst.done
	cmds, got := dst.received()
	want := []uint16{cmdStart, cmdConfig, cmdMemory, cmdMemory, cmdState, cmdComplete}
	if fmt.Sprint(cmds) != fmt.Sprint(want) {
		t.Fatalf("destination VMM got %v, want %v", cmds, want)
	}
	for i := range script {
		if !bytes.Equal(got[i], script[i]) {
			t.Errorf("request %d differs at the destination (%d bytes, want %d)", i, len(got[i]), len(script[i]))
		}
	}
	if !stateSawChange {
		t.Error("State reached the destination VMM before the final disk sync")
	}
	assertSameFile(t, ls.srcDisk, ls.dstDisk)

	src.mu.Lock()
	body := src.body
	src.mu.Unlock()
	if body["destination_url"] != "unix:"+ls.srcMigrate || body["downtime_ms"] != float64(300) {
		t.Errorf("send-migration body = %v", body)
	}

	cfg := ls.h.events.waitFor(t, "config", ls.moveID)
	if !jsonEqual(cfg.JSON, testConfig) {
		t.Errorf("config event json = %s", cfg.JSON)
	}
	ls.h.events.waitFor(t, "received", ls.moveID)
	if got := ls.h.events.kinds(); fmt.Sprint(got) != "[config handover received]" {
		t.Errorf("destination events = %v", got)
	}
	if got := events.kinds(); fmt.Sprint(got) != "[handover]" {
		t.Errorf("source events = %v", got)
	}
	if !s.handover {
		t.Error("the sender doesn't know the VM was handed over")
	}
}

func TestLiveMoveStopsOnARejectedConfig(t *testing.T) {
	ls := newLiveSetup(t)
	ls.answerVerdicts(t, false, "cpu mismatch")
	src := startFakeSourceCH(t, ls.apiSocket, liveScript(), nil)
	dst := startFakeDestCH(t, ls.dstMigrate, nil, 0)

	s := ls.sender(t, &eventLog{})
	err := s.run(context.Background())
	if err == nil {
		t.Fatal("the move went through with a rejected config")
	}
	if s.handover {
		t.Error("a move stopped at Config reports a handover")
	}
	if !strings.Contains(err.Error(), "cpu mismatch") {
		t.Errorf("error %q doesn't carry the verdict's reason", err)
	}
	statuses, _ := src.wait(t)
	if len(statuses) > 1 && statuses[1] == 1 {
		t.Errorf("the source VMM was told the config was fine: %v", statuses)
	}
	ev := ls.h.events.waitFor(t, "failed", ls.moveID)
	if !strings.Contains(ev.Reason, "cpu mismatch") {
		t.Errorf("failed reason = %q", ev.Reason)
	}
	cmds, _ := dst.received()
	for _, c := range cmds {
		if c != cmdStart {
			t.Errorf("the destination VMM got %s after the config was rejected", cmdName(c))
		}
	}
}

func TestLiveMoveReportsAHandoverWhenTheDestinationDropsAfterState(t *testing.T) {
	ls := newLiveSetup(t)
	ls.answerVerdicts(t, true, "")
	src := startFakeSourceCH(t, ls.apiSocket, liveScript(), nil)
	startFakeDestCH(t, ls.dstMigrate, nil, cmdState)

	events := &eventLog{}
	s := ls.sender(t, events)
	err := s.run(context.Background())
	if err == nil {
		t.Fatal("the move succeeded without an answer to State")
	}
	if !s.handover {
		t.Errorf("a failure after State doesn't report a handover: %v", err)
	}
	if _, ok := events.find("handover", ls.moveID); !ok {
		t.Error("no handover event from the sender")
	}
	src.wait(t)
	ev := ls.h.events.waitFor(t, "failed", ls.moveID)
	if ev.Handover == nil || !*ev.Handover {
		t.Errorf("destination failed event = %+v, want handover true", ev)
	}
}

func TestLiveMoveReportsAHandoverWhenTheConnectionDropsAfterState(t *testing.T) {
	ls := newLiveSetup(t)
	ls.answerVerdicts(t, true, "")
	src := startFakeSourceCH(t, ls.apiSocket, liveScript(), nil)
	startFakeDestCH(t, ls.dstMigrate, nil, 0)

	events := &eventLog{}
	s := ls.sender(t, events)
	var mu sync.Mutex
	var conn net.Conn
	s.dial = func(ctx context.Context) (net.Conn, error) {
		var d net.Dialer
		c, err := d.DialContext(ctx, "tcp", ls.h.addr)
		mu.Lock()
		conn = c
		mu.Unlock()
		return c, err
	}
	events.setHook(func(ev Event) {
		if ev.Event == "handover" {
			mu.Lock()
			conn.Close()
			mu.Unlock()
		}
	})
	err := s.run(context.Background())
	if err == nil {
		t.Fatal("the move succeeded over a dropped connection")
	}
	if !s.handover {
		t.Errorf("a failure after State doesn't report a handover: %v", err)
	}
	src.wait(t)
}

func TestLiveMoveFailsWithoutHandoverWhenTheSourceVMMGivesUp(t *testing.T) {
	ls := newLiveSetup(t)
	ls.answerVerdicts(t, true, "")
	script := liveScript()[:3] // stops after the first Memory
	src := startFakeSourceCH(t, ls.apiSocket, script, nil)
	startFakeDestCH(t, ls.dstMigrate, nil, 0)

	s := ls.sender(t, &eventLog{})
	err := s.run(context.Background())
	if err == nil {
		t.Fatal("the move succeeded without State")
	}
	if s.handover {
		t.Error("a move the source VMM abandoned reports a handover")
	}
	src.wait(t)
	ls.h.events.waitFor(t, "failed", ls.moveID)
}

func jsonEqual(a, b []byte) bool {
	var x, y any
	if json.Unmarshal(a, &x) != nil || json.Unmarshal(b, &y) != nil {
		return false
	}
	return fmt.Sprint(x) == fmt.Sprint(y)
}

func TestRelayRejectsWhatCloudHypervisorWouldNotSend(t *testing.T) {
	start := simpleRequest(cmdStart, nil)
	config := simpleRequest(cmdConfig, testConfig)
	header := func(cmd uint16, length uint64) []byte {
		var hdr [16]byte
		binary.LittleEndian.PutUint16(hdr[0:2], cmd)
		binary.LittleEndian.PutUint64(hdr[8:16], length)
		return hdr[:]
	}
	cases := []struct {
		name  string
		input [][]byte
		want  string
	}{
		{"unknown command", [][]byte{header(42, 0)}, "unknown"},
		{"invalid command", [][]byte{header(0, 0)}, "unknown"},
		{"abandon", [][]byte{start, config, header(cmdAbandon, 0)}, "Abandon"},
		{"memory fds", [][]byte{start, header(cmdMemoryFd, 4)}, "MemoryFd"},
		{"page fault", [][]byte{start, config, header(cmdPageFault, 16)}, "PageFault"},
		{"config first", [][]byte{config}, "Config"},
		{"state before config", [][]byte{start, simpleRequest(cmdState, []byte("{}"))}, "State"},
		{"start with a payload", [][]byte{header(cmdStart, 8)}, "Start"},
		{"huge config", [][]byte{start, header(cmdConfig, maxConfigPayload+1)}, "Config"},
		{"config that isn't json", [][]byte{start, simpleRequest(cmdConfig, []byte("nope"))}, "JSON"},
		{"postcopy", [][]byte{start, simpleRequest(cmdConfig, []byte(`{"memory_mode":"Postcopy"}`))}, "Postcopy"},
		{"ragged range table", [][]byte{start, config, header(cmdMemory, 17)}, "range table"},
		{"empty range table", [][]byte{start, config, header(cmdMemory, 0)}, "range table"},
		{"huge range table", [][]byte{start, config, header(cmdMemory, maxRangeTable+16)}, "range table"},
		{"absurd range", [][]byte{start, config, append(header(cmdMemory, 32),
			binary.LittleEndian.AppendUint64(binary.LittleEndian.AppendUint64(
				binary.LittleEndian.AppendUint64(binary.LittleEndian.AppendUint64(nil, 0), 1<<39), 1<<40), 1<<40)...)}, "memory"},
		{"complete with a payload", [][]byte{start, config, simpleRequest(cmdState, []byte("{}")), header(cmdComplete, 1)}, "Complete"},
		{"huge state", [][]byte{start, config, header(cmdState, maxStatePayload+1)}, "State"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			src := bytes.NewReader(bytes.Join(tc.input, nil))
			var m chMachine
			var err error
			for err == nil {
				_, err = relayRequest(src, io.Discard, &m, relayHooks{})
			}
			if errors.Is(err, io.EOF) {
				t.Fatalf("the relay passed everything on")
			}
			if !strings.Contains(err.Error(), tc.want) {
				t.Errorf("error %q doesn't mention %q", err, tc.want)
			}
		})
	}
}

func TestRelayResponsesMustBeOKOrError(t *testing.T) {
	for _, tc := range []struct {
		status uint16
		length uint64
		ok     bool
	}{{1, 0, true}, {2, 0, true}, {0, 0, false}, {3, 0, false}, {1, 4096, false}} {
		var raw [16]byte
		binary.LittleEndian.PutUint16(raw[0:2], tc.status)
		binary.LittleEndian.PutUint64(raw[8:16], tc.length)
		_, err := readCHResponse(bytes.NewReader(raw[:]))
		if (err == nil) != tc.ok {
			t.Errorf("status %d length %d: err = %v", tc.status, tc.length, err)
		}
	}
}
