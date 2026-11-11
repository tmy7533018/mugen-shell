package provider

import (
	"context"
	"encoding/json"
	"io"
	"maps"
	"net/http"
	"net/http/httptest"
	"slices"
	"sync"
	"testing"
)

func stubOllamaCatalog(t *testing.T) (*httptest.Server, func() map[string]int) {
	t.Helper()
	var mu sync.Mutex
	shows := map[string]int{}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/tags":
			io.WriteString(w, `{"models":[{"name":"bge-m3:latest"},{"name":"gemma4:12b"},{"name":"old:7b"},{"name":"broken:1b"}]}`)
		case "/api/show":
			var req struct {
				Model string `json:"model"`
			}
			if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
				t.Errorf("decode show: %v", err)
			}
			mu.Lock()
			shows[req.Model]++
			mu.Unlock()
			switch req.Model {
			case "bge-m3:latest":
				io.WriteString(w, `{"capabilities":["embedding"]}`)
			case "gemma4:12b":
				io.WriteString(w, `{"capabilities":["completion","vision"]}`)
			case "old:7b":
				io.WriteString(w, `{}`)
			default:
				http.Error(w, "boom", http.StatusInternalServerError)
			}
		default:
			io.WriteString(w, `{"message":{"content":"ok"},"done":true}`+"\n")
		}
	}))
	return srv, func() map[string]int {
		mu.Lock()
		defer mu.Unlock()
		return maps.Clone(shows)
	}
}

func TestOllamaModelsHidesEmbeddingOnlyModels(t *testing.T) {
	srv, _ := stubOllamaCatalog(t)
	defer srv.Close()

	got, err := testOllama(srv.URL).Models(context.Background())
	if err != nil {
		t.Fatalf("models: %v", err)
	}
	want := []string{"gemma4:12b", "old:7b", "broken:1b"}
	if !slices.Equal(got, want) {
		t.Errorf("models = %v, want %v", got, want)
	}
}

func TestOllamaModelsAsksEachModelOnce(t *testing.T) {
	srv, shows := stubOllamaCatalog(t)
	defer srv.Close()
	o := testOllama(srv.URL)

	for range 2 {
		if _, err := o.Models(context.Background()); err != nil {
			t.Fatalf("models: %v", err)
		}
	}
	if err := o.Chat(context.Background(), "gemma4:12b",
		[]Message{{Role: "user", Content: "hi", Images: []Image{{MediaType: "image/png", Data: "AAAA"}}}},
		ChatOptions{}, func(ChatChunk) error { return nil }); err != nil {
		t.Fatalf("chat: %v", err)
	}

	got := shows()
	for _, m := range []string{"bge-m3:latest", "gemma4:12b", "old:7b"} {
		if got[m] != 1 {
			t.Errorf("%s shown %d times, want 1", m, got[m])
		}
	}
	if got["broken:1b"] != 2 {
		t.Errorf("broken:1b shown %d times, want a retry per listing (2)", got["broken:1b"])
	}
}
