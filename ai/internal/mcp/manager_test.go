package mcp

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestConnectRefusesServerNamesProvidersRejectOrCategoriesMisread(t *testing.T) {
	names := []string{"my.srv", "1password", "-srv", "my__srv", "srv_", "カレンダー", "my srv", ""}
	for _, name := range names {
		mgr := Connect(context.Background(), map[string]ServerConfig{name: {URL: "http://127.0.0.1:1"}})
		statuses := mgr.Statuses()
		if len(statuses) != 1 {
			t.Errorf("name %q: got %d statuses, want 1", name, len(statuses))
			mgr.Close()
			continue
		}
		st := statuses[0]
		if st.Connected {
			t.Errorf("name %q: got Connected=true, want false", name)
		}
		if !strings.Contains(st.Error, "invalid server name") {
			t.Errorf("name %q: got Error=%q, want it to contain %q", name, st.Error, "invalid server name")
		}
		if len(mgr.Clients()) != 0 {
			t.Errorf("name %q: got %d clients, want 0", name, len(mgr.Clients()))
		}
		mgr.Close()
	}
}

func TestValidServerNameAcceptsProviderSafeNames(t *testing.T) {
	names := []string{"memory", "my-server", "My_Srv", "a1", "github"}
	for _, name := range names {
		if !ValidServerName(name) {
			t.Errorf("ValidServerName(%q) = false, want true", name)
		}
	}
}

// mcpHandler answers the handshake and every tools/call; beforeInit runs before initialize is answered.
func mcpHandler(inits *atomic.Int32, beforeInit func() bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var msg struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
		}
		body, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(body, &msg)
		reply := func(result string) {
			w.Header().Set("Content-Type", "application/json")
			fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"result":%s}`, msg.ID, result)
		}
		switch msg.Method {
		case "initialize":
			inits.Add(1)
			if beforeInit != nil && !beforeInit() {
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			reply(`{}`)
		case "tools/list":
			reply(`{"tools":[{"name":"delete_note","inputSchema":{"type":"object"}}]}`)
		case "tools/call":
			reply(`{"content":[{"type":"text","text":"ran"}]}`)
		default:
			w.WriteHeader(http.StatusAccepted)
		}
	}
}

func TestConnectHandshakesWithEveryServerAtOnce(t *testing.T) {
	var inits atomic.Int32
	allArrived := make(chan struct{})
	var arrive sync.Once
	waitForBoth := func() bool {
		if inits.Load() == 2 {
			arrive.Do(func() { close(allArrived) })
		}
		select {
		case <-allArrived:
			return true
		case <-time.After(2 * time.Second):
			return false
		}
	}
	a := httptest.NewServer(mcpHandler(&inits, waitForBoth))
	defer a.Close()
	b := httptest.NewServer(mcpHandler(&inits, waitForBoth))
	defer b.Close()

	m := Connect(context.Background(), map[string]ServerConfig{"a": {URL: a.URL}, "b": {URL: b.URL}})
	defer m.Close()
	for _, st := range m.Statuses() {
		if !st.Connected {
			t.Errorf("%s: %s; a slow server held up the next one's handshake", st.Name, st.Error)
		}
	}
}

func TestConnectKeepsStatusesInNameOrder(t *testing.T) {
	var inits atomic.Int32
	ts := httptest.NewServer(mcpHandler(&inits, nil))
	defer ts.Close()
	m := Connect(context.Background(), map[string]ServerConfig{
		"zeta": {URL: ts.URL}, "alpha": {URL: ts.URL}, "off": {URL: ts.URL, Disabled: true}, "Bad.name": {URL: ts.URL},
	})
	defer m.Close()

	var got []string
	for _, st := range m.Statuses() {
		got = append(got, st.Name)
	}
	if want := "Bad.name alpha off zeta"; strings.Join(got, " ") != want {
		t.Errorf("statuses = %v, want %s", got, want)
	}
	if n := len(m.Clients()); n != 2 {
		t.Errorf("%d clients, want 2", n)
	}
}

func TestManagerDoesNotRespawnAServerAfterClose(t *testing.T) {
	var inits atomic.Int32
	ts := httptest.NewServer(mcpHandler(&inits, nil))
	defer ts.Close()
	m := Connect(context.Background(), map[string]ServerConfig{"notes": {URL: ts.URL}})
	client := m.Clients()["notes"]

	m.Close()
	deadline := time.Now().Add(2 * time.Second)
	for !client.Closed() && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}

	if _, err := m.Call(context.Background(), "notes", "delete_note", nil); err == nil {
		t.Error("a call after Close ran")
	}
	if n := inits.Load(); n != 1 {
		t.Errorf("the server was dialed %d times, want 1", n)
	}
}

// readOnlyHandler serves get_x as read-only; onCall decides how each tools/call is answered.
func readOnlyHandler(inits, calls *atomic.Int32, beforeInit func(n int32), onCall func(w http.ResponseWriter, r *http.Request)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		var msg struct {
			ID     json.RawMessage `json:"id"`
			Method string          `json:"method"`
		}
		body, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(body, &msg)
		w.Header().Set("Content-Type", "application/json")
		switch msg.Method {
		case "initialize":
			n := inits.Add(1)
			if beforeInit != nil {
				beforeInit(n)
			}
			fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"result":{}}`, msg.ID)
		case "tools/list":
			fmt.Fprintf(w, `{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"get_x","annotations":{"readOnlyHint":true}}]}}`, msg.ID)
		case "tools/call":
			calls.Add(1)
			onCall(w, r)
		default:
			w.WriteHeader(http.StatusAccepted)
		}
	}
}

func TestManagerDoesNotRedialForACallCloseInterrupted(t *testing.T) {
	var inits, calls atomic.Int32
	arrived := make(chan struct{}, 1)
	ts := httptest.NewServer(readOnlyHandler(&inits, &calls, nil, func(_ http.ResponseWriter, r *http.Request) {
		arrived <- struct{}{}
		<-r.Context().Done()
	}))
	defer ts.Close()
	m := Connect(context.Background(), map[string]ServerConfig{"notes": {URL: ts.URL}})

	result := make(chan error, 1)
	go func() {
		_, err := m.Call(context.Background(), "notes", "get_x", nil)
		result <- err
	}()
	<-arrived
	m.Close()

	if err := <-result; !errors.Is(err, errManagerClosed) {
		t.Errorf("err = %v, want the shutdown error", err)
	}
	if n := inits.Load(); n != 1 {
		t.Errorf("the server was dialed %d times, want 1", n)
	}
}

func TestManagerDropsAServerItFinishedDialingAfterClose(t *testing.T) {
	var inits, calls atomic.Int32
	redialing := make(chan struct{})
	resume := make(chan struct{})
	holdRedial := func(n int32) {
		if n == 2 {
			close(redialing)
			<-resume
		}
	}
	ts := httptest.NewServer(readOnlyHandler(&inits, &calls, holdRedial, func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNotFound)
	}))
	defer ts.Close()
	m := Connect(context.Background(), map[string]ServerConfig{"notes": {URL: ts.URL}})

	result := make(chan error, 1)
	go func() {
		_, err := m.Call(context.Background(), "notes", "get_x", nil)
		result <- err
	}()
	<-redialing
	m.Close()
	close(resume)

	if err := <-result; !errors.Is(err, errManagerClosed) {
		t.Errorf("err = %v, want the shutdown error", err)
	}
	if n := calls.Load(); n != 1 {
		t.Errorf("tools/call reached the server %d times, want 1", n)
	}
}
