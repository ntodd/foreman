package move

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"
)

// Modes of a move.
const (
	ModeCold      = "cold"
	ModeSuspended = "suspended"
	ModeLive      = "live"
)

// Phases a progress event can name.
const (
	phaseDisks      = "disks"
	phaseDisksAgain = "disks-again"
	phaseMemory     = "memory"
	phaseFinalSync  = "final-sync"
)

const (
	maxFiles          = 1024
	maxMoveIDLen      = 128
	defaultDowntimeMS = 300
)

// FileSpec is one file of a move, named relative to the VM directory.
// Base, when set, is a file the receiver already has that the file
// started out as a copy of (the pristine guest image for root.raw).
type FileSpec struct {
	Name string `json:"name"`
	Base string `json:"base,omitempty"`
}

// LiveSpec is what a live move needs to drive Cloud Hypervisor. The
// sender uses all three fields; the receiver only MigrateSocket.
type LiveSpec struct {
	APISocket     string `json:"api_socket,omitempty"`
	MigrateSocket string `json:"migrate_socket"`
	DowntimeMS    int64  `json:"downtime_ms,omitempty"`
}

// Expectation is a move the receiver has been told to accept.
type Expectation struct {
	MoveID string     `json:"move_id"`
	Token  string     `json:"token"`
	Dir    string     `json:"dir"`
	Files  []FileSpec `json:"files"`
	Mode   string     `json:"mode"`
	Live   *LiveSpec  `json:"live,omitempty"`
}

// SendConfig is the one line send reads.
type SendConfig struct {
	Connect string     `json:"connect"`
	MoveID  string     `json:"move_id"`
	Token   string     `json:"token"`
	Dir     string     `json:"dir"`
	Files   []FileSpec `json:"files"`
	Mode    string     `json:"mode"`
	Live    *LiveSpec  `json:"live,omitempty"`
}

func (e Expectation) validate() ([]byte, error) {
	token, err := validateMove(e.MoveID, e.Token, e.Dir, e.Files, e.Mode)
	if err != nil {
		return nil, err
	}
	if e.Mode == ModeLive {
		if e.Live == nil || !isAbsClean(e.Live.MigrateSocket) {
			return nil, errors.New("a live move needs live.migrate_socket, an absolute path")
		}
	} else if e.Live != nil {
		return nil, fmt.Errorf("live settings on a %s move", e.Mode)
	}
	return token, nil
}

func (c SendConfig) validate() ([]byte, error) {
	token, err := validateMove(c.MoveID, c.Token, c.Dir, c.Files, c.Mode)
	if err != nil {
		return nil, err
	}
	if _, _, err := net.SplitHostPort(c.Connect); err != nil {
		return nil, fmt.Errorf("connect: %w", err)
	}
	if c.Mode == ModeLive {
		if c.Live == nil || !isAbsClean(c.Live.APISocket) || !isAbsClean(c.Live.MigrateSocket) {
			return nil, errors.New("a live move needs live.api_socket and live.migrate_socket, absolute paths")
		}
		if c.Live.DowntimeMS < 0 {
			return nil, errors.New("live.downtime_ms is negative")
		}
	} else if c.Live != nil {
		return nil, fmt.Errorf("live settings on a %s move", c.Mode)
	}
	return token, nil
}

func validateMove(moveID, token, dir string, files []FileSpec, mode string) ([]byte, error) {
	if moveID == "" || len(moveID) > maxMoveIDLen || strings.IndexFunc(moveID, func(r rune) bool { return !unicode.IsPrint(r) || r == ' ' }) >= 0 {
		return nil, fmt.Errorf("move_id %q isn't a usable id", moveID)
	}
	key, err := base64.StdEncoding.DecodeString(token)
	if err != nil || len(key) != tokenSize {
		return nil, fmt.Errorf("the token must be %d bytes in base64", tokenSize)
	}
	if !isAbsClean(dir) {
		return nil, fmt.Errorf("dir %q isn't a clean absolute path", dir)
	}
	switch mode {
	case ModeCold, ModeSuspended, ModeLive:
	default:
		return nil, fmt.Errorf("mode %q isn't cold, suspended or live", mode)
	}
	if len(files) == 0 || len(files) > maxFiles {
		return nil, fmt.Errorf("%d files; a move has 1 to %d", len(files), maxFiles)
	}
	seen := map[string]bool{}
	for _, f := range files {
		if err := checkName(f.Name); err != nil {
			return nil, err
		}
		if seen[f.Name] {
			return nil, fmt.Errorf("%s is listed twice", f.Name)
		}
		seen[f.Name] = true
		if f.Base != "" && !isAbsClean(f.Base) {
			return nil, fmt.Errorf("the base of %s, %q, isn't a clean absolute path", f.Name, f.Base)
		}
	}
	return key, nil
}

func isAbsClean(p string) bool { return filepath.IsAbs(p) && filepath.Clean(p) == p }

// strictJSON decodes one JSON value, refusing unknown fields and
// anything after it.
func strictJSON(data []byte, v any) error {
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if err := d.Decode(v); err != nil {
		return err
	}
	if _, err := d.Token(); err != io.EOF {
		return errors.New("trailing data after the JSON object")
	}
	return nil
}

// Event is one line on stdout.
type Event struct {
	Event    string          `json:"event"`
	MoveID   string          `json:"move_id,omitempty"`
	Address  string          `json:"address,omitempty"`
	Phase    string          `json:"phase,omitempty"`
	Bytes    *int64          `json:"bytes,omitempty"`
	Reason   string          `json:"reason,omitempty"`
	Handover *bool           `json:"handover,omitempty"`
	JSON     json.RawMessage `json:"json,omitempty"`
	// On a live move's "sent": how long the VM was paused at the switch
	// (from State to the answer to Complete) and the final disk sync in it.
	PauseMS     *int64 `json:"pause_ms,omitempty"`
	FinalSyncMS *int64 `json:"final_sync_ms,omitempty"`
}

func failedEvent(moveID, reason string, handover *bool) Event {
	return Event{Event: "failed", MoveID: moveID, Reason: reason, Handover: handover}
}

// eventWriter writes events as lines, one at a time.
type eventWriter struct {
	mu sync.Mutex
	w  io.Writer
}

func (e *eventWriter) emit(ev Event) {
	b, err := json.Marshal(ev)
	if err != nil {
		b, _ = json.Marshal(Event{Event: "error", MoveID: ev.MoveID, Reason: "unencodable event: " + err.Error()})
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.w.Write(append(b, '\n'))
}

// progressInterval is the least time between two progress events of one
// move.
const progressInterval = 500 * time.Millisecond

// progress counts the bytes of the current phase and reports them now and
// then. One goroutine uses it.
type progress struct {
	emit   func(Event)
	moveID string
	phase  string
	bytes  int64
	last   time.Time
}

func (p *progress) start(phase string) {
	p.phase = phase
	p.bytes = 0
}

func (p *progress) add(n int64) {
	p.bytes += n
	if now := time.Now(); now.Sub(p.last) >= progressInterval {
		p.last = now
		b := p.bytes
		p.emit(Event{Event: "progress", MoveID: p.moveID, Phase: p.phase, Bytes: &b})
	}
}
