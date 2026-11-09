package server

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"

	"github.com/tmy7533018/mugen-ai/internal/config"
)

// Each settings section PUTs only its own subtree, so two saves at once must not undo each other.
func TestConcurrentConfigPutsKeepBothSections(t *testing.T) {
	t.Setenv("XDG_CONFIG_HOME", t.TempDir())
	if _, err := config.Load(); err != nil {
		t.Fatalf("seed config: %v", err)
	}
	s := &Server{}
	put := func(body string) {
		rec := httptest.NewRecorder()
		s.handlePutConfig(rec, httptest.NewRequest(http.MethodPut, "/config", strings.NewReader(body)))
		if rec.Code != http.StatusOK {
			t.Errorf("PUT %s: %d %s", body, rec.Code, rec.Body)
		}
	}

	for round := 1; round <= 30; round++ {
		var start, done sync.WaitGroup
		start.Add(1)
		done.Add(2)
		for _, body := range []string{
			fmt.Sprintf(`{"history":{"retain_days":%d}}`, round),
			fmt.Sprintf(`{"provider":{"anthropic":{"max_tokens":%d}}}`, 1000+round),
		} {
			go func() {
				defer done.Done()
				start.Wait()
				put(body)
			}()
		}
		start.Done()
		done.Wait()

		cfg, err := config.Load()
		if err != nil {
			t.Fatalf("load: %v", err)
		}
		if cfg.History.RetainDays != round || cfg.Provider.Anthropic.MaxTokens != 1000+round {
			t.Fatalf("round %d: retain_days = %d, max_tokens = %d: one save overwrote the other",
				round, cfg.History.RetainDays, cfg.Provider.Anthropic.MaxTokens)
		}
	}
}
