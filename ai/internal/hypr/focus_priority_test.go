package hypr

import (
	"context"
	"strings"
	"testing"
)

func TestFocusPrefersAnExactClassOverAnEarlierPartialMatch(t *testing.T) {
	for _, tc := range []struct{ term, partial, exact string }{
		{"steam", "steam_app_570", "steam"},
		{"firefox", "firefox-developer-edition", "firefox"},
	} {
		log := hyprStubs(t, `[{"address":"0x1","class":"`+tc.partial+`","initialClass":"`+tc.partial+`"},{"address":"0x2","class":"`+tc.exact+`","initialClass":"`+tc.exact+`"}]`)

		matched, err := Focus(context.Background(), tc.term)
		if !matched || err != nil {
			t.Fatalf("%s: Focus = (%v, %v)", tc.term, matched, err)
		}
		lines := logLines(t, log)
		if len(lines) == 0 || !strings.Contains(lines[0], "address:0x2") {
			t.Errorf("%s: dispatched %v, want the exact window 0x2", tc.term, lines)
		}
	}
}

func TestFocusFallsBackToAPartialMatch(t *testing.T) {
	log := hyprStubs(t, `[{"address":"0x1","class":"org.mozilla.firefox","initialClass":"org.mozilla.firefox"}]`)

	matched, err := Focus(context.Background(), "firefox")
	if !matched || err != nil {
		t.Fatalf("Focus = (%v, %v)", matched, err)
	}
	if lines := logLines(t, log); len(lines) == 0 || !strings.Contains(lines[0], "address:0x1") {
		t.Errorf("dispatched %v", lines)
	}
}
