package main

import (
	"bytes"
	"context"
	"strings"
	"testing"
)

func TestRunWantsOneSubcommand(t *testing.T) {
	for _, args := range [][]string{nil, {"receive"}, {"send", "extra"}} {
		var stdout, stderr bytes.Buffer
		if code := run(context.Background(), args, strings.NewReader(""), &stdout, &stderr); code != 2 {
			t.Errorf("run(%q) = %d, want 2", args, code)
		}
		if !strings.Contains(stderr.String(), "Usage") {
			t.Errorf("run(%q) didn't print usage: %q", args, stderr.String())
		}
	}
}

func TestRunFailsSendWithoutConfiguration(t *testing.T) {
	var stdout, stderr bytes.Buffer
	if code := run(context.Background(), []string{"send"}, strings.NewReader("{}\n"), &stdout, &stderr); code != 1 {
		t.Errorf("send with an empty configuration exited %d, want 1", code)
	}
	if !strings.Contains(stdout.String(), `"event":"failed"`) {
		t.Errorf("stdout = %q, want a failed event", stdout.String())
	}
}
