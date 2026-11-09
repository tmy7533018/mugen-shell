package history

import (
	"crypto/rand"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"testing"
)

// GET /conversations/current asks for this on every read, under the client's two-second curl limit.
func TestContextDroppedDoesNotLoadImageBytes(t *testing.T) {
	h, s := newTestHistory(t)
	convID, _ := h.NewConversation("m", false)
	const imageSize = 2 << 20
	img := make([]byte, imageSize)
	rand.Read(img)
	copy(img, "\x89PNG\r\n\x1a\n")
	dir := t.TempDir()
	for i := 0; i < 5; i++ {
		path := filepath.Join(dir, fmt.Sprintf("shot%d.png", i))
		if err := os.WriteFile(path, img, 0o644); err != nil {
			t.Fatal(err)
		}
		if _, err := s.AppendMessage(convID, "user", "look", []string{path}, ""); err != nil {
			t.Fatal(err)
		}
		if _, err := s.AppendMessage(convID, "assistant", "ok", nil, ""); err != nil {
			t.Fatal(err)
		}
	}
	h.maxTokens = 4000

	var before, after runtime.MemStats
	runtime.ReadMemStats(&before)
	got, err := h.ContextDropped(convID)
	runtime.ReadMemStats(&after)
	if err != nil {
		t.Fatalf("ContextDropped: %v", err)
	}

	if got != 6 {
		t.Errorf("dropped = %d, want 6: each image still counts toward the window", got)
	}
	if alloc := after.TotalAlloc - before.TotalAlloc; alloc > imageSize {
		t.Errorf("ContextDropped allocated %d bytes for five %d-byte images, want less than one image", alloc, imageSize)
	}
}
