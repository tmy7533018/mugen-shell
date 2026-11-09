package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"runtime"
	"strconv"
	"sync"
	"testing"
	"time"
)

// pipeTransport lets a test speak as the server: frames pushed to in reach the client, frames the client sends land in sent.
type pipeTransport struct {
	in        chan []byte
	sent      chan []byte
	done      chan struct{}
	closeOnce sync.Once
}

func newPipeTransport() *pipeTransport {
	return &pipeTransport{in: make(chan []byte, 4), sent: make(chan []byte, 4), done: make(chan struct{})}
}

func (p *pipeTransport) send(_ context.Context, data []byte) error {
	p.sent <- append([]byte(nil), data...)
	return nil
}

func (p *pipeTransport) recv() ([]byte, error) {
	select {
	case b := <-p.in:
		return b, nil
	case <-p.done:
		return nil, io.EOF
	}
}

func (p *pipeTransport) close() error {
	p.closeOnce.Do(func() { close(p.done) })
	return nil
}

type wireReply struct {
	ID     json.RawMessage `json:"id"`
	Method string          `json:"method"`
	Result json.RawMessage `json:"result"`
	Error  *struct {
		Code int `json:"code"`
	} `json:"error"`
}

func nextSent(t *testing.T, p *pipeTransport) wireReply {
	t.Helper()
	select {
	case b := <-p.sent:
		var r wireReply
		if err := json.Unmarshal(b, &r); err != nil {
			t.Fatalf("client sent unparseable frame %s: %v", b, err)
		}
		return r
	case <-time.After(2 * time.Second):
		t.Fatal("client sent nothing")
		return wireReply{}
	}
}

func TestClientAnswersAServerPingWithItsOwnID(t *testing.T) {
	for _, id := range []string{`"123"`, `7`} {
		p := newPipeTransport()
		c := newClient("notes", p, false)
		p.in <- []byte(`{"jsonrpc":"2.0","id":` + id + `,"method":"ping"}`)

		r := nextSent(t, p)
		if string(r.ID) != id || string(r.Result) != `{}` || r.Error != nil || r.Method != "" {
			t.Errorf("ping id %s: reply id=%s result=%s error=%v method=%q, want the same id and an empty result", id, r.ID, r.Result, r.Error, r.Method)
		}
		c.Close()
	}
}

func TestClientTurnsDownAServerRequestItCannotServe(t *testing.T) {
	p := newPipeTransport()
	c := newClient("notes", p, false)
	defer c.Close()
	p.in <- []byte(`{"jsonrpc":"2.0","id":"s1","method":"sampling/createMessage","params":{}}`)

	r := nextSent(t, p)
	if string(r.ID) != `"s1"` || r.Error == nil || r.Error.Code != -32601 {
		t.Errorf("reply id=%s error=%+v, want id \"s1\" with method-not-found", r.ID, r.Error)
	}
}

func TestAServerPingSharingAPendingCallsIDDoesNotAnswerIt(t *testing.T) {
	p := newPipeTransport()
	c := newClient("notes", p, false)
	defer c.Close()

	result := make(chan json.RawMessage, 1)
	go func() {
		raw, _ := c.call(context.Background(), "tools/call", nil)
		result <- raw
	}()
	call := nextSent(t, p)

	p.in <- []byte(`{"jsonrpc":"2.0","id":` + string(call.ID) + `,"method":"ping"}`)
	nextSent(t, p)
	select {
	case raw := <-result:
		t.Fatalf("the server's ping answered the pending call: %s", raw)
	default:
	}

	p.in <- []byte(`{"jsonrpc":"2.0","id":` + string(call.ID) + `,"result":{"ok":true}}`)
	select {
	case raw := <-result:
		if string(raw) != `{"ok":true}` {
			t.Errorf("result = %s", raw)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("the real response never reached the call")
	}
}

func TestARejectedReplyToTheServerVouchesForNoCall(t *testing.T) {
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer ts.Close()
	tr, err := newHTTPTransport("notes", ts.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()

	tr.post(context.Background(), []byte(`{"jsonrpc":"2.0","id":1,"result":{}}`))
	_, err = recvResult(t, tr)
	var rejected rejectedError
	if !errors.As(err, &rejected) {
		t.Fatalf("err = %v, want the transport broken by the 404", err)
	}
	if len(rejected.id) != 0 {
		t.Errorf("the reply's id %s would mark our pending call with that id as refused", rejected.id)
	}
}

// stalledTransport never gets a frame out, like a server that stopped reading what the client writes.
type stalledTransport struct {
	in        chan []byte
	done      chan struct{}
	closeOnce sync.Once
}

func (s *stalledTransport) send(context.Context, []byte) error {
	<-s.done
	return io.ErrClosedPipe
}

func (s *stalledTransport) recv() ([]byte, error) {
	select {
	case b := <-s.in:
		return b, nil
	case <-s.done:
		return nil, io.EOF
	}
}

func (s *stalledTransport) close() error {
	s.closeOnce.Do(func() { close(s.done) })
	return nil
}

func TestAFloodOfServerRequestsDoesNotPileUpUnsentReplies(t *testing.T) {
	tr := &stalledTransport{in: make(chan []byte), done: make(chan struct{})}
	c := newClient("notes", tr, false)
	defer c.Close()
	before := runtime.NumGoroutine()

	for i := 0; i < 1000; i++ {
		select {
		case tr.in <- []byte(`{"jsonrpc":"2.0","id":` + strconv.Itoa(i) + `,"method":"ping"}`):
		case <-time.After(2 * time.Second):
			t.Fatalf("the client stopped reading after %d server requests", i)
		}
	}
	if grown := runtime.NumGoroutine() - before; grown > 100 {
		t.Errorf("%d goroutines are waiting to send replies the server is not reading", grown)
	}
}

func TestAReplyToTheServerDoesNotWaitOnAStreamItHoldsOpen(t *testing.T) {
	release := make(chan struct{})
	ts := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		select {
		case <-r.Context().Done():
		case <-release:
		}
	}))
	defer ts.Close()
	defer close(release)
	tr, err := newHTTPTransport("notes", ts.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer tr.close()

	posted := make(chan struct{})
	go func() {
		tr.post(context.Background(), []byte(`{"jsonrpc":"2.0","id":"s1","result":{}}`))
		close(posted)
	}()
	select {
	case <-posted:
	case <-time.After(2 * time.Second):
		t.Fatal("the reply's POST waited on the open stream, holding up the only sending worker")
	}
}
