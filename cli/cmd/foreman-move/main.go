// foreman-move moves an environment's VM between boxes. The box agent
// runs it as a child process and talks to it in JSON lines on stdin and
// stdout:
//
//	foreman-move serve   receive moves (one per box, long-lived)
//	foreman-move send    send one move
//
// See internal/move for the interface and the wire protocol.
package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/signal"
	"syscall"

	"github.com/ntodd/foreman/cli/internal/move"
)

const usage = `Usage: foreman-move serve|send

Configuration comes on stdin as JSON lines, never as arguments.
`

func run(ctx context.Context, args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) != 1 {
		io.WriteString(stderr, usage)
		return 2
	}
	var err error
	switch args[0] {
	case "serve":
		err = move.Serve(ctx, stdin, stdout, stderr)
	case "send":
		err = move.Send(ctx, stdin, stdout, stderr)
	default:
		io.WriteString(stderr, usage)
		return 2
	}
	if err != nil {
		fmt.Fprintf(stderr, "foreman-move %s: %v\n", args[0], err)
		return 1
	}
	return 0
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx, os.Args[1:], os.Stdin, os.Stdout, os.Stderr)
	stop()
	os.Exit(code)
}
