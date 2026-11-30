package move

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// chConnectTimeout is how long the receiving relay keeps trying the
// destination VMM's migration socket.
var chConnectTimeout = 30 * time.Second

type manifest struct {
	Mode  string   `json:"mode"`
	Files []string `json:"files"`
}

type recvFile struct {
	name  string
	f     *os.File
	ended bool
}

// session is the receiving end of one move.
type session struct {
	srv   *Server
	exp   *expectation
	fc    *frameConn
	prog  progress
	files []*recvFile

	mu sync.Mutex
	ch net.Conn // the destination VMM, in a live move

	inPass         bool
	phase          string
	passes         int
	finalSynced    bool
	stateForwarded bool
	chm            chMachine
	mig            migReader
}

func newSession(srv *Server, exp *expectation, fc *frameConn) *session {
	return &session{
		srv:  srv,
		exp:  exp,
		fc:   fc,
		prog: progress{emit: srv.emit, moveID: exp.MoveID},
		mig:  migReader{fc: fc},
	}
}

// interrupt unblocks the session when its move is cancelled.
func (sess *session) interrupt() {
	sess.fc.conn.Close()
	sess.mu.Lock()
	defer sess.mu.Unlock()
	if sess.ch != nil {
		sess.ch.Close()
	}
}

func (sess *session) run(ctx context.Context) error {
	t, p, err := sess.fc.read(maxFrame)
	if err != nil {
		return sess.lost(ctx, err)
	}
	if t != tManifest {
		return fmt.Errorf("expected the manifest, got frame type %#x", t)
	}
	var m manifest
	if err := strictJSON(p, &m); err != nil {
		return fmt.Errorf("manifest: %w", err)
	}
	sess.fc.conn.SetDeadline(time.Time{})
	if err := sess.prepare(ctx, m); err != nil {
		return err
	}
	if err := sess.fc.send(tReady); err != nil {
		return sess.lost(ctx, err)
	}
	return sess.loop(ctx)
}

// prepare checks the sender's files against the expectation and opens
// them, basing those that have a base.
func (sess *session) prepare(ctx context.Context, m manifest) error {
	exp := sess.exp
	if m.Mode != exp.Mode {
		return fmt.Errorf("the sender is making a %s move; this one is %s", m.Mode, exp.Mode)
	}
	want := map[string]FileSpec{}
	for _, f := range exp.Files {
		want[f.Name] = f
	}
	seen := map[string]bool{}
	for _, name := range m.Files {
		if err := checkName(name); err != nil {
			return err
		}
		if _, ok := want[name]; !ok {
			return fmt.Errorf("%s isn't one of this move's files", name)
		}
		if seen[name] {
			return fmt.Errorf("%s is listed twice", name)
		}
		seen[name] = true
	}
	for _, f := range exp.Files {
		if !seen[f.Name] {
			return fmt.Errorf("the sender left out %s", f.Name)
		}
	}

	if err := os.MkdirAll(exp.Dir, 0o700); err != nil {
		return err
	}
	for _, name := range m.Files {
		f, err := openInDir(exp.Dir, name, unix.O_RDWR|unix.O_CREAT|unix.O_TRUNC, 0o600, true)
		if err != nil {
			return err
		}
		sess.files = append(sess.files, &recvFile{name: name, f: f})
		if err := f.Chmod(0o600); err != nil {
			return err
		}
		if base := want[name].Base; base != "" {
			if err := sess.copyBase(ctx, f, base); err != nil {
				return fmt.Errorf("copying the base of %s: %w", name, err)
			}
		}
	}
	return nil
}

func (sess *session) copyBase(ctx context.Context, f *os.File, base string) error {
	src, err := os.Open(base)
	if err != nil {
		return err
	}
	defer src.Close()
	return copySparse(ctx, f, src)
}

func (sess *session) loop(ctx context.Context) error {
	for {
		t, p, err := sess.fc.read(maxFrame)
		if err != nil {
			return sess.lost(ctx, err)
		}
		switch t {
		case tPassBegin:
			err = sess.passBegin(string(p))
		case tData:
			err = sess.data(p)
		case tZero:
			err = sess.zero(p)
		case tFileEnd:
			err = sess.fileEnd(p)
		case tPassEnd:
			err = sess.passEnd(ctx)
		case tDone:
			return sess.done(ctx)
		case tMig:
			var finished bool
			if finished, err = sess.migration(ctx, p); err == nil && finished {
				return nil
			}
		case tError:
			return &peerError{who: "sender", reason: string(p)}
		default:
			err = fmt.Errorf("unexpected frame type %#x", t)
		}
		if err != nil {
			if ctx.Err() != nil {
				return context.Cause(ctx)
			}
			return err
		}
	}
}

func (sess *session) lost(ctx context.Context, err error) error {
	if ctx.Err() != nil {
		return context.Cause(ctx)
	}
	return fmt.Errorf("lost the connection to the sender: %w", err)
}

func (sess *session) passBegin(phase string) error {
	if sess.stateForwarded {
		return errors.New("a disk pass after the VM state went to the destination VMM")
	}
	if sess.inPass {
		return errors.New("a disk pass began inside another")
	}
	switch {
	case phase == phaseDisks:
	case sess.exp.Mode == ModeLive && (phase == phaseDisksAgain || phase == phaseFinalSync):
	default:
		return fmt.Errorf("a %q pass in a %s move", phase, sess.exp.Mode)
	}
	sess.inPass = true
	sess.phase = phase
	sess.finalSynced = false
	for _, f := range sess.files {
		f.ended = false
	}
	sess.prog.start(phase)
	return nil
}

// file looks up the file a frame names, which must still be open for
// writing in this pass.
func (sess *session) file(p []byte) (*recvFile, error) {
	if !sess.inPass {
		return nil, errors.New("disk data outside a pass")
	}
	idx := int(binary.BigEndian.Uint16(p[0:2]))
	if idx >= len(sess.files) {
		return nil, fmt.Errorf("file %d of %d", idx, len(sess.files))
	}
	f := sess.files[idx]
	if f.ended {
		return nil, fmt.Errorf("data for %s after its end", f.name)
	}
	return f, nil
}

func (sess *session) data(p []byte) error {
	if len(p) < 10 {
		return errors.New("a short DATA frame")
	}
	f, err := sess.file(p)
	if err != nil {
		return err
	}
	off := binary.BigEndian.Uint64(p[2:10])
	data := p[10:]
	if off > maxFileSize || uint64(len(data)) > maxFileSize-off {
		return fmt.Errorf("data for %s at %d, past the size limit", f.name, off)
	}
	if _, err := f.f.WriteAt(data, int64(off)); err != nil {
		return err
	}
	sess.prog.add(int64(len(data)))
	return nil
}

func (sess *session) zero(p []byte) error {
	if len(p) != 18 {
		return errors.New("a ZERO frame of the wrong size")
	}
	f, err := sess.file(p)
	if err != nil {
		return err
	}
	off := binary.BigEndian.Uint64(p[2:10])
	length := binary.BigEndian.Uint64(p[10:18])
	if off > maxFileSize || length > maxFileSize-off {
		return fmt.Errorf("zeros for %s at %d, past the size limit", f.name, off)
	}
	return punchHole(f.f, int64(off), int64(length))
}

func (sess *session) fileEnd(p []byte) error {
	if len(p) != 10 {
		return errors.New("a FILE_END frame of the wrong size")
	}
	f, err := sess.file(p)
	if err != nil {
		return err
	}
	size := binary.BigEndian.Uint64(p[2:10])
	if size > maxFileSize {
		return fmt.Errorf("%s would be %d bytes, past the size limit", f.name, size)
	}
	if err := f.f.Truncate(int64(size)); err != nil {
		return err
	}
	if err := f.f.Sync(); err != nil {
		return err
	}
	f.ended = true
	return nil
}

func (sess *session) passEnd(ctx context.Context) error {
	if !sess.inPass {
		return errors.New("a pass ended that hadn't begun")
	}
	for _, f := range sess.files {
		if !f.ended {
			return fmt.Errorf("the %s pass ended without %s", sess.phase, f.name)
		}
	}
	if err := sess.syncDirs(); err != nil {
		return err
	}
	sess.inPass = false
	sess.passes++
	sess.finalSynced = sess.phase == phaseFinalSync
	if err := sess.fc.send(tPassOK); err != nil {
		return sess.lost(ctx, err)
	}
	return nil
}

// syncDirs fsyncs the directories the files are in.
func (sess *session) syncDirs() error {
	dirs := map[string]bool{sess.exp.Dir: true}
	for _, f := range sess.files {
		dirs[filepath.Dir(filepath.Join(sess.exp.Dir, f.name))] = true
	}
	for d := range dirs {
		if err := syncDir(d); err != nil {
			return err
		}
	}
	return nil
}

func (sess *session) done(ctx context.Context) error {
	if sess.exp.Mode == ModeLive {
		return errors.New("DONE in a live move, which ends with the migration")
	}
	if sess.inPass || sess.passes == 0 {
		return errors.New("DONE before a whole disk pass")
	}
	sess.srv.emit(Event{Event: "received", MoveID: sess.exp.MoveID})
	if err := sess.fc.send(tAck); err != nil {
		sess.srv.logf("move %s: received, but the ACK didn't go: %v", sess.exp.MoveID, err)
	}
	return nil
}

// migration relays one Cloud Hypervisor request, which begins with the
// MIG frame p, to the destination VMM, and its response back. It
// reports whether that finished the move.
func (sess *session) migration(ctx context.Context, p []byte) (bool, error) {
	if sess.exp.Mode != ModeLive {
		return false, fmt.Errorf("a migration stream in a %s move", sess.exp.Mode)
	}
	if sess.inPass {
		return false, errors.New("a migration request inside a disk pass")
	}
	if sess.ch == nil {
		ch, err := dialUnixRetry(ctx, sess.exp.Live.MigrateSocket, chConnectTimeout)
		if err != nil {
			return false, err
		}
		sess.mu.Lock()
		sess.ch = ch
		sess.mu.Unlock()
		if ctx.Err() != nil { // cancelled while dialing: interrupt missed it
			ch.Close()
			return false, context.Cause(ctx)
		}
	}
	sess.mig.pending = p
	req, err := relayRequest(&sess.mig, sess.ch, &sess.chm, relayHooks{
		before: func(req chRequest, payload []byte) error { return sess.beforeForward(ctx, req, payload) },
		after:  sess.afterForward,
		memory: sess.prog.add,
	})
	if err != nil {
		return false, err
	}
	name := cmdName(req.cmd)
	if len(sess.mig.pending) != 0 {
		return false, fmt.Errorf("a MIG frame ran past the end of a %s request", name)
	}
	resp, err := readCHResponse(sess.ch)
	if err != nil {
		return false, fmt.Errorf("the destination VMM didn't answer %s: %w", name, unexpected(err))
	}
	if !resp.ok() {
		sess.fc.send(tMigResp, resp.raw[:])
		return false, fmt.Errorf("the destination VMM refused %s", name)
	}
	if req.completes() {
		sess.srv.emit(Event{Event: "received", MoveID: sess.exp.MoveID})
	}
	if err := sess.fc.send(tMigResp, resp.raw[:]); err != nil {
		if req.completes() {
			sess.srv.logf("move %s: received, but the answer to %s didn't go back: %v", sess.exp.MoveID, name, err)
			return true, nil
		}
		return false, sess.lost(ctx, err)
	}
	return req.completes(), nil
}

func (sess *session) beforeForward(ctx context.Context, req chRequest, payload []byte) error {
	switch req.cmd {
	case cmdConfig:
		// A verdict left over from before this config doesn't count.
		select {
		case <-sess.exp.verdicts:
		default:
		}
		var compact bytes.Buffer
		if err := json.Compact(&compact, payload); err != nil {
			return err
		}
		sess.srv.emit(Event{Event: "config", MoveID: sess.exp.MoveID, JSON: compact.Bytes()})
		select {
		case v := <-sess.exp.verdicts:
			if !v.ok {
				if v.reason == "" {
					return errors.New("config rejected")
				}
				return fmt.Errorf("config rejected: %s", v.reason)
			}
		case <-ctx.Done():
			return context.Cause(ctx)
		}
	case cmdMemory:
		if sess.prog.phase != phaseMemory {
			sess.prog.start(phaseMemory)
		}
	case cmdState:
		if !sess.finalSynced {
			return errors.New("the VM state arrived before the final disk sync")
		}
		sess.stateForwarded = true
	}
	return nil
}

func (sess *session) afterForward(req chRequest) error {
	if req.cmd == cmdState {
		sess.srv.emit(Event{Event: "handover", MoveID: sess.exp.MoveID})
	}
	return nil
}

// finish closes everything and reports a failure.
func (sess *session) finish(ctx context.Context, err error) {
	for _, f := range sess.files {
		f.f.Close()
	}
	sess.mu.Lock()
	if sess.ch != nil {
		sess.ch.Close()
	}
	sess.mu.Unlock()
	if err == nil {
		sess.fc.conn.Close()
		return
	}

	reason := err.Error()
	switch cause := context.Cause(ctx); {
	case errors.Is(cause, errCancelled):
		reason = errCancelled.Error()
	case ctx.Err() != nil:
		reason = errShutdown.Error()
	}
	var pe *peerError
	tell := !errors.As(err, &pe) && ctx.Err() == nil
	if tell {
		sess.fc.sendError(reason)
	}
	var handover *bool
	if sess.exp.Mode == ModeLive {
		h := sess.stateForwarded
		handover = &h
	}
	sess.srv.logf("move %s failed: %s", sess.exp.MoveID, reason)
	sess.srv.emit(failedEvent(sess.exp.MoveID, reason, handover))
	if tell {
		sess.fc.lingerClose()
	} else {
		sess.fc.conn.Close()
	}
}

// dialUnixRetry connects to a unix socket, retrying until within has
// passed.
func dialUnixRetry(ctx context.Context, path string, within time.Duration) (net.Conn, error) {
	deadline := time.Now().Add(within)
	for {
		var d net.Dialer
		conn, err := d.DialContext(ctx, "unix", path)
		if err == nil {
			return conn, nil
		}
		if ctx.Err() != nil {
			return nil, context.Cause(ctx)
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("the VMM isn't taking connections on %s: %w", path, err)
		}
		select {
		case <-ctx.Done():
			return nil, context.Cause(ctx)
		case <-time.After(100 * time.Millisecond):
		}
	}
}
