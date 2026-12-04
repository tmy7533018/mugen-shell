package server

import (
	"context"
	"io"
	"os"
	"strings"
	"testing"

	"github.com/tmy7533018/mugen-ai/internal/provider"
	"github.com/tmy7533018/mugen-ai/internal/store"
)

type deletingProvider struct{ st *store.Store }

func (p *deletingProvider) Name() string              { return "ollama" }
func (p *deletingProvider) Ping(context.Context) bool { return true }
func (p *deletingProvider) Models(context.Context) ([]string, error) {
	return []string{"test-model"}, nil
}

func (p *deletingProvider) Chat(_ context.Context, _ string, _ []provider.Message,
	opts provider.ChatOptions, fn func(provider.ChatChunk) error) error {
	if len(opts.Tools) == 0 {
		return fn(provider.ChatChunk{Content: "title", Done: true})
	}
	convs, err := p.st.ListConversations()
	if err != nil {
		return err
	}
	for _, c := range convs {
		if _, err := p.st.DeleteConversation(c.ID); err != nil {
			return err
		}
	}
	if err := fn(provider.ChatChunk{Content: "hi"}); err != nil {
		return err
	}
	return fn(provider.ChatChunk{Done: true})
}

func TestChatLogsAFailedAssistantPersist(t *testing.T) {
	prov := &deletingProvider{}
	s, st := newChatServer(t, prov)
	prov.st = st

	old := os.Stderr
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	os.Stderr = w
	postChat(t, s, chatJSON(t, "hello", 0))
	os.Stderr = old
	w.Close()
	out, _ := io.ReadAll(r)

	if !strings.Contains(string(out), "persist assistant row") {
		t.Fatalf("stderr = %q, want persist failure line", out)
	}
}
