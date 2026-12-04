package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/tmy7533018/mugen-ai/internal/provider"
	"github.com/tmy7533018/mugen-ai/internal/store"
)

func sseEvents(t *testing.T, body string) []map[string]any {
	t.Helper()
	var out []map[string]any
	for _, line := range strings.Split(body, "\n") {
		data, ok := strings.CutPrefix(line, "data: ")
		if !ok {
			continue
		}
		var evt map[string]any
		if err := json.Unmarshal([]byte(data), &evt); err != nil {
			t.Fatalf("bad event %q: %v", data, err)
		}
		out = append(out, evt)
	}
	return out
}

func resetEventAt(events []map[string]any) int {
	for i, evt := range events {
		if id, ok := evt["conversation_id"]; ok && id == float64(0) {
			return i
		}
	}
	return -1
}

func errorEventAt(events []map[string]any) int {
	for i, evt := range events {
		if _, ok := evt["error"]; ok {
			return i
		}
	}
	return -1
}

func countBroadcasts(ch chan []byte, eventType string) int {
	n := 0
	for len(ch) > 0 {
		var evt struct {
			Type string `json:"type"`
		}
		if err := json.Unmarshal(<-ch, &evt); err == nil && evt.Type == eventType {
			n++
		}
	}
	return n
}

func storedContents(t *testing.T, st *store.Store, convID int64) []string {
	t.Helper()
	msgs, err := st.ListMessages(convID)
	if err != nil {
		t.Fatalf("list messages: %v", err)
	}
	var out []string
	for _, m := range msgs {
		out = append(out, m.Content)
	}
	return out
}

func conversationIDs(t *testing.T, st *store.Store) []int64 {
	t.Helper()
	convs, err := st.ListConversations()
	if err != nil {
		t.Fatalf("list conversations: %v", err)
	}
	var ids []int64
	for _, c := range convs {
		ids = append(ids, c.ID)
	}
	return ids
}

func seedExchange(t *testing.T, s *Server, question string) int64 {
	t.Helper()
	if _, err := s.history.Add("user", question, "test-model", false); err != nil {
		t.Fatal(err)
	}
	id := s.history.ConvID()
	if err := s.history.AddAssistantTo(id, "reply", ""); err != nil {
		t.Fatal(err)
	}
	return id
}

// The bar keeps whatever conversation_id it was last told, so the reset has to reach it ahead of the error.
func TestChatFailedFirstTurnLeavesNoConversation(t *testing.T) {
	for _, older := range []bool{false, true} {
		t.Run(fmt.Sprintf("older=%v", older), func(t *testing.T) {
			p := &scriptedProvider{failWith: errors.New("upstream 529")}
			s, st := newChatServer(t, p)
			var want []int64
			if older {
				want = []int64{seedExchange(t, s, "older")}
			}
			ch := s.events.subscribe()
			defer s.events.unsubscribe(ch)

			events := sseEvents(t, postChat(t, s, chatJSON(t, "hello there", 0)).Body.String())
			reset, failed := resetEventAt(events), errorEventAt(events)
			if reset < 0 || failed < 0 || reset > failed {
				t.Fatalf("want {conversation_id:0} before the error, got %v", events)
			}
			if len(events[reset]) != 1 {
				t.Errorf("the reset shares an event with %v; both shells stop reading an event at conversation_id", events[reset])
			}

			if got := conversationIDs(t, st); fmt.Sprint(got) != fmt.Sprint(want) {
				t.Errorf("conversations = %v, want %v", got, want)
			}
			if id := s.history.ConvID(); id != 0 {
				t.Errorf("in-memory current = %d, want 0", id)
			}
			if id, err := st.GetCurrentConversationID(); err != nil || id != 0 {
				t.Errorf("stored current = %d (%v), want 0", id, err)
			}
			if n := countBroadcasts(ch, "conversations"); n != 2 {
				t.Errorf("got %d conversations broadcasts, want one for the turn and one for the deletion", n)
			}

			p.failWith = nil
			p.chunks = []string{"hi"}
			rec := postChat(t, s, chatJSON(t, "hello there", 0))
			if rec.Code != http.StatusOK || errorEventAt(sseEvents(t, rec.Body.String())) >= 0 {
				t.Fatalf("resend: code %d body %s", rec.Code, rec.Body.String())
			}
			ids := conversationIDs(t, st)
			if len(ids) != len(want)+1 {
				t.Fatalf("after resend: conversations = %v, want one more than %v", ids, want)
			}
			if got := storedContents(t, st, s.history.ConvID()); len(got) != 2 || got[0] != "hello there" || got[1] != "hi" {
				t.Errorf("after resend: stored %q", got)
			}
		})
	}
}

func TestChatFailureKeepsAConversationTheTurnDidNotCreate(t *testing.T) {
	for name, seed := range map[string]func(t *testing.T, s *Server) int64{
		"with history": func(t *testing.T, s *Server) int64 {
			return seedExchange(t, s, "first")
		},
		"created empty beforehand": func(t *testing.T, s *Server) int64 {
			s.handleCreateConversation(httptest.NewRecorder(), httptest.NewRequest(http.MethodPost, "/conversations", nil))
			return s.history.ConvID()
		},
	} {
		t.Run(name, func(t *testing.T) {
			s, st := newChatServer(t, &scriptedProvider{failWith: errors.New("upstream 529")})
			id := seed(t, s)
			if id == 0 {
				t.Fatal("seed left no conversation")
			}
			before := storedContents(t, st, id)

			events := sseEvents(t, postChat(t, s, chatJSON(t, "again", id)).Body.String())
			if reset := resetEventAt(events); reset >= 0 {
				t.Errorf("sent a reset for a conversation that stays: %v", events)
			}
			if conv, err := st.GetConversation(id); err != nil || conv == nil {
				t.Fatalf("conversation %d is gone (%v)", id, err)
			}
			if got := storedContents(t, st, id); strings.Join(got, "|") != strings.Join(before, "|") {
				t.Errorf("stored %q, want %q", got, before)
			}
			if cur := s.history.ConvID(); cur != id {
				t.Errorf("in-memory current = %d, want %d", cur, id)
			}
			if cur, err := st.GetCurrentConversationID(); err != nil || cur != id {
				t.Errorf("stored current = %d (%v), want %d", cur, err, id)
			}
		})
	}
}

type interleavedProvider struct {
	scriptedProvider
	during func()
}

func (p *interleavedProvider) Chat(_ context.Context, _ string, _ []provider.Message,
	_ provider.ChatOptions, _ func(provider.ChatChunk) error) error {
	p.during()
	return errors.New("upstream 529")
}

// Another turn or process can write into the new conversation before this turn fails, and that row must keep it.
func TestChatFailedFirstTurnKeepsAConversationSomeoneElseWroteTo(t *testing.T) {
	p := &interleavedProvider{}
	s, st := newChatServer(t, p)
	p.during = func() {
		if _, err := st.AppendMessage(s.history.ConvID(), "user", "from elsewhere", nil, ""); err != nil {
			t.Error(err)
		}
	}

	events := sseEvents(t, postChat(t, s, chatJSON(t, "hello", 0)).Body.String())
	if reset := resetEventAt(events); reset >= 0 {
		t.Errorf("sent a reset for a conversation that stays: %v", events)
	}
	convs, err := st.ListConversations()
	if err != nil || len(convs) != 1 {
		t.Fatalf("conversations = %+v (%v), want the one the other writer used", convs, err)
	}
	if got := storedContents(t, st, convs[0].ID); len(got) != 1 || got[0] != "from elsewhere" {
		t.Errorf("stored %q, want only the other writer's row", got)
	}
	if cur := s.history.ConvID(); cur != convs[0].ID {
		t.Errorf("in-memory current = %d, want %d", cur, convs[0].ID)
	}
}

type gatedFailProvider struct {
	scriptedProvider
	entered chan struct{}
	release chan struct{}
}

func (p *gatedFailProvider) Chat(_ context.Context, _ string, _ []provider.Message,
	_ provider.ChatOptions, _ func(provider.ChatChunk) error) error {
	close(p.entered)
	<-p.release
	return errors.New("upstream 529")
}

// A turn that resolved the new conversation but has not written to it yet must not find it gone.
func TestChatFailedFirstTurnWaitsForATurnBetweenSwitchAndAppend(t *testing.T) {
	p := &gatedFailProvider{entered: make(chan struct{}), release: make(chan struct{})}
	s, st := newChatServer(t, p)
	done := make(chan *httptest.ResponseRecorder)
	go func() { done <- postChat(t, s, chatJSON(t, "first", 0)) }()
	<-p.entered
	id := s.history.ConvID()

	s.chatSetupMu.Lock()
	if err := s.history.Switch(id); err != nil {
		s.chatSetupMu.Unlock()
		t.Fatal(err)
	}
	close(p.release)
	select {
	case <-done:
		s.chatSetupMu.Unlock()
		t.Fatal("the failed turn rolled back while another turn sat between Switch and append")
	case <-time.After(200 * time.Millisecond):
	}
	_, err := s.history.Add("user", "second", "test-model", false)
	landed := s.history.ConvID()
	s.chatSetupMu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	rec := <-done

	if landed != id {
		t.Errorf("the other turn's message went to conversation %d, want %d", landed, id)
	}
	if reset := resetEventAt(sseEvents(t, rec.Body.String())); reset >= 0 {
		t.Errorf("sent a reset for a conversation that stays: %s", rec.Body.String())
	}
	if got := storedContents(t, st, id); len(got) != 1 || got[0] != "second" {
		t.Errorf("stored %q, want only the other turn's message", got)
	}
}
