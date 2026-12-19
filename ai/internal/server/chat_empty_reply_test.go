package server

import (
	"slices"
	"testing"
)

func TestChatEmptyReplyLeavesNoConversation(t *testing.T) {
	s, st := newChatServer(t, &scriptedProvider{})

	rec := postChat(t, s, chatJSON(t, "hi", 0))

	events := sseEvents(t, rec.Body.String())
	e := errorEventAt(events)
	if e < 0 {
		t.Fatalf("no error event: %v", events)
	}
	if r := resetEventAt(events); r < 0 || r > e {
		t.Errorf("reset at %d, error at %d", r, e)
	}
	if ids := conversationIDs(t, st); len(ids) != 0 {
		t.Errorf("conversations left: %v", ids)
	}
}

func TestChatEmptyReplyKeepsAnExistingConversation(t *testing.T) {
	s, st := newChatServer(t, &scriptedProvider{})
	id := seedExchange(t, s, "first")
	before := storedContents(t, st, id)

	rec := postChat(t, s, chatJSON(t, "again", id))

	if errorEventAt(sseEvents(t, rec.Body.String())) < 0 {
		t.Fatal("no error event")
	}
	if after := storedContents(t, st, id); !slices.Equal(before, after) {
		t.Errorf("contents changed: %v -> %v", before, after)
	}
}
