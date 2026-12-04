package history

import (
	"fmt"
	"path/filepath"
	"testing"

	"github.com/tmy7533018/mugen-ai/internal/store"
)

func storedContents(t *testing.T, s *store.Store, convID int64) []string {
	t.Helper()
	rows, err := s.ListMessages(convID)
	if err != nil {
		t.Fatal(err)
	}
	var out []string
	for _, m := range rows {
		out = append(out, m.Content)
	}
	return out
}

func TestRollbackRemovesOnlyTheFailedTurnsMessage(t *testing.T) {
	path := filepath.Join(t.TempDir(), "history.db")
	daemonStore, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer daemonStore.Close()
	daemon, err := New(daemonStore, "", 0)
	if err != nil {
		t.Fatal(err)
	}
	convID, _ := daemon.NewConversation("m", false)
	failed, err := daemon.Add("user", "gui-q", "m", false)
	if err != nil {
		t.Fatal(err)
	}

	otherStore, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer otherStore.Close()
	other, err := New(otherStore, "", 0)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = other.Add("user", "other-q", "m", false)

	daemon.RemoveMessage(convID, failed)

	if got, want := storedContents(t, daemonStore, convID), []string{"other-q"}; fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("stored = %v, want %v", got, want)
	}
	var cached []string
	for _, m := range daemon.Messages() {
		cached = append(cached, m.Content)
	}
	if want := []string{"other-q"}; fmt.Sprint(cached) != fmt.Sprint(want) {
		t.Errorf("in-memory = %v, want %v", cached, want)
	}
}
