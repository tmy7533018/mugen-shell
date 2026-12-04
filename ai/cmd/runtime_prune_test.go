package cmd

import (
	"database/sql"
	"os"
	"path/filepath"
	"testing"

	"github.com/tmy7533018/mugen-ai/internal/store"
)

// Desktop state must stay off: its calendar gather execs selfPath(), which here is this test binary.
func sandboxRuntime(t *testing.T) {
	t.Helper()
	dir := t.TempDir()
	t.Setenv("XDG_CONFIG_HOME", dir)
	t.Setenv("XDG_STATE_HOME", dir)
	t.Setenv("XDG_DATA_HOME", dir)
	t.Setenv("XDG_RUNTIME_DIR", t.TempDir())
	for _, v := range []string{"ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY", "GOOGLE_API_KEY"} {
		t.Setenv(v, "")
	}
	confDir := filepath.Join(dir, "mugen-ai")
	if err := os.MkdirAll(confDir, 0o700); err != nil {
		t.Fatal(err)
	}
	toml := "[provider.ollama]\nhost = \"http://127.0.0.1:1\"\n\n[context]\ndesktop_state = false\n"
	if err := os.WriteFile(filepath.Join(confDir, "config.toml"), []byte(toml), 0o600); err != nil {
		t.Fatal(err)
	}
}

func TestServePrunesHistory(t *testing.T) {
	{
		sandboxRuntime(t)
		confPath := filepath.Join(os.Getenv("XDG_CONFIG_HOME"), "mugen-ai", "config.toml")
		f, err := os.OpenFile(confPath, os.O_APPEND|os.O_WRONLY, 0o600)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := f.WriteString("\n[history]\nretain_days = 1\n"); err != nil {
			t.Fatal(err)
		}
		f.Close()

		dbPath := filepath.Join(stateBaseDir(), "history.db")
		st, err := store.Open(dbPath)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.CreateConversation("old", "m", false); err != nil {
			t.Fatal(err)
		}
		st.Close()
		db, err := sql.Open("sqlite", dbPath)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := db.Exec("UPDATE conversations SET updated_at = 0"); err != nil {
			t.Fatal(err)
		}
		db.Close()

		rt, err := loadRuntimeContext("test-model", "")
		if err != nil {
			t.Fatal(err)
		}
		n, err := rt.Store.ConversationCount()
		if err != nil || n != 0 {
			t.Errorf("%d conversations (%v), want 0", n, err)
		}
		rt.MCP.Close()
		rt.Store.Close()
	}
}
