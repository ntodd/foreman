package move

// Cloud Hypervisor's live-migration stream, as of v54.1. References are
// to github.com/cloud-hypervisor/cloud-hypervisor at tag v54.1:
//
//   - vm-migration/src/protocol.rs:137-158: Command, a u16. Start=1,
//     Config=2, State=3, Memory=4, Complete=5, Abandon=6 (deprecated, last
//     sent by v52), MemoryFd=7, CompletePaused=8, PageFault=9.
//   - protocol.rs:211-218: Request is repr(C) { command: u16,
//     command_headers: [u8; 6], length: u64 }, 16 bytes, written as its
//     in-memory bytes (zerocopy IntoBytes), so little-endian on x86_64
//     and aarch64. length counts the payload after the request.
//   - protocol.rs:220-241: Start carries the sender's protocol version
//     (u16, currently 0) in command_headers[0..2] and no payload.
//   - protocol.rs:322-337: Response is repr(C) { status: u16, padding:
//     [u8; 6], length: u64 }, also 16 bytes. Status is Invalid=0, Ok=1,
//     Error=2.
//   - protocol.rs:412-415 and 505-515: a Memory payload is a table of
//     MemoryRange { gpa: u64, length: u64 }, and length is the table's
//     size (a multiple of 16). transport.rs:1245-1292 (send_memory_ranges)
//     then writes every range's bytes, in table order, straight after the
//     table, and waits for one Response; receive_memory_ranges
//     (transport.rs:1295-1340) reads them the same way.
//   - transport.rs:1201-1217 and 1219-1235: Config and State payloads are
//     JSON (serde_json) of length bytes, each answered by one Response.
//   - vmm/src/lib.rs:1136-1203 (vm_receive_migration_protocol): the
//     destination answers every request with exactly one Response, Ok
//     with no payload (1184) or Error (1174) before giving up. Only
//     PageFault responses carry a payload (lib.rs:2019), on a separate
//     postcopy connection.
//   - lib.rs:989-1133 (vm_receive_migration_step): the destination's
//     order is Start, then MemoryFd* (local only), Config, Memory*,
//     State, then Complete or CompletePaused.
//   - lib.rs:1691-1959 (send_migration): the source sends Start, Config,
//     Memory while the VM runs, pauses it, sends the last Memory,
//     releases its disk locks (1849-1857), snapshots and sends one more
//     Memory (1885-1901), then State (1903-1904), then Complete (or
//     CompletePaused for a VM that was paused) (1906-1924).
//   - lib.rs:1094 and 1387-1485: the destination builds the VM, and so
//     opens its disks, only on State (vm_receive_state ->
//     Vm::new_from_memory_manager, vm.restore()). vm_receive_config
//     (1261-1382) only creates the memory manager.
//   - transport.rs:661-766: with connections=1, the default, all memory
//     goes over the one connection; the API rejects more than one over a
//     unix socket (openapi SendMigrationData.connections). MemFDs needs
//     SCM_RIGHTS and Postcopy a second (fault) connection
//     (transport.rs:1138-1152), neither of which can cross hosts here, so
//     the relay refuses both.

import (
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

const (
	chHeaderSize = 16

	cmdInvalid        uint16 = 0
	cmdStart          uint16 = 1
	cmdConfig         uint16 = 2
	cmdState          uint16 = 3
	cmdMemory         uint16 = 4
	cmdComplete       uint16 = 5
	cmdAbandon        uint16 = 6
	cmdMemoryFd       uint16 = 7
	cmdCompletePaused uint16 = 8
	cmdPageFault      uint16 = 9

	statusOK    uint16 = 1
	statusError uint16 = 2

	// Caps on what one request may carry. CH sends memory in chunks of
	// at most 64 MiB (transport.rs:688) except the last pass after the
	// snapshot, which is whatever was dirtied; a whole guest is the
	// ceiling there.
	maxConfigPayload = 64 << 20
	maxStatePayload  = 1 << 30
	maxRangeTable    = 16 << 20
	maxMemoryRequest = 1 << 40
	rangeEntrySize   = 16

	// relayChunk is the most the relay moves per read and write.
	relayChunk = 1 << 20
)

func cmdName(c uint16) string {
	switch c {
	case cmdStart:
		return "Start"
	case cmdConfig:
		return "Config"
	case cmdState:
		return "State"
	case cmdMemory:
		return "Memory"
	case cmdComplete:
		return "Complete"
	case cmdAbandon:
		return "Abandon"
	case cmdMemoryFd:
		return "MemoryFd"
	case cmdCompletePaused:
		return "CompletePaused"
	case cmdPageFault:
		return "PageFault"
	}
	return fmt.Sprintf("unknown command %d", c)
}

type chRequest struct {
	raw    [chHeaderSize]byte
	cmd    uint16
	length uint64
}

func (r chRequest) completes() bool { return r.cmd == cmdComplete || r.cmd == cmdCompletePaused }

func parseCHRequest(raw [chHeaderSize]byte) chRequest {
	return chRequest{
		raw:    raw,
		cmd:    binary.LittleEndian.Uint16(raw[0:2]),
		length: binary.LittleEndian.Uint64(raw[8:16]),
	}
}

// checkLength refuses requests whose payload length CH v54.1 wouldn't
// send, before anything of the payload is read.
func (r chRequest) checkLength() error {
	name := cmdName(r.cmd)
	switch r.cmd {
	case cmdStart, cmdComplete, cmdCompletePaused:
		if r.length != 0 {
			return fmt.Errorf("a %s request with a %d byte payload", name, r.length)
		}
	case cmdConfig:
		if r.length == 0 || r.length > maxConfigPayload {
			return fmt.Errorf("a %d byte Config request (the limit is %d)", r.length, maxConfigPayload)
		}
	case cmdState:
		if r.length == 0 || r.length > maxStatePayload {
			return fmt.Errorf("a %d byte State request (the limit is %d)", r.length, maxStatePayload)
		}
	case cmdMemory:
		if r.length == 0 || r.length%rangeEntrySize != 0 || r.length > maxRangeTable {
			return fmt.Errorf("a Memory request with a %d byte range table", r.length)
		}
	case cmdMemoryFd:
		return errors.New("a MemoryFd request: memory file descriptors can't cross hosts")
	case cmdPageFault:
		return errors.New("a PageFault request: postcopy isn't relayed")
	case cmdAbandon:
		return errors.New("an Abandon request, which CH stopped sending after v52")
	default:
		return fmt.Errorf("%s", name)
	}
	return nil
}

// chMachine follows the destination's receive states
// (vm_receive_migration_step, lib.rs:1054-1132).
type chMachine int

const (
	chEstablished chMachine = iota
	chStarted
	chConfigured
	chStateReceived
	chCompleted
)

func (m *chMachine) step(cmd uint16) error {
	switch {
	case *m == chEstablished && cmd == cmdStart:
		*m = chStarted
	case *m == chStarted && cmd == cmdConfig:
		*m = chConfigured
	case *m == chConfigured && cmd == cmdMemory:
	case *m == chConfigured && cmd == cmdState:
		*m = chStateReceived
	case *m == chStateReceived && (cmd == cmdComplete || cmd == cmdCompletePaused):
		*m = chCompleted
	default:
		return fmt.Errorf("a %s request out of order (%s)", cmdName(cmd), m)
	}
	return nil
}

func (m chMachine) String() string {
	return [...]string{"before Start", "after Start", "after Config", "after State", "after Complete"}[m]
}

type chResponse struct {
	raw    [chHeaderSize]byte
	status uint16
}

func (r chResponse) ok() bool { return r.status == statusOK }

// readCHResponse reads one response. Only Ok and Error without a payload
// are valid on the main connection.
func readCHResponse(r io.Reader) (chResponse, error) {
	var resp chResponse
	if _, err := io.ReadFull(r, resp.raw[:]); err != nil {
		return resp, err
	}
	return resp, resp.check()
}

func (r *chResponse) check() error {
	r.status = binary.LittleEndian.Uint16(r.raw[0:2])
	length := binary.LittleEndian.Uint64(r.raw[8:16])
	if r.status != statusOK && r.status != statusError {
		return fmt.Errorf("a response with status %d", r.status)
	}
	if length != 0 {
		return fmt.Errorf("a response with a %d byte payload", length)
	}
	return nil
}

func errorResponse() []byte {
	var r [chHeaderSize]byte
	binary.LittleEndian.PutUint16(r[0:2], statusError)
	return r[:]
}

// checkConfig makes sure a Config payload is a JSON object for a precopy
// migration (VmMigrationConfig, lib.rs:609-618; MigrationMode,
// vmm/src/api/mod.rs:280-297, serialized by name).
func checkConfig(payload []byte) error {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(payload, &obj); err != nil {
		return fmt.Errorf("the Config payload isn't a JSON object: %w", err)
	}
	if raw, ok := obj["memory_mode"]; ok {
		var mode string
		if err := json.Unmarshal(raw, &mode); err != nil || mode != "Precopy" {
			return fmt.Errorf("memory_mode %s: only Precopy can be relayed between hosts", raw)
		}
	}
	return nil
}

// rangeTableBytes adds up the memory a range table announces.
func rangeTableBytes(table []byte) (uint64, error) {
	var total uint64
	for i := 0; i+rangeEntrySize <= len(table); i += rangeEntrySize {
		gpa := binary.LittleEndian.Uint64(table[i : i+8])
		length := binary.LittleEndian.Uint64(table[i+8 : i+16])
		if gpa+length < gpa || length > maxMemoryRequest-total {
			return 0, fmt.Errorf("a Memory request for more than %d bytes of memory", uint64(maxMemoryRequest))
		}
		total += length
	}
	return total, nil
}

// relayHooks let each end of the relay act around a request.
type relayHooks struct {
	// before runs once the request is read and checked (with the
	// payload, for Config and Memory's range table) and before anything
	// of it is passed on.
	before func(req chRequest, payload []byte) error
	// after runs once all of the request has been passed on.
	after func(req chRequest) error
	// memory counts memory bytes as they pass.
	memory func(n int64)
}

// relayRequest reads one request from src, checks it against the
// protocol, and writes it to dst. Memory and State payloads stream
// through in relayChunk pieces; Config is held whole so it can be looked
// at first.
func relayRequest(src io.Reader, dst io.Writer, m *chMachine, h relayHooks) (chRequest, error) {
	var raw [chHeaderSize]byte
	if _, err := io.ReadFull(src, raw[:]); err != nil {
		return chRequest{}, err
	}
	req := parseCHRequest(raw)
	if err := req.checkLength(); err != nil {
		return req, fmt.Errorf("refusing %w", err)
	}
	if err := m.step(req.cmd); err != nil {
		return req, fmt.Errorf("refusing %w", err)
	}
	name := cmdName(req.cmd)

	var payload []byte
	var memory uint64
	switch req.cmd {
	case cmdConfig, cmdMemory:
		payload = make([]byte, req.length)
		if _, err := io.ReadFull(src, payload); err != nil {
			return req, fmt.Errorf("reading the %s request: %w", name, unexpected(err))
		}
		if req.cmd == cmdConfig {
			if err := checkConfig(payload); err != nil {
				return req, err
			}
		} else {
			var err error
			if memory, err = rangeTableBytes(payload); err != nil {
				return req, fmt.Errorf("refusing %w", err)
			}
		}
	}
	if h.before != nil {
		if err := h.before(req, payload); err != nil {
			return req, err
		}
	}
	if _, err := dst.Write(raw[:]); err != nil {
		return req, fmt.Errorf("passing on the %s request: %w", name, err)
	}
	for p := payload; len(p) > 0; {
		n := min(len(p), relayChunk)
		if _, err := dst.Write(p[:n]); err != nil {
			return req, fmt.Errorf("passing on the %s request: %w", name, err)
		}
		p = p[n:]
	}
	var stream uint64
	var count func(int64)
	switch req.cmd {
	case cmdMemory:
		stream, count = memory, h.memory
	case cmdState:
		stream = req.length
	}
	if stream > 0 {
		if err := copyExactly(dst, src, stream, count); err != nil {
			return req, fmt.Errorf("passing on the %s request: %w", name, err)
		}
	}
	if h.after != nil {
		if err := h.after(req); err != nil {
			return req, err
		}
	}
	return req, nil
}

// copyExactly copies n bytes from src to dst.
func copyExactly(dst io.Writer, src io.Reader, n uint64, count func(int64)) error {
	buf := make([]byte, min(n, relayChunk))
	for n > 0 {
		k := min(n, uint64(len(buf)))
		if _, err := io.ReadFull(src, buf[:k]); err != nil {
			return unexpected(err)
		}
		if _, err := dst.Write(buf[:k]); err != nil {
			return err
		}
		n -= k
		if count != nil {
			count(int64(k))
		}
	}
	return nil
}

func unexpected(err error) error {
	if errors.Is(err, io.EOF) {
		return io.ErrUnexpectedEOF
	}
	return err
}

// migWriter puts what's written to it in MIG frames.
type migWriter struct{ fc *frameConn }

func (w migWriter) Write(p []byte) (int, error) {
	total := len(p)
	for len(p) > 0 {
		n := min(len(p), relayChunk)
		if err := w.fc.write(tMig, p[:n]); err != nil {
			return total - len(p), err
		}
		p = p[n:]
	}
	return total, nil
}

// migReader reads the request stream back out of MIG frames. Any other
// frame in the middle of a request is a protocol error.
type migReader struct {
	fc      *frameConn
	pending []byte
}

func (r *migReader) Read(p []byte) (int, error) {
	for len(r.pending) == 0 {
		t, payload, err := r.fc.read(maxFrame)
		if err != nil {
			return 0, unexpected(err)
		}
		switch t {
		case tMig:
			r.pending = payload
		case tError:
			return 0, &peerError{who: "sender", reason: string(payload)}
		default:
			return 0, fmt.Errorf("frame type %#x in the middle of a migration request", t)
		}
	}
	n := copy(p, r.pending)
	r.pending = r.pending[n:]
	return n, nil
}
