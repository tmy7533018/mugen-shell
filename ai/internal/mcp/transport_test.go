package mcp

import (
	"context"
	"io"
	"os"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestStdioTransportRecvCapsUnterminatedLine(t *testing.T) {
	old := recvCap
	recvCap = 200
	defer func() { recvCap = old }()

	tr, err := newStdioTransport("test", "sh", []string{"-c", "head -c 100000 /dev/zero | tr '\\0' A"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()

	_, err = tr.recv()
	if err == nil {
		t.Fatal("expected recv to error on an over-cap message")
	}
	if !strings.Contains(err.Error(), "exceeds") {
		t.Errorf("unexpected error: %v", err)
	}
}

func TestStdioTransportRecvReassemblesALineLongerThanTheReadBuffer(t *testing.T) {
	tr, err := newStdioTransport("test", "sh", []string{"-c", "head -c 200000 /dev/zero | tr '\\0' A; echo; sleep 5"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()

	msg, err := tr.recv()
	if err != nil {
		t.Fatal(err)
	}
	if len(msg) != 200001 {
		t.Fatalf("recv returned %d bytes, want the whole 200001-byte line", len(msg))
	}
}

func TestClientStopsStdioServerWhoseMessageExceedsTheCap(t *testing.T) {
	old := recvCap
	recvCap = 200
	defer func() { recvCap = old }()

	tr, err := newStdioTransport("test", "sh", []string{"-c", "head -c 100000 /dev/zero | tr '\\0' A; sleep 30"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	pid := tr.cmd.Process.Pid
	c := newClient("test", tr, false)
	defer c.Close()

	deadline := time.Now().Add(5 * time.Second)
	for !c.Closed() || syscall.Kill(pid, 0) == nil {
		if time.Now().After(deadline) {
			t.Fatalf("server still running after its message exceeded the cap (client closed: %v)", c.Closed())
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestStdioTransportCloseIsIdempotent(t *testing.T) {
	tr, err := newStdioTransport("test", "sleep", []string{"30"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	first := tr.close()
	if second := tr.close(); second != first {
		t.Errorf("second close returned %v, want the first close's %v", second, first)
	}
}

func TestPrefixWriterBoundsUnterminatedLine(t *testing.T) {
	realStderr := os.Stderr
	r, w, _ := os.Pipe()
	os.Stderr = w
	defer func() { os.Stderr = realStderr; w.Close() }()
	go io.Copy(io.Discard, r)

	pw := &prefixWriter{prefix: "test: "}
	chunk := strings.Repeat("A", 8<<10)
	for i := 0; i < 20; i++ {
		pw.Write([]byte(chunk))
	}
	if len(pw.buf) > maxPrefixBufBytes {
		t.Errorf("prefixWriter buffer grew to %d bytes, want <= %d", len(pw.buf), maxPrefixBufBytes)
	}
}

func TestClientCallGivesUpOnAStdioServerThatStopsReading(t *testing.T) {
	tr, err := newStdioTransport("test", "sleep", []string{"30"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	c := newClient("test", tr, false)
	defer c.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		_, err := c.call(ctx, "tools/call", map[string]any{"blob": strings.Repeat("A", 1<<20)})
		done <- err
	}()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("call to a server that never reads succeeded")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("call blocked past its context on a full stdin pipe")
	}

	deadline := time.Now().Add(5 * time.Second)
	for !c.Closed() {
		if time.Now().After(deadline) {
			t.Fatal("client not closed after a torn write, so Manager.Call would never re-dial")
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestStdioSendWithoutADeadlineGivesUpOnAStalledServer(t *testing.T) {
	old := sendTimeoutWithoutDeadline
	sendTimeoutWithoutDeadline = 300 * time.Millisecond
	defer func() { sendTimeoutWithoutDeadline = old }()

	tr, err := newStdioTransport("test", "sleep", []string{"30"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()

	done := make(chan error, 1)
	go func() { done <- tr.send(context.Background(), []byte(strings.Repeat("A", 1<<20))) }()
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("send to a server that never reads succeeded")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("deadline-less send blocked on a full stdin pipe")
	}
}

func TestStdioSendWithAnExpiredContextLeavesTheServerUp(t *testing.T) {
	tr, err := newStdioTransport("test", "sleep", []string{"30"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := tr.send(ctx, []byte("{}")); err == nil {
		t.Fatal("send with a cancelled context succeeded")
	}
	if err := tr.send(context.Background(), []byte("{}")); err != nil {
		t.Fatalf("transport torn down by a caller that gave up before writing: %v", err)
	}
}

func TestStdioSendThatTimesOutBeforeWritingLeavesTheServerUp(t *testing.T) {
	tr, err := newStdioTransport("test", "sh", []string{"-c", "exec cat > /dev/null"}, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()
	proc := tr.cmd.Process
	if err := proc.Signal(syscall.SIGSTOP); err != nil {
		t.Fatal(err)
	}
	pipe := tr.stdin.(interface{ SetWriteDeadline(time.Time) error })
	_ = pipe.SetWriteDeadline(time.Now().Add(100 * time.Millisecond))
	_, _ = tr.stdin.Write(make([]byte, 1<<20))
	_ = pipe.SetWriteDeadline(time.Time{})

	ctx, cancel := context.WithTimeout(context.Background(), 200*time.Millisecond)
	defer cancel()
	if err := tr.send(ctx, []byte("{}")); err == nil {
		t.Fatal("send into a full pipe succeeded")
	}
	if err := proc.Signal(syscall.SIGCONT); err != nil {
		t.Fatalf("server killed by a send that wrote nothing: %v", err)
	}
	if err := tr.send(context.Background(), []byte("{}")); err != nil {
		t.Fatalf("send after the server drained again: %v", err)
	}
}
