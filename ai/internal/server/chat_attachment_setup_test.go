package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func badAttachmentBody(convID int64) string {
	b, _ := json.Marshal(map[string]any{
		"message": "again", "conversation_id": convID, "attachments": []string{"relative.png"},
	})
	return string(b)
}

func TestRejectedAttachmentLeavesTheCurrentConversation(t *testing.T) {
	s, st := newChatServer(t, &scriptedProvider{})
	id := seedExchange(t, s, "first")

	rec := postChat(t, s, badAttachmentBody(0))
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("status = %d, want 400", rec.Code)
	}
	if got := s.history.ConvID(); got != id {
		t.Errorf("history conv = %d, want %d", got, id)
	}
	if got, _ := st.GetCurrentConversationID(); got != id {
		t.Errorf("stored current conv = %d, want %d", got, id)
	}
}

func TestAttachmentsAreReadOutsideTheSetupLock(t *testing.T) {
	s, _ := newChatServer(t, &scriptedProvider{})
	s.chatSetupMu.Lock()
	defer s.chatSetupMu.Unlock()

	done := make(chan *httptest.ResponseRecorder, 1)
	go func() {
		req := httptest.NewRequest(http.MethodPost, "/chat", strings.NewReader(badAttachmentBody(0)))
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		s.handleChat(rec, req)
		done <- rec
	}()
	select {
	case rec := <-done:
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("status = %d, want 400", rec.Code)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("chat blocked on chatSetupMu while loading attachments")
	}
}
