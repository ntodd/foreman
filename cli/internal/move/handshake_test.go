package move

import (
	"crypto/rand"
	"errors"
	"io"
	"net"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func coldExpectation(t *testing.T) Expectation {
	t.Helper()
	return Expectation{
		MoveID: randomID(),
		Token:  randomToken(t),
		Dir:    filepath.Join(t.TempDir(), "staging"),
		Files:  []FileSpec{{Name: "data.raw"}},
		Mode:   ModeCold,
	}
}

func dialHarness(t *testing.T, h *harness) *frameConn {
	t.Helper()
	conn, err := net.Dial("tcp", h.addr)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	return newFrameConn(conn)
}

func TestHandshakeAcceptsTheMoveToken(t *testing.T) {
	h := newHarness(t)
	exp := coldExpectation(t)
	h.expect(t, exp)

	fc := dialHarness(t, h)
	if err := clientHandshake(fc, exp.MoveID, decodeToken(t, exp.Token)); err != nil {
		t.Fatalf("handshake: %v", err)
	}
}

func TestHandshakeRefusesAWrongToken(t *testing.T) {
	h := newHarness(t)
	exp := coldExpectation(t)
	h.expect(t, exp)

	fc := dialHarness(t, h)
	err := clientHandshake(fc, exp.MoveID, decodeToken(t, randomToken(t)))
	if err == nil {
		t.Fatal("handshake with the wrong token succeeded")
	}
	if errors.Is(err, errServerUnverified) {
		t.Fatalf("the server should refuse before proving itself, got %v", err)
	}
	waitForLog(t, h, "proof")

	// A bad attempt doesn't use up the move: the real sender still gets in.
	fc = dialHarness(t, h)
	if err := clientHandshake(fc, exp.MoveID, decodeToken(t, exp.Token)); err != nil {
		t.Fatalf("handshake after a bad attempt: %v", err)
	}
}

func TestHandshakeRefusesAnUnknownMove(t *testing.T) {
	h := newHarness(t)
	exp := coldExpectation(t)
	// Not registered.

	fc := dialHarness(t, h)
	err := clientHandshake(fc, exp.MoveID, decodeToken(t, exp.Token))
	if err == nil {
		t.Fatal("handshake for an unknown move succeeded")
	}
	waitForLog(t, h, "unknown move")
}

func TestHandshakeRefusesASecondSession(t *testing.T) {
	h := newHarness(t)
	exp := coldExpectation(t)
	h.expect(t, exp)
	token := decodeToken(t, exp.Token)

	first := dialHarness(t, h)
	if err := clientHandshake(first, exp.MoveID, token); err != nil {
		t.Fatalf("first handshake: %v", err)
	}

	// Replaying the move while the first session is open is refused.
	second := dialHarness(t, h)
	if err := clientHandshake(second, exp.MoveID, token); err == nil {
		t.Fatal("a second session for the same move was accepted")
	}

	// So is one after the first session ended.
	first.conn.Close()
	h.events.waitFor(t, "failed", exp.MoveID)
	third := dialHarness(t, h)
	if err := clientHandshake(third, exp.MoveID, token); err == nil {
		t.Fatal("a session after the move ended was accepted")
	}
}

func TestClientVerifiesTheServer(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	// An impostor that answers every client but doesn't know the token.
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		fc := newFrameConn(conn)
		if _, _, err := fc.read(preAuthMaxFrame); err != nil {
			return
		}
		nonce := make([]byte, nonceSize)
		rand.Read(nonce)
		fc.send(tChallenge, nonce)
		if _, _, err := fc.read(preAuthMaxFrame); err != nil {
			return
		}
		fake := make([]byte, 32)
		rand.Read(fake)
		fc.send(tServerProof, fake)
		io.Copy(io.Discard, conn)
	}()

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	err = clientHandshake(newFrameConn(conn), randomID(), decodeToken(t, randomToken(t)))
	if !errors.Is(err, errServerUnverified) {
		t.Fatalf("want errServerUnverified, got %v", err)
	}
}

func TestHandshakeTimesOut(t *testing.T) {
	old := handshakeTimeout
	handshakeTimeout = 200 * time.Millisecond
	t.Cleanup(func() { handshakeTimeout = old })

	h := newHarness(t)
	fc := dialHarness(t, h)
	fc.conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	start := time.Now()
	_, err := fc.conn.Read(make([]byte, 1))
	if err == nil {
		t.Fatal("the server sent something to a silent client")
	}
	var ne net.Error
	if errors.As(err, &ne) && ne.Timeout() {
		t.Fatal("the server never closed a silent client")
	}
	if time.Since(start) > 3*time.Second {
		t.Fatalf("the server took %s to drop a silent client", time.Since(start))
	}
}

func TestHandshakeRefusesOversizedFramesBeforeAuth(t *testing.T) {
	h := newHarness(t)
	fc := dialHarness(t, h)
	big := make([]byte, preAuthMaxFrame+1)
	fc.send(tHello, big)
	if _, _, err := fc.read(preAuthMaxFrame); err == nil {
		t.Fatal("the server answered an oversized hello")
	}
	waitForLog(t, h, "limit")
}

func waitForLog(t *testing.T, h *harness, want string) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if strings.Contains(h.logs.String(), want) {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("destination log doesn't mention %q:\n%s", want, h.logs)
}
