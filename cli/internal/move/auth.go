package move

import (
	"bytes"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"time"
)

const (
	protoVersion = 1
	proofLabel   = "foreman-move/1"
	nonceSize    = 32
	tokenSize    = 32
)

// handshakeTimeout bounds the handshake and manifest on the receiving
// side, and the handshake on the sending side.
var handshakeTimeout = 10 * time.Second

// errServerUnverified means the receiver couldn't prove it holds the
// token. The sender doesn't retry after it.
var errServerUnverified = errors.New("the destination couldn't prove it holds the move's token")

type helloMsg struct {
	Version int    `json:"version"`
	MoveID  string `json:"move_id"`
	Nonce   []byte `json:"nonce"`
}

// proof is HMAC-SHA256(token, label | move_id | client nonce | server
// nonce | role), every field preceded by its length as a big-endian u32
// so no two inputs read the same.
func proof(token []byte, moveID string, clientNonce, serverNonce []byte, role string) []byte {
	m := hmac.New(sha256.New, token)
	for _, field := range [][]byte{[]byte(proofLabel), []byte(moveID), clientNonce, serverNonce, []byte(role)} {
		var n [4]byte
		binary.BigEndian.PutUint32(n[:], uint32(len(field)))
		m.Write(n[:])
		m.Write(field)
	}
	return m.Sum(nil)
}

// clientHandshake proves the token to the receiver and checks it can
// prove it back.
func clientHandshake(fc *frameConn, moveID string, token []byte) error {
	fc.conn.SetDeadline(time.Now().Add(handshakeTimeout))
	defer fc.conn.SetDeadline(time.Time{})

	clientNonce := make([]byte, nonceSize)
	rand.Read(clientNonce)
	hello, err := json.Marshal(helloMsg{Version: protoVersion, MoveID: moveID, Nonce: clientNonce})
	if err != nil {
		return err
	}
	if err := fc.send(tHello, hello); err != nil {
		return err
	}
	t, p, err := fc.read(preAuthMaxFrame)
	if err != nil {
		return fmt.Errorf("the destination hung up before challenging (it may not expect this move yet): %w", err)
	}
	if t != tChallenge || len(p) != nonceSize {
		return fmt.Errorf("the destination answered hello with a %d byte frame of type %#x", len(p), t)
	}
	serverNonce := bytes.Clone(p)
	if err := fc.send(tProof, proof(token, moveID, clientNonce, serverNonce, "client")); err != nil {
		return err
	}
	t, p, err = fc.read(preAuthMaxFrame)
	if err != nil {
		return fmt.Errorf("the destination hung up after the proof (wrong token?): %w", err)
	}
	if t != tServerProof || !hmac.Equal(p, proof(token, moveID, clientNonce, serverNonce, "server")) {
		return errServerUnverified
	}
	return nil
}

// readHello reads and checks the sender's first frame.
func readHello(fc *frameConn) (helloMsg, error) {
	t, p, err := fc.read(preAuthMaxFrame)
	if err != nil {
		return helloMsg{}, err
	}
	if t != tHello {
		return helloMsg{}, fmt.Errorf("expected hello, got frame type %#x", t)
	}
	var h helloMsg
	if err := strictJSON(p, &h); err != nil {
		return helloMsg{}, fmt.Errorf("hello: %w", err)
	}
	if h.Version != protoVersion {
		return helloMsg{}, fmt.Errorf("protocol version %d, want %d", h.Version, protoVersion)
	}
	if len(h.Nonce) != nonceSize {
		return helloMsg{}, fmt.Errorf("a %d byte nonce, want %d", len(h.Nonce), nonceSize)
	}
	if h.MoveID == "" {
		return helloMsg{}, errors.New("hello without a move_id")
	}
	return h, nil
}
