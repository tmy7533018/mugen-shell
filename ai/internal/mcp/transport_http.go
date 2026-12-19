package mcp

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

const sseDrainWait = 500 * time.Millisecond

// Streamable HTTP; a single POSTing worker keeps initialize → initialized → tools/list ordered.
type httpTransport struct {
	name   string
	url    string
	client *http.Client

	ctx    context.Context
	cancel context.CancelFunc

	mu      sync.Mutex
	session string // Mcp-Session-Id, when the server issues one
	failErr error

	outbound chan outMsg
	// The server may hold the stream the main worker is reading until it gets a reply.
	replies   chan outMsg
	queue     chan []byte
	done      chan struct{}
	broken    chan struct{}
	closeOnce sync.Once
	breakOnce sync.Once
}

func newHTTPTransport(name, rawURL string) (*httpTransport, error) {
	u, err := url.Parse(rawURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
		return nil, errors.New("invalid MCP server url (need http:// or https://)")
	}
	ctx, cancel := context.WithCancel(context.Background())
	t := &httpTransport{
		name:   name,
		url:    rawURL,
		ctx:    ctx,
		cancel: cancel,
		// Bounds a single hung POST; close() cancels ctx to abort an in-flight SSE read.
		client:   &http.Client{Timeout: 5 * time.Minute, CheckRedirect: stayOnOrigin},
		outbound: make(chan outMsg, 32),
		replies:  make(chan outMsg, 32),
		queue:    make(chan []byte, 32),
		done:     make(chan struct{}),
		broken:   make(chan struct{}),
	}
	go t.postLoop(t.outbound)
	go t.postLoop(t.replies)
	return t, nil
}

// Go only strips its own list of sensitive headers across hosts, and Mcp-Session-Id is not on it.
func stayOnOrigin(req *http.Request, via []*http.Request) error {
	first := via[0].URL
	if req.URL.Scheme != first.Scheme || req.URL.Host != first.Host {
		return http.ErrUseLastResponse
	}
	if len(via) >= 10 {
		return errors.New("stopped after 10 redirects")
	}
	return nil
}

// rejectedError is a transport failure where the server answered one request without running it.
type rejectedError struct {
	id   json.RawMessage
	text string
}

func (e rejectedError) Error() string { return e.text }

type outMsg struct {
	ctx  context.Context
	data []byte
}

// send enqueues a message for a worker; it never blocks on the network.
func (t *httpTransport) send(ctx context.Context, data []byte) error {
	msg := outMsg{ctx, append([]byte(nil), data...)}
	worker := t.outbound
	if isReplyFrame(data) {
		worker = t.replies
	}
	select {
	case worker <- msg:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-t.done:
		return errors.New("transport closed")
	}
}

func isReplyFrame(data []byte) bool {
	var probe struct {
		Method string `json:"method"`
	}
	return json.Unmarshal(data, &probe) == nil && probe.Method == ""
}

func (t *httpTransport) postLoop(work <-chan outMsg) {
	for {
		select {
		case msg := <-work:
			// The caller already gave up; posting now would only be a stale side effect.
			if msg.ctx.Err() != nil {
				continue
			}
			t.post(msg.ctx, msg.data)
		case <-t.done:
			return
		}
	}
}

func (t *httpTransport) post(callCtx context.Context, data []byte) {
	// t.ctx bounds the request too, so close() still aborts it once callCtx outlives the transport.
	reqCtx, cancel := context.WithCancel(callCtx)
	defer cancel()
	stop := context.AfterFunc(t.ctx, cancel)
	defer stop()

	var probe struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
	}
	_ = json.Unmarshal(data, &probe)
	// A reply to a server request carries the server's id, which can equal a pending call's.
	isReply := probe.Method == ""
	if isReply {
		probe.ID = nil
	}
	hasID := len(probe.ID) > 0 && string(probe.ID) != "null"

	req, err := http.NewRequestWithContext(reqCtx, http.MethodPost, t.url, bytes.NewReader(data))
	if err != nil {
		t.deliverError(probe.ID, hasID, withoutURL(err).Error())
		return
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	t.mu.Lock()
	sentSession := t.session
	t.mu.Unlock()
	if sentSession != "" {
		req.Header.Set("Mcp-Session-Id", sentSession)
	}

	resp, err := t.client.Do(req)
	if err != nil {
		// A caller-side timeout, not a broken connection: aborting the request must not force a redial.
		if callCtx.Err() != nil {
			return
		}
		if isReply {
			t.logf("http transport: reply not delivered: %v", withoutURL(err))
			return
		}
		t.fail(fmt.Errorf("http transport: %w", withoutURL(err)))
		return
	}
	defer resp.Body.Close()

	if sid := resp.Header.Get("Mcp-Session-Id"); sid != "" {
		t.mu.Lock()
		t.session = sid
		t.mu.Unlock()
	}

	switch {
	case resp.StatusCode == http.StatusAccepted:
		if hasID {
			t.deliverError(probe.ID, hasID, "http transport: server answered 202 without a response to this request")
		}
		return
	case resp.StatusCode >= 400:
		body, _ := io.ReadAll(io.LimitReader(resp.Body, errorBodyWindow))
		redacted := t.redactURL(strings.TrimSpace(string(body)))
		text := fmt.Sprintf("http transport: server returned status %d: %s", resp.StatusCode, truncateRunes(redacted, errorBodyMax))
		// A rejected session cannot be re-initialized in place; python-sdk < 1.26 and the TS SDK's example server answer one with 400, not the spec's 404.
		staleSession := resp.StatusCode == http.StatusBadRequest && sentSession != "" && !rejectsOnlyThisMessage(body)
		// The next call meets a real session loss itself; a server that only mishandles replies must not cost a redial per ping.
		if !isReply && (resp.StatusCode == http.StatusNotFound || resp.StatusCode == http.StatusUnauthorized || staleSession) {
			t.fail(rejectedError{id: probe.ID, text: text})
			return
		}
		t.deliverError(probe.ID, hasID, text)
		return
	case resp.StatusCode >= 300:
		t.deliverError(probe.ID, hasID, fmt.Sprintf("http transport: server returned status %d: not following a redirect to another origin", resp.StatusCode))
		return
	}
	// Nothing is owed back for a reply, and reading a stream the server holds open would stall the worker.
	if isReply {
		return
	}

	if strings.HasPrefix(resp.Header.Get("Content-Type"), "text/event-stream") {
		t.pumpSSE(resp.Body, probe.ID, hasID)
		// Reading on to the server's end of stream keeps an HTTP/1.1 connection reusable.
		drain := time.AfterFunc(sseDrainWait, cancel)
		_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 64<<10))
		drain.Stop()
		return
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, recvCap+1))
	if err != nil {
		t.deliverError(probe.ID, hasID, fmt.Sprintf("http transport: reading response: %v", err))
		return
	}
	if int64(len(body)) > recvCap {
		t.deliverError(probe.ID, hasID, fmt.Sprintf("http transport: response exceeds %d bytes", recvCap))
		return
	}
	b := bytes.TrimSpace(body)
	if len(b) > 0 {
		t.deliver(b)
	}
	if hasID && !isResponseTo(b, probe.ID) {
		t.deliverError(probe.ID, hasID, fmt.Sprintf("http transport: server answered %d without a response to this request", resp.StatusCode))
	}
}

const (
	jsonrpcParseError    = -32700
	jsonrpcInvalidParams = -32602
)

// No SDK answers a lost session with either code; both name a fault in the message itself.
func rejectsOnlyThisMessage(body []byte) bool {
	var reply struct {
		Error *struct {
			Code int `json:"code"`
		} `json:"error"`
	}
	if json.Unmarshal(body, &reply) != nil || reply.Error == nil {
		return false
	}
	return reply.Error.Code == jsonrpcParseError || reply.Error.Code == jsonrpcInvalidParams
}

// Redaction runs over the larger window so a secret straddling the final cut is still matched whole.
const (
	errorBodyWindow = 16 << 10
	errorBodyMax    = 4096
)

func truncateRunes(s string, max int) string {
	if len(s) <= max {
		return s
	}
	cut := max
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

// net/http's *url.Error prints the full URL, and a hosted server's secret often rides in its path or query.
func withoutURL(err error) error {
	var ue *url.Error
	if errors.As(err, &ue) {
		return fmt.Errorf("%s: %w", ue.Op, ue.Err)
	}
	return err
}

// Error pages often echo the request path (Express: "Cannot POST /s/<secret>/mcp").
func (t *httpTransport) redactURL(s string) string {
	u, err := url.Parse(t.url)
	if err != nil {
		return s
	}
	s = strings.ReplaceAll(s, "\\/", "/")
	for _, part := range secretCandidates(u) {
		s = strings.ReplaceAll(s, part, "<redacted>")
	}
	return s
}

const minSecretPartLen = 8

// Longest first, so a shorter candidate never leaves fragments of a longer one.
func secretCandidates(u *url.URL) []string {
	seen := map[string]bool{}
	var out []string
	add := func(c string) {
		if c != "" && !seen[c] {
			seen[c] = true
			out = append(out, c)
		}
	}
	for _, whole := range []string{u.RawQuery, u.Query().Encode(), u.EscapedPath(), u.Path} {
		if len(whole) > 1 {
			add(whole)
		}
	}
	for _, seg := range strings.Split(u.Path, "/") {
		if len(seg) >= minSecretPartLen {
			add(seg)
			add(url.PathEscape(seg))
		}
	}
	for _, values := range u.Query() {
		for _, v := range values {
			if len(v) >= minSecretPartLen {
				add(v)
				add(url.QueryEscape(v))
			}
		}
	}
	sort.SliceStable(out, func(i, j int) bool { return len(out[i]) > len(out[j]) })
	return out
}

// A scanner error surfaces as a JSON-RPC error rather than a truncated fragment.
func (t *httpTransport) pumpSSE(r io.Reader, id json.RawMessage, hasID bool) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 64*1024), maxMessageBytes)
	var data []byte
	for sc.Scan() {
		line := sc.Text()
		if line == "" {
			if len(data) == 0 {
				continue
			}
			t.deliver(data)
			// The spec only says a server SHOULD close the stream after the response; one that doesn't would stall the worker.
			if hasID && isResponseTo(data, id) {
				return
			}
			data = nil
			continue
		}
		if v, ok := strings.CutPrefix(line, "data:"); ok {
			v = strings.TrimPrefix(v, " ")
			if len(data) > 0 {
				data = append(data, '\n')
			}
			if int64(len(data)+len(v)) > recvCap {
				t.deliverError(id, hasID, fmt.Sprintf("http transport: SSE event exceeds %d bytes", recvCap))
				return
			}
			data = append(data, v...)
		}
	}
	if err := sc.Err(); err != nil {
		t.deliverError(id, hasID, fmt.Sprintf("http transport: SSE stream error: %v", err))
		return
	}
	if len(data) > 0 {
		t.deliver(data)
	}
	if hasID && !isResponseTo(data, id) {
		t.deliverError(id, hasID, "http transport: SSE stream ended without a response to this request")
	}
}

// A server request on the stream carries its own id space, so a matching number alone is not the reply.
func isResponseTo(frame, id json.RawMessage) bool {
	var probe struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
	}
	return json.Unmarshal(frame, &probe) == nil && probe.Method == "" && bytes.Equal(probe.ID, id)
}

func (t *httpTransport) deliver(msg []byte) {
	select {
	case t.queue <- append([]byte(nil), msg...):
	case <-t.done:
	}
}

// Without a synthesized error, a failed POST leaves the caller hanging until its context expires.
func (t *httpTransport) deliverError(id json.RawMessage, hasID bool, text string) {
	if !hasID {
		t.logf("%s", text)
		return
	}
	out, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"error":   map[string]any{"code": -32000, "message": text},
	})
	if err != nil {
		return
	}
	t.deliver(out)
}

func (t *httpTransport) logf(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "mcp[%s]: "+format+"\n", append([]any{t.name}, args...)...)
}

// Only a dropped connection makes Closed() report the break that Manager.Call re-dials on.
func (t *httpTransport) fail(err error) {
	t.breakOnce.Do(func() {
		t.mu.Lock()
		t.failErr = err
		t.mu.Unlock()
		close(t.broken)
	})
}

func (t *httpTransport) recv() ([]byte, error) {
	select {
	case msg := <-t.queue:
		return msg, nil
	case <-t.broken:
		t.mu.Lock()
		defer t.mu.Unlock()
		return nil, t.failErr
	case <-t.done:
		return nil, io.EOF
	}
}

func (t *httpTransport) close() error {
	t.closeOnce.Do(func() {
		close(t.done)
		t.cancel() // abort any in-flight POST / open SSE read
	})
	return nil
}
