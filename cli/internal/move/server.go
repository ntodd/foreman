package move

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"errors"
	"fmt"
	"net"
	"sync"
	"time"
)

// errCancelled is why a move stopped when it was told to.
var errCancelled = errors.New("cancelled")

// errShutdown is why a move stopped when serve was.
var errShutdown = errors.New("the receiving side is shutting down")

// Server receives moves on a listener. It is safe for concurrent use.
type Server struct {
	emit func(Event)
	logf func(string, ...any)

	mu       sync.Mutex
	moves    map[string]*expectation
	sessions sync.WaitGroup
}

// expectation is a registered move and the state of its one session.
type expectation struct {
	Expectation
	token     []byte
	claimed   bool
	cancelled bool
	cancel    context.CancelCauseFunc
	verdicts  chan verdict
}

type verdict struct {
	ok     bool
	reason string
}

// NewServer makes a server that reports through emit and logs through
// logf.
func NewServer(emit func(Event), logf func(string, ...any)) *Server {
	return &Server{emit: emit, logf: logf, moves: map[string]*expectation{}}
}

// Expect registers a move to accept.
func (s *Server) Expect(e Expectation) error {
	token, err := e.validate()
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.moves[e.MoveID]; ok {
		return fmt.Errorf("move %s is already expected", e.MoveID)
	}
	s.moves[e.MoveID] = &expectation{Expectation: e, token: token, verdicts: make(chan verdict, 1)}
	return nil
}

// Cancel drops a move, and stops its session if it has one. It reports
// false if there was no such move.
func (s *Server) Cancel(moveID string) bool {
	s.mu.Lock()
	exp := s.moves[moveID]
	if exp == nil {
		s.mu.Unlock()
		return false
	}
	delete(s.moves, moveID)
	exp.cancelled = true
	cancel := exp.cancel
	s.mu.Unlock()
	if cancel != nil {
		cancel(errCancelled) // the session reports it
	} else {
		s.emit(failedEvent(moveID, errCancelled.Error(), nil))
	}
	return true
}

// Verdict answers a config event.
func (s *Server) Verdict(moveID string, ok bool, reason string) error {
	s.mu.Lock()
	exp := s.moves[moveID]
	s.mu.Unlock()
	if exp == nil {
		return fmt.Errorf("no move %s", moveID)
	}
	select {
	case exp.verdicts <- verdict{ok: ok, reason: reason}:
		return nil
	default:
		return fmt.Errorf("move %s already has a verdict waiting", moveID)
	}
}

// Serve accepts connections until ctx is done or the listener fails.
func (s *Server) Serve(ctx context.Context, ln net.Listener) error {
	stop := context.AfterFunc(ctx, func() { ln.Close() })
	defer stop()
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				return nil
			}
			s.logf("accept: %v", err)
			select {
			case <-ctx.Done():
				return nil
			case <-time.After(100 * time.Millisecond):
			}
			continue
		}
		s.sessions.Add(1)
		go func() {
			defer s.sessions.Done()
			s.handleConn(ctx, conn)
		}()
	}
}

// Wait waits for every session to end.
func (s *Server) Wait() { s.sessions.Wait() }

func (s *Server) handleConn(ctx context.Context, conn net.Conn) {
	fc := newFrameConn(conn)
	exp, sctx, err := s.handshake(ctx, fc)
	if err != nil {
		s.logf("refused a connection from %s: %v", conn.RemoteAddr(), err)
		conn.Close()
		return
	}
	defer exp.cancel(nil)
	defer s.forget(exp)
	s.logf("move %s: session from %s", exp.MoveID, conn.RemoteAddr())

	sess := newSession(s, exp, fc)
	stop := context.AfterFunc(sctx, sess.interrupt)
	err = sess.run(sctx)
	stop()
	sess.finish(sctx, err)
}

// handshake authenticates the sender and claims its move. The returned
// context ends when the move is cancelled or the server stops.
func (s *Server) handshake(ctx context.Context, fc *frameConn) (*expectation, context.Context, error) {
	fc.conn.SetDeadline(time.Now().Add(handshakeTimeout))
	hello, err := readHello(fc)
	if err != nil {
		return nil, nil, err
	}
	s.mu.Lock()
	exp := s.moves[hello.MoveID]
	claimed := exp != nil && exp.claimed
	s.mu.Unlock()
	if exp == nil {
		return nil, nil, fmt.Errorf("unknown move %q", hello.MoveID)
	}
	if claimed {
		return nil, nil, fmt.Errorf("move %s already has a session", hello.MoveID)
	}

	serverNonce := make([]byte, nonceSize)
	rand.Read(serverNonce)
	if err := fc.send(tChallenge, serverNonce); err != nil {
		return nil, nil, err
	}
	t, p, err := fc.read(preAuthMaxFrame)
	if err != nil {
		return nil, nil, fmt.Errorf("move %s: reading the proof: %w", hello.MoveID, err)
	}
	if t != tProof || !hmac.Equal(p, proof(exp.token, hello.MoveID, hello.Nonce, serverNonce, "client")) {
		return nil, nil, fmt.Errorf("move %s: bad proof", hello.MoveID)
	}

	s.mu.Lock()
	if s.moves[hello.MoveID] != exp || exp.claimed {
		s.mu.Unlock()
		return nil, nil, fmt.Errorf("move %s already has a session", hello.MoveID)
	}
	sctx, cancel := context.WithCancelCause(ctx)
	exp.claimed = true
	exp.cancel = cancel
	s.mu.Unlock()

	// The move is claimed now. If this send fails, the session fails on
	// its first read, and the move with it, rather than waiting for
	// another sender that could be a replay.
	fc.send(tServerProof, proof(exp.token, hello.MoveID, hello.Nonce, serverNonce, "server"))
	return exp, sctx, nil
}

// forget drops a finished move.
func (s *Server) forget(exp *expectation) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.moves[exp.MoveID] == exp {
		delete(s.moves, exp.MoveID)
	}
}

// command acts on one line of serve's stdin.
func (s *Server) command(line []byte) {
	var c struct {
		Expect  *Expectation `json:"expect"`
		Cancel  *string      `json:"cancel"`
		Verdict *struct {
			MoveID string `json:"move_id"`
			OK     *bool  `json:"ok"`
			Reason string `json:"reason"`
		} `json:"verdict"`
	}
	if err := strictJSON(line, &c); err != nil {
		s.commandError("", fmt.Sprintf("can't read the command: %v", err))
		return
	}
	n := 0
	for _, set := range []bool{c.Expect != nil, c.Cancel != nil, c.Verdict != nil} {
		if set {
			n++
		}
	}
	if n != 1 {
		s.commandError("", "a command is one of expect, cancel or verdict")
		return
	}
	switch {
	case c.Expect != nil:
		e := *c.Expect
		if err := s.Expect(e); err != nil {
			s.mu.Lock()
			_, dup := s.moves[e.MoveID]
			s.mu.Unlock()
			if dup || e.MoveID == "" {
				s.commandError(e.MoveID, err.Error())
			} else {
				s.emit(failedEvent(e.MoveID, "invalid expectation: "+err.Error(), nil))
			}
			return
		}
		s.logf("move %s: expecting a %s move into %s", e.MoveID, e.Mode, e.Dir)
	case c.Cancel != nil:
		if !s.Cancel(*c.Cancel) {
			s.commandError(*c.Cancel, "no such move to cancel")
		}
	case c.Verdict != nil:
		v := c.Verdict
		if v.OK == nil {
			s.commandError(v.MoveID, "a verdict needs ok")
			return
		}
		if err := s.Verdict(v.MoveID, *v.OK, v.Reason); err != nil {
			s.commandError(v.MoveID, err.Error())
		}
	}
}

func (s *Server) commandError(moveID, reason string) {
	s.logf("command: %s", reason)
	s.emit(Event{Event: "error", MoveID: moveID, Reason: reason})
}
