// Package mcp is a minimal Model Context Protocol client, speaking JSON-RPC 2.0 over
// stdio or Streamable HTTP to merge external servers' tools into the LLM's tool set.
package mcp

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"sync"
	"syscall"
	"time"
)

const maxMessageBytes = 32 << 20

// Overridable in tests so an over-cap message doesn't require generating maxMessageBytes of data.
var recvCap int64 = maxMessageBytes

type transport interface {
	// send writes one message; the implementation adds its own framing.
	send(ctx context.Context, data []byte) error
	// recv blocks until the next message, returning io.EOF once the server has exited.
	recv() ([]byte, error)
	// close is idempotent: the read loop and the owner may both call it.
	close() error
}

// Runs an MCP server as a child; its stderr is prefixed and forwarded so it stays debuggable.
type stdioTransport struct {
	cmd    *exec.Cmd
	stdin  io.WriteCloser
	stdout *bufio.Reader
	mu     sync.Mutex // serialises writes; recv runs on one goroutine only

	closeOnce sync.Once
	closeErr  error
}

// Name-shaped rather than a fixed list, so a provider added later is covered too.
func envWithoutSecrets() []string {
	out := make([]string, 0, 64)
	for _, kv := range os.Environ() {
		name, _, _ := strings.Cut(kv, "=")
		if isSecretName(name) {
			continue
		}
		out = append(out, kv)
	}
	return out
}

func isSecretName(name string) bool {
	up := strings.ToUpper(name)
	for _, s := range []string{"API_KEY", "APIKEY", "TOKEN", "SECRET", "PASSWORD", "CREDENTIAL"} {
		if strings.Contains(up, s) {
			return true
		}
	}
	return false
}

func newStdioTransport(name, command string, args []string, env map[string]string) (*stdioTransport, error) {
	cmd := exec.Command(command, args...)
	// Secret-shaped names, the provider API keys among them, reach a server only through its own env config.
	cmd.Env = envWithoutSecrets()
	for k, v := range env {
		cmd.Env = append(cmd.Env, k+"="+v)
	}
	cmd.Stderr = &prefixWriter{prefix: fmt.Sprintf("mcp[%s]: ", name)}
	// A launcher like "npx -y <pkg>" spawns the real server as a grandchild that inherits
	// our stdout pipe; killing only the direct child leaves it holding the pipe open and
	// Wait blocks forever. Setpgid lets close() signal the whole group, and WaitDelay bounds
	// Wait itself in case a process outside the group still holds a copy of the fd.
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.WaitDelay = 2 * time.Second

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, fmt.Errorf("start %q: %w", command, err)
	}
	return &stdioTransport{
		cmd:    cmd,
		stdin:  stdin,
		stdout: bufio.NewReaderSize(stdout, 64*1024),
	}, nil
}

var sendTimeoutWithoutDeadline = 30 * time.Second

func (t *stdioTransport) send(ctx context.Context, data []byte) error {
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, sendTimeoutWithoutDeadline)
		defer cancel()
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if err := ctx.Err(); err != nil {
		return err
	}
	pipe, _ := t.stdin.(interface{ SetWriteDeadline(time.Time) error })
	expired := make(chan struct{})
	stop := context.AfterFunc(ctx, func() {
		defer close(expired)
		if pipe != nil {
			_ = pipe.SetWriteDeadline(time.Now())
		}
	})
	n, err := t.stdin.Write(append(data, '\n'))
	broken := err != nil && (n > 0 || !errors.Is(err, os.ErrDeadlineExceeded))
	if !stop() {
		<-expired
		if !broken && pipe != nil {
			_ = pipe.SetWriteDeadline(time.Time{})
		}
	}
	if broken {
		_ = t.close()
	}
	return err
}

func (t *stdioTransport) recv() ([]byte, error) {
	var msg []byte
	for {
		chunk, err := t.stdout.ReadSlice('\n')
		msg = append(msg, chunk...)
		if int64(len(msg)) > recvCap {
			return nil, fmt.Errorf("mcp stdio: message exceeds %d bytes", recvCap)
		}
		switch {
		case err == nil:
			return msg, nil
		case errors.Is(err, bufio.ErrBufferFull):
			continue
		case len(msg) == 0:
			return nil, err
		default:
			return msg, nil
		}
	}
}

func (t *stdioTransport) kill() error {
	_ = t.stdin.Close()
	// Closing stdin only asks; SIGKILL to the group (see Setpgid) makes sure, and Wait reaps the stderr goroutine too.
	if t.cmd.Process != nil {
		if pgid, err := syscall.Getpgid(t.cmd.Process.Pid); err == nil {
			_ = syscall.Kill(-pgid, syscall.SIGKILL)
		} else {
			_ = t.cmd.Process.Kill()
		}
	}
	return t.cmd.Wait()
}

func (t *stdioTransport) close() error {
	t.closeOnce.Do(func() { t.closeErr = t.kill() })
	return t.closeErr
}

const maxPrefixBufBytes = 64 << 10

// Tags every complete line so several servers' diagnostics stay readable when interleaved.
type prefixWriter struct {
	prefix string
	buf    []byte
}

func (w *prefixWriter) Write(p []byte) (int, error) {
	w.buf = append(w.buf, p...)
	for {
		i := bytes.IndexByte(w.buf, '\n')
		if i < 0 {
			break
		}
		fmt.Fprintf(os.Stderr, "%s%s\n", w.prefix, w.buf[:i])
		w.buf = w.buf[i+1:]
	}
	if len(w.buf) > maxPrefixBufBytes {
		fmt.Fprintf(os.Stderr, "%s%s …(split)\n", w.prefix, w.buf)
		w.buf = nil
	}
	return len(p), nil
}
