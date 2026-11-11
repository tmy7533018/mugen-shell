package provider

import (
	"context"
	"encoding/json"
	"testing"
)

func requestedTokens(t *testing.T, body []byte) (maxTokens, budget int) {
	t.Helper()
	var payload struct {
		MaxTokens int `json:"max_tokens"`
		Thinking  struct {
			BudgetTokens int `json:"budget_tokens"`
		} `json:"thinking"`
	}
	if err := json.Unmarshal(body, &payload); err != nil {
		t.Fatalf("request body: %v", err)
	}
	return payload.MaxTokens, payload.Thinking.BudgetTokens
}

func TestMaxTokensStaysWithinTheModelOutputCap(t *testing.T) {
	cases := []struct {
		model    string
		effort   string
		reply    int
		thinking bool
		cap      int
	}{
		{"claude-haiku-4-5", "max", 2048, true, 64000},
		{"claude-opus-4-5-20251101", "max", 2048, true, 64000},
		{"claude-sonnet-4-5", "max", 62977, true, 64000},
		{"claude-sonnet-4-5", "low", 64000, true, 64000},
		{"claude-haiku-4-5", "high", 100000, true, 64000},
		{"claude-sonnet-4-5", "high", 100000, false, 64000},
		{"claude-sonnet-5", "max", 64000, true, 128000},
		{"claude-opus-5-5", "low", 127000, false, 128000},
	}
	for _, c := range cases {
		var body []byte
		srv := stubAnthropic(t, "data: {\"type\":\"message_stop\"}\n", &body)
		a := NewAnthropic("test-key", nil, c.reply, c.effort)
		a.baseURL = srv.URL
		err := a.Chat(context.Background(), c.model,
			[]Message{{Role: "user", Content: "hi"}}, ChatOptions{Thinking: c.thinking},
			func(ChatChunk) error { return nil })
		srv.Close()
		if err != nil {
			t.Fatalf("%s: chat: %v", c.model, err)
		}

		maxTokens, budget := requestedTokens(t, body)
		if maxTokens > c.cap {
			t.Errorf("%s effort=%s reply=%d: max_tokens = %d, over the %d cap", c.model, c.effort, c.reply, maxTokens, c.cap)
		}
		legacyThinking := c.thinking && usesLegacyThinking(c.model)
		if (legacyThinking || budget != 0) && (budget >= maxTokens || budget < 1024) {
			t.Errorf("%s effort=%s: budget_tokens = %d with max_tokens %d, want 1024 <= budget < max_tokens", c.model, c.effort, budget, maxTokens)
		}
	}
}
