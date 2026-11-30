package move

import (
	"bufio"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"time"
)

// Frame types; see the package documentation.
const (
	tHello       byte = 0x01
	tChallenge   byte = 0x02
	tProof       byte = 0x03
	tServerProof byte = 0x04
	tManifest    byte = 0x05
	tReady       byte = 0x06

	tPassBegin byte = 0x10
	tData      byte = 0x11
	tZero      byte = 0x12
	tFileEnd   byte = 0x13
	tPassEnd   byte = 0x14
	tPassOK    byte = 0x15
	tDone      byte = 0x16
	tAck       byte = 0x17

	tMig     byte = 0x20
	tMigResp byte = 0x21

	tError byte = 0x7f
)

const (
	frameHeaderSize = 5
	// maxFrame bounds every frame. DATA carries at most one block.
	maxFrame = 8 << 20
	// preAuthMaxFrame bounds frames before the peer has proven the token.
	preAuthMaxFrame = 4 << 10
	// maxReason bounds the reason in an ERROR frame.
	maxReason = 4 << 10
)

// frameConn reads and writes frames on a connection. Writes are buffered
// until flush. It isn't safe for concurrent reads or concurrent writes,
// but one reader and one writer may run at once.
type frameConn struct {
	conn net.Conn
	r    *bufio.Reader
	w    *bufio.Writer
	buf  []byte
}

func newFrameConn(conn net.Conn) *frameConn {
	return &frameConn{
		conn: conn,
		r:    bufio.NewReaderSize(conn, 256<<10),
		w:    bufio.NewWriterSize(conn, 256<<10),
	}
}

// write buffers one frame made of parts.
func (f *frameConn) write(t byte, parts ...[]byte) error {
	n := 0
	for _, p := range parts {
		n += len(p)
	}
	if n > maxFrame {
		return fmt.Errorf("a %d byte frame is over the %d byte limit", n, maxFrame)
	}
	var hdr [frameHeaderSize]byte
	hdr[0] = t
	binary.BigEndian.PutUint32(hdr[1:], uint32(n))
	if _, err := f.w.Write(hdr[:]); err != nil {
		return err
	}
	for _, p := range parts {
		if _, err := f.w.Write(p); err != nil {
			return err
		}
	}
	return nil
}

func (f *frameConn) flush() error { return f.w.Flush() }

// send writes one frame and flushes it.
func (f *frameConn) send(t byte, parts ...[]byte) error {
	if err := f.write(t, parts...); err != nil {
		return err
	}
	return f.flush()
}

// read returns the next frame, refusing one over limit bytes. The payload
// is only valid until the next read.
func (f *frameConn) read(limit int) (byte, []byte, error) {
	var hdr [frameHeaderSize]byte
	if _, err := io.ReadFull(f.r, hdr[:]); err != nil {
		return 0, nil, err
	}
	n := binary.BigEndian.Uint32(hdr[1:])
	if int64(n) > int64(limit) {
		return 0, nil, fmt.Errorf("a %d byte frame (type %#x) is over the %d byte limit", n, hdr[0], limit)
	}
	if cap(f.buf) < int(n) {
		f.buf = make([]byte, max(int(n), 64<<10))
	}
	p := f.buf[:n]
	if _, err := io.ReadFull(f.r, p); err != nil {
		if errors.Is(err, io.EOF) {
			err = io.ErrUnexpectedEOF
		}
		return 0, nil, err
	}
	return hdr[0], p, nil
}

// sendError tells the peer why this end is giving up, without waiting
// long for it to listen.
func (f *frameConn) sendError(reason string) {
	if len(reason) > maxReason {
		reason = reason[:maxReason]
	}
	f.conn.SetWriteDeadline(time.Now().Add(2 * time.Second))
	f.send(tError, []byte(reason))
}

// lingerClose closes after the peer has had a moment to read what was
// sent last. Closing a TCP connection with unread data resets it, and a
// reset can throw away the ERROR frame that explains the close.
func (f *frameConn) lingerClose() {
	if tc, ok := f.conn.(interface{ CloseWrite() error }); ok {
		tc.CloseWrite()
		f.conn.SetReadDeadline(time.Now().Add(time.Second))
		io.Copy(io.Discard, f.conn)
	}
	f.conn.Close()
}

// peerError is a failure the other end reported in an ERROR frame.
type peerError struct {
	who    string
	reason string
}

func (e *peerError) Error() string { return e.who + ": " + e.reason }
