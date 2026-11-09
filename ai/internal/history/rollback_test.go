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

	cliStore, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer cliStore.Close()
	cli, err := New(cliStore, "", 0)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = cli.Add("user", "cli-q", "m", false)

	daemon.RemoveMessage(convID, failed)

	if got, want := storedContents(t, daemonStore, convID), []string{"cli-q"}; fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("stored = %v, want %v", got, want)
	}
	var cached []string
	for _, m := range daemon.Messages() {
		cached = append(cached, m.Content)
	}
	if want := []string{"cli-q"}; fmt.Sprint(cached) != fmt.Sprint(want) {
		t.Errorf("in-memory = %v, want %v", cached, want)
	}
}

func TestACLIWhoseConversationWasDeletedElsewhereStartsANewOne(t *testing.T) {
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

	cliStore, err := store.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer cliStore.Close()
	cli, err := New(cliStore, "", 0)
	if err != nil {
		t.Fatal(err)
	}
	if cli.ConvID() != convID {
		t.Fatalf("cli current = %d, want the daemon's %d", cli.ConvID(), convID)
	}

	daemon.RemoveMessage(convID, failed)
	if deleted, err := daemon.DeleteConversationIfEmpty(convID); err != nil || !deleted {
		t.Fatalf("DeleteConversationIfEmpty = %v, %v", deleted, err)
	}

	restarted, err := cli.RestartIfGone("m", false)
	if err != nil || !restarted {
		t.Fatalf("RestartIfGone = %v, %v, want a restart", restarted, err)
	}
	if _, err := cli.Add("user", "cli-q", "m", false); err != nil {
		t.Fatalf("Add after the restart: %v", err)
	}
	if cli.ConvID() == convID {
		t.Errorf("cli still points at the deleted conversation %d", convID)
	}
	if got, want := storedContents(t, cliStore, cli.ConvID()), []string{"cli-q"}; fmt.Sprint(got) != fmt.Sprint(want) {
		t.Errorf("stored = %v, want %v", got, want)
	}
	if again, err := cli.RestartIfGone("m", false); err != nil || again {
		t.Errorf("RestartIfGone on a live conversation = %v, %v, want no restart", again, err)
	}
}
