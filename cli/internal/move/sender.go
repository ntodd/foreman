package move

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"runtime"
	"strings"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// vmmConnectTimeout is how long the sending relay waits for the source
// VMM to connect after asking it to send the VM.
var vmmConnectTimeout = 30 * time.Second

type sendFile struct {
	index  int
	name   string
	f      *os.File
	base   string
	known  map[int64][sha256.Size]byte // what the receiver holds, by block
	primed bool
}

type inFrame struct {
	t byte
	p []byte
}

// sender is the sending end of one move.
type sender struct {
	cfg            SendConfig
	token          []byte
	emit           func(Event)
	logf           func(string, ...any)
	dial           func(context.Context) (net.Conn, error)
	connectTimeout time.Duration
	// workers read and hash blocks while the VM runs; pausedWorkers do
	// in the final sync, when the VM is paused and nothing else needs
	// the CPUs.
	workers       int
	pausedWorkers int

	files     []*sendFile
	conn      net.Conn
	fc        *frameConn
	inbox     chan inFrame
	readErr   error
	prog      progress
	stopAfter func() bool

	mu         sync.Mutex
	ch         net.Conn // the source VMM's migration connection
	chAwaiting bool     // the source VMM is waiting for a response

	// handover is set once State may have reached the destination: from
	// then on the source VM must not be resumed.
	handover bool

	// How long the switch took in a live move: from State reaching this
	// process (the VM is paused by then) to the destination's answer to
	// Complete, and the final disk sync within it.
	pauseMS     int64
	finalSyncMS int64
}

func newSender(cfg SendConfig, emit func(Event), logf func(string, ...any)) (*sender, error) {
	token, err := cfg.validate()
	if err != nil {
		return nil, err
	}
	s := &sender{
		cfg:            cfg,
		token:          token,
		emit:           emit,
		logf:           logf,
		connectTimeout: 60 * time.Second,
		workers:        max(1, min(4, runtime.GOMAXPROCS(0))),
		pausedWorkers:  max(1, min(16, runtime.GOMAXPROCS(0))),
		prog:           progress{emit: emit, moveID: cfg.MoveID},
	}
	s.dial = func(ctx context.Context) (net.Conn, error) {
		d := net.Dialer{Timeout: 10 * time.Second, KeepAlive: 15 * time.Second}
		return d.DialContext(ctx, "tcp", cfg.Connect)
	}
	return s, nil
}

// run makes the whole move.
func (s *sender) run(parent context.Context) (err error) {
	ctx, cancel := context.WithCancelCause(parent)
	defer cancel(nil)
	defer s.close()
	if err := s.start(ctx, cancel); err != nil {
		return s.failure(ctx, err)
	}
	if s.cfg.Mode == ModeLive {
		err = s.runLive(ctx)
	} else {
		err = s.runCold(ctx)
	}
	if err != nil {
		return s.failure(ctx, err)
	}
	return nil
}

// start opens the files, connects, and starts reading the receiver's
// frames. cancel is the cancel of ctx: an ERROR from the receiver
// cancels the move with it.
func (s *sender) start(ctx context.Context, cancel context.CancelCauseFunc) error {
	for i, spec := range s.cfg.Files {
		f, err := openInDir(s.cfg.Dir, spec.Name, unix.O_RDONLY, 0, false)
		if err != nil {
			return err
		}
		s.files = append(s.files, &sendFile{index: i, name: spec.Name, f: f, base: spec.Base})
	}
	if err := s.connect(ctx); err != nil {
		return err
	}
	s.stopAfter = context.AfterFunc(ctx, s.interrupt)
	s.inbox = make(chan inFrame, 4)
	go s.read(ctx, cancel)
	return nil
}

// close lets go of everything start and runLive opened.
func (s *sender) close() {
	if s.stopAfter != nil {
		s.stopAfter()
	}
	if s.conn != nil {
		s.conn.Close()
	}
	s.mu.Lock()
	if s.ch != nil {
		s.ch.Close()
	}
	s.mu.Unlock()
	for _, f := range s.files {
		f.f.Close()
	}
}

// interrupt unblocks the move when it is cancelled. The source VMM's
// connection only stops being read, so it can still be told no.
func (s *sender) interrupt() {
	s.conn.Close()
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ch != nil {
		s.ch.SetReadDeadline(time.Now())
	}
}

// failure settles why the move failed and tells the receiver.
func (s *sender) failure(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		err = context.Cause(ctx)
		if errors.Is(err, context.Canceled) {
			err = errCancelled
		}
	}
	var pe *peerError
	if s.fc != nil && !errors.As(err, &pe) && ctx.Err() == nil {
		s.fc.sendError(err.Error())
	}
	s.answerVMMError()
	return err
}

func (s *sender) lost(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return context.Cause(ctx)
	}
	return fmt.Errorf("lost the connection to the destination: %w", err)
}

// connect dials the receiver and makes the handshake, retrying until
// connectTimeout has passed: the receiver learns of the move a moment
// after the sender does.
func (s *sender) connect(ctx context.Context) error {
	deadline := time.Now().Add(s.connectTimeout)
	wait := 250 * time.Millisecond
	for attempt := 1; ; attempt++ {
		conn, err := s.dial(ctx)
		if err == nil {
			fc := newFrameConn(conn)
			stop := context.AfterFunc(ctx, func() { conn.Close() })
			err = clientHandshake(fc, s.cfg.MoveID, s.token)
			stop()
			if err == nil {
				s.conn, s.fc = conn, fc
				return s.sendManifest(ctx)
			}
			conn.Close()
			if errors.Is(err, errServerUnverified) {
				return err
			}
		}
		if ctx.Err() != nil {
			return context.Cause(ctx)
		}
		if attempt == 1 || attempt%10 == 0 {
			s.logf("move %s: can't start yet (%v); retrying", s.cfg.MoveID, err)
		}
		if time.Now().Add(wait).After(deadline) {
			return fmt.Errorf("couldn't start the move with %s within %s: %w", s.cfg.Connect, s.connectTimeout, err)
		}
		select {
		case <-ctx.Done():
			return context.Cause(ctx)
		case <-time.After(wait):
		}
		wait = min(2*wait, 2*time.Second)
	}
}

func (s *sender) sendManifest(ctx context.Context) error {
	names := make([]string, len(s.files))
	for i, f := range s.files {
		names[i] = f.name
	}
	body, err := json.Marshal(manifest{Mode: s.cfg.Mode, Files: names})
	if err != nil {
		return err
	}
	if err := s.fc.send(tManifest, body); err != nil {
		return s.lost(ctx, err)
	}
	stop := context.AfterFunc(ctx, func() { s.conn.Close() })
	defer stop()
	t, p, err := s.fc.read(maxFrame)
	if err != nil {
		return s.lost(ctx, err)
	}
	switch t {
	case tReady:
		return nil
	case tError:
		return &peerError{who: "destination", reason: string(p)}
	}
	return fmt.Errorf("the destination answered the manifest with frame type %#x", t)
}

// read passes the receiver's frames to await, and cancels the move if
// the receiver reports an error.
func (s *sender) read(ctx context.Context, cancel context.CancelCauseFunc) {
	defer close(s.inbox)
	for {
		t, p, err := s.fc.read(maxFrame)
		if err != nil {
			s.readErr = err
			return
		}
		if t == tError {
			cancel(&peerError{who: "destination", reason: string(p)})
			return
		}
		select {
		case s.inbox <- inFrame{t: t, p: bytes.Clone(p)}:
		case <-ctx.Done():
			return
		}
	}
}

// await waits for the receiver's next frame, which must be of type want.
func (s *sender) await(ctx context.Context, want byte) ([]byte, error) {
	select {
	case f, ok := <-s.inbox:
		if !ok {
			return nil, s.lost(ctx, unexpected(s.readErr))
		}
		if f.t != want {
			return nil, fmt.Errorf("the destination sent frame type %#x, not %#x", f.t, want)
		}
		return f.p, nil
	case <-ctx.Done():
		return nil, context.Cause(ctx)
	}
}

func (s *sender) runCold(ctx context.Context) error {
	if err := s.diskPass(ctx, phaseDisks); err != nil {
		return err
	}
	if err := s.fc.send(tDone); err != nil {
		return s.lost(ctx, err)
	}
	_, err := s.await(ctx, tAck)
	return err
}

// diskPass sends what changed in every file since the receiver last
// heard, and waits until the receiver has it on disk.
func (s *sender) diskPass(ctx context.Context, phase string) error {
	s.prog.start(phase)
	if err := s.fc.write(tPassBegin, []byte(phase)); err != nil {
		return s.lost(ctx, err)
	}
	workers := s.workers
	if phase == phaseFinalSync {
		workers = s.pausedWorkers
	}
	for _, sf := range s.files {
		if err := s.sendFilePass(ctx, sf, workers); err != nil {
			return fmt.Errorf("%s: %w", sf.name, err)
		}
	}
	if err := s.fc.send(tPassEnd); err != nil {
		return s.lost(ctx, err)
	}
	_, err := s.await(ctx, tPassOK)
	return err
}

func (s *sender) sendFilePass(ctx context.Context, sf *sendFile, workers int) error {
	if !sf.primed {
		sf.known = map[int64][sha256.Size]byte{}
		if sf.base != "" {
			known, err := hashFile(ctx, sf.base, workers)
			if err != nil {
				return fmt.Errorf("reading the base %s: %w", sf.base, err)
			}
			sf.known = known
		}
		sf.primed = true
	}
	fi, err := sf.f.Stat()
	if err != nil {
		return err
	}
	size := fi.Size()
	if size > maxFileSize {
		return fmt.Errorf("%d bytes is past the size limit", size)
	}
	exts, err := dataExtents(sf.f, size)
	if err != nil {
		return err
	}

	idx := binary.BigEndian.AppendUint16(nil, uint16(sf.index))
	var zeroStart, zeroEnd int64 = -1, -1
	flushZeros := func() error {
		if zeroStart < 0 {
			return nil
		}
		frame := binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint64(nil, uint64(zeroStart)), uint64(zeroEnd-zeroStart))
		zeroStart = -1
		return s.fc.write(tZero, idx, frame)
	}
	err = scanBlocks(ctx, sf.f, size, passBlocks(exts, sf.known, size), workers, func(b *block) error {
		off := b.idx * blockSize
		held, had := sf.known[b.idx]
		if b.zero {
			if !had {
				return nil
			}
			delete(sf.known, b.idx)
			if zeroStart >= 0 && zeroEnd == off {
				zeroEnd += blockSize
				return nil
			}
			if err := flushZeros(); err != nil {
				return err
			}
			zeroStart, zeroEnd = off, off+blockSize
			return nil
		}
		if had && held == b.sum {
			return nil
		}
		if err := flushZeros(); err != nil {
			return err
		}
		if err := s.fc.write(tData, idx, binary.BigEndian.AppendUint64(nil, uint64(off)), b.buf[:b.n]); err != nil {
			return err
		}
		sf.known[b.idx] = b.sum
		s.prog.add(int64(b.n))
		return nil
	})
	if err == nil {
		err = flushZeros()
	}
	if err != nil {
		return s.lost(ctx, err)
	}
	// Past the end, the receiver holds zeros after the truncate.
	for i := range sf.known {
		if i >= numBlocks(size) {
			delete(sf.known, i)
		}
	}
	if err := s.fc.write(tFileEnd, idx, binary.BigEndian.AppendUint64(nil, uint64(size))); err != nil {
		return s.lost(ctx, err)
	}
	return nil
}

// runLive syncs the disks while the VM runs, then relays Cloud
// Hypervisor's migration, syncing the disks once more before State.
func (s *sender) runLive(ctx context.Context) error {
	if err := s.diskPass(ctx, phaseDisks); err != nil {
		return err
	}
	if err := s.diskPass(ctx, phaseDisksAgain); err != nil {
		return err
	}

	ln, err := listenUnix(s.cfg.Live.MigrateSocket)
	if err != nil {
		return err
	}
	defer ln.Close()
	apiCtx, apiCancel := context.WithCancel(ctx)
	defer apiCancel()
	apiErr := make(chan error, 1)
	go func() { apiErr <- askToSend(apiCtx, s.cfg.Live) }()
	ch, err := acceptVMM(ctx, ln, apiErr, vmmConnectTimeout)
	ln.Close()
	if err != nil {
		return err
	}
	s.mu.Lock()
	s.ch = ch
	s.mu.Unlock()
	if ctx.Err() != nil {
		return context.Cause(ctx)
	}

	var m chMachine
	var stateAt time.Time
	hooks := relayHooks{
		before: func(req chRequest, _ []byte) error {
			switch req.cmd {
			case cmdMemory:
				if s.prog.phase != phaseMemory {
					s.prog.start(phaseMemory)
				}
			case cmdState:
				// The VM is paused and its disks are let go of: last
				// chance to bring them up to date.
				stateAt = time.Now()
				if err := s.diskPass(ctx, phaseFinalSync); err != nil {
					return err
				}
				s.finalSyncMS = time.Since(stateAt).Milliseconds()
				s.handover = true
			}
			return nil
		},
		after: func(req chRequest) error {
			if req.cmd == cmdState {
				if err := s.fc.flush(); err != nil {
					return s.lost(ctx, err)
				}
				s.emit(Event{Event: "handover", MoveID: s.cfg.MoveID})
			}
			return nil
		},
		memory: s.prog.add,
	}
	for {
		req, err := relayRequest(ch, migWriter{s.fc}, &m, hooks)
		if err != nil {
			if ctx.Err() != nil {
				return context.Cause(ctx)
			}
			if errors.Is(err, io.EOF) {
				return errors.New("the source VMM closed the migration connection (it gave up on the migration)")
			}
			return err
		}
		if err := s.fc.flush(); err != nil {
			return s.lost(ctx, err)
		}
		s.chAwaiting = true
		p, err := s.await(ctx, tMigResp)
		if err != nil {
			return err
		}
		var resp chResponse
		if len(p) != chHeaderSize {
			return fmt.Errorf("a %d byte answer to %s", len(p), cmdName(req.cmd))
		}
		copy(resp.raw[:], p)
		if err := resp.check(); err != nil {
			return fmt.Errorf("the answer to %s: %w", cmdName(req.cmd), err)
		}
		if _, err := ch.Write(resp.raw[:]); err != nil {
			return fmt.Errorf("the source VMM went away: %w", err)
		}
		s.chAwaiting = false
		if !resp.ok() {
			return fmt.Errorf("the destination VMM refused %s", cmdName(req.cmd))
		}
		if req.completes() {
			if !stateAt.IsZero() {
				s.pauseMS = time.Since(stateAt).Milliseconds()
			}
			return nil
		}
	}
}

// answerVMMError tells a source VMM that is waiting for an answer that
// the migration failed, so it resumes the VM rather than wait.
func (s *sender) answerVMMError() {
	s.mu.Lock()
	ch := s.ch
	s.mu.Unlock()
	if ch == nil || !s.chAwaiting {
		return
	}
	ch.SetWriteDeadline(time.Now().Add(time.Second))
	ch.Write(errorResponse())
	s.chAwaiting = false
}

// listenUnix listens on path, replacing a stale socket left there.
func listenUnix(path string) (*net.UnixListener, error) {
	if fi, err := os.Lstat(path); err == nil {
		if fi.Mode()&os.ModeSocket == 0 {
			return nil, fmt.Errorf("%s is in the way of the migration socket", path)
		}
		os.Remove(path)
	}
	return net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
}

// acceptVMM waits for the source VMM to connect. An error from the API
// call ends the wait; success doesn't, since the API may answer before
// or after the VMM connects.
func acceptVMM(ctx context.Context, ln *net.UnixListener, apiErr <-chan error, timeout time.Duration) (net.Conn, error) {
	type accepted struct {
		conn net.Conn
		err  error
	}
	got := make(chan accepted, 1)
	go func() {
		conn, err := ln.Accept()
		got <- accepted{conn, err}
	}()
	fail := func(err error) (net.Conn, error) {
		ln.Close()
		if a := <-got; a.conn != nil {
			a.conn.Close()
		}
		return nil, err
	}
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		select {
		case a := <-got:
			if a.err != nil {
				return nil, fmt.Errorf("waiting for the VMM to connect: %w", a.err)
			}
			return a.conn, nil
		case err := <-apiErr:
			if err != nil {
				return fail(err)
			}
			apiErr = nil
		case <-timer.C:
			return fail(fmt.Errorf("the VMM didn't connect to %s within %s", ln.Addr(), timeout))
		case <-ctx.Done():
			return fail(context.Cause(ctx))
		}
	}
}

// askToSend asks the source VMM to migrate its VM to the relay
// (PUT /api/v1/vm.send-migration, SendMigrationData in
// vmm/src/api/openapi/cloud-hypervisor.yaml at v54.1). v54.1 answers once
// the migration has started (lib.rs:3409-3413, vm_send_migration).
func askToSend(ctx context.Context, live *LiveSpec) error {
	downtime := live.DowntimeMS
	if downtime == 0 {
		downtime = defaultDowntimeMS
	}
	body, err := json.Marshal(struct {
		DestinationURL string `json:"destination_url"`
		DowntimeMS     int64  `json:"downtime_ms"`
	}{"unix:" + live.MigrateSocket, downtime})
	if err != nil {
		return err
	}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			var d net.Dialer
			return d.DialContext(ctx, "unix", live.APISocket)
		},
		DisableKeepAlives: true,
	}
	defer transport.CloseIdleConnections()
	req, err := http.NewRequestWithContext(ctx, http.MethodPut, "http://localhost/api/v1/vm.send-migration", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := (&http.Client{Transport: transport}).Do(req)
	if err != nil {
		return fmt.Errorf("asking the VMM to send the VM: %w", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode/100 != 2 {
		msg, _ := io.ReadAll(io.LimitReader(resp.Body, 4<<10))
		return fmt.Errorf("the VMM wouldn't send the VM (%s): %s", resp.Status, strings.TrimSpace(string(msg)))
	}
	return nil
}
