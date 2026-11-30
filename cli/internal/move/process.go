package move

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
)

// errStdinClosed is why a send stops when its agent goes away.
var errStdinClosed = errors.New("stdin closed")

const maxLine = 4 << 20

// readLines sends each non-blank line of r, and closes at the end of r.
func readLines(r io.Reader, logf func(string, ...any)) <-chan []byte {
	lines := make(chan []byte)
	go func() {
		defer close(lines)
		sc := bufio.NewScanner(r)
		sc.Buffer(make([]byte, 64<<10), maxLine)
		for sc.Scan() {
			if line := bytes.TrimSpace(sc.Bytes()); len(line) > 0 {
				lines <- bytes.Clone(line)
			}
		}
		if err := sc.Err(); err != nil {
			logf("stdin: %v", err)
		}
	}()
	return lines
}

func firstLine(ctx context.Context, lines <-chan []byte) ([]byte, error) {
	select {
	case line, ok := <-lines:
		if !ok {
			return nil, errors.New("stdin closed before the first line")
		}
		return line, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Serve is `foreman-move serve`: it receives moves until stdin closes or
// ctx ends.
func Serve(ctx context.Context, stdin io.Reader, stdout, stderr io.Writer) error {
	out := &eventWriter{w: stdout}
	logger := log.New(stderr, "foreman-move serve: ", log.LstdFlags|log.Lmicroseconds)
	lines := readLines(stdin, logger.Printf)

	first, err := firstLine(ctx, lines)
	if err != nil {
		out.emit(Event{Event: "failed", Reason: err.Error()})
		return err
	}
	var cfg struct {
		Listen string `json:"listen"`
	}
	if err := strictJSON(first, &cfg); err != nil || cfg.Listen == "" {
		err = fmt.Errorf("the first line must be {\"listen\": \"host:port\"} (%v)", err)
		out.emit(Event{Event: "failed", Reason: err.Error()})
		return err
	}
	ln, err := net.Listen("tcp", cfg.Listen)
	if err != nil {
		out.emit(Event{Event: "failed", Reason: err.Error()})
		return err
	}
	logger.Printf("listening on %s", ln.Addr())
	out.emit(Event{Event: "listening", Address: ln.Addr().String()})

	srv := NewServer(out.emit, logger.Printf)
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	served := make(chan error, 1)
	go func() { served <- srv.Serve(ctx, ln) }()

loop:
	for {
		select {
		case <-ctx.Done():
			break loop
		case err = <-served:
			served = nil
			break loop
		case line, ok := <-lines:
			if !ok {
				break loop
			}
			srv.command(line)
		}
	}
	cancel()
	if served != nil {
		<-served
	}
	srv.Wait()
	return err
}

// Send is `foreman-move send`: it makes the one move its first line of
// stdin describes. It returns nil only after "sent".
func Send(ctx context.Context, stdin io.Reader, stdout, stderr io.Writer) error {
	out := &eventWriter{w: stdout}
	logger := log.New(stderr, "foreman-move send: ", log.LstdFlags|log.Lmicroseconds)
	lines := readLines(stdin, logger.Printf)
	notHandedOver := false

	first, err := firstLine(ctx, lines)
	if err != nil {
		out.emit(failedEvent("", err.Error(), &notHandedOver))
		return err
	}
	var cfg SendConfig
	if err := strictJSON(first, &cfg); err != nil {
		err = fmt.Errorf("can't read the configuration: %w", err)
		out.emit(failedEvent(cfg.MoveID, err.Error(), &notHandedOver))
		return err
	}
	s, err := newSender(cfg, out.emit, logger.Printf)
	if err != nil {
		out.emit(failedEvent(cfg.MoveID, err.Error(), &notHandedOver))
		return err
	}

	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	go func() {
		for line := range lines {
			var c struct {
				Cancel bool `json:"cancel"`
			}
			if strictJSON(line, &c) == nil && c.Cancel {
				logger.Printf("move %s: cancelled", cfg.MoveID)
				cancel(errCancelled)
				return
			}
			logger.Printf("ignoring %q", line)
		}
		cancel(errStdinClosed)
	}()

	if err := s.run(ctx); err != nil {
		handover := s.handover
		logger.Printf("move %s failed: %v", cfg.MoveID, err)
		out.emit(failedEvent(cfg.MoveID, err.Error(), &handover))
		return err
	}
	sent := Event{Event: "sent", MoveID: cfg.MoveID}
	if cfg.Mode == "live" {
		sent.PauseMS, sent.FinalSyncMS = &s.pauseMS, &s.finalSyncMS
	}
	out.emit(sent)
	return nil
}
