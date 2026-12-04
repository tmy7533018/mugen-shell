package tools

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"testing"
)

func TestCallAuditsEarlyRejections(t *testing.T) {
	for _, name := range []string{"no_such_tool", "audio_set_volume"} {
		t.Run(name, func(t *testing.T) {
			r, _, auditPath := newTestRegistry(t, nil, nil)
			if _, err := r.Call(context.Background(), name, map[string]any{}); err == nil {
				t.Fatal("expected an error")
			}
			data, err := os.ReadFile(auditPath)
			if err != nil {
				t.Fatalf("audit log: %v", err)
			}
			lines := bytes.Split(bytes.TrimSpace(data), []byte("\n"))
			var entry map[string]any
			if err := json.Unmarshal(lines[len(lines)-1], &entry); err != nil {
				t.Fatalf("last line: %v", err)
			}
			if entry["tool"] != name {
				t.Fatalf("tool = %v, want %s", entry["tool"], name)
			}
			if e, _ := entry["error"].(string); e == "" {
				t.Fatalf("error key empty: %v", entry)
			}
		})
	}
}
