package store

import (
	"path/filepath"
	"testing"
)

func TestListMessagesFollowsInsertionOrderWhenClockGoesBack(t *testing.T) {
	s := openStore(t, filepath.Join(t.TempDir(), "o.db"))
	conv, err := s.CreateConversation("t", "m", false)
	if err != nil {
		t.Fatal(err)
	}
	var ids []int64
	for _, c := range []string{"a", "b", "c"} {
		id, err := s.AppendMessage(conv, "user", c, nil, "")
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
	}
	if _, err := s.db.Exec("UPDATE messages SET created_at = created_at - 10 WHERE id = ?", ids[1]); err != nil {
		t.Fatal(err)
	}
	msgs, err := s.ListMessages(conv)
	if err != nil {
		t.Fatal(err)
	}
	got := ""
	for _, m := range msgs {
		got += m.Content
	}
	if got != "abc" {
		t.Fatalf("order = %q, want abc", got)
	}
}
