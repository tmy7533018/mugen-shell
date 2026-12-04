package hypr

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestLaunchEndsOptionsBeforeTheDesktopEntry(t *testing.T) {
	hyprStubs(t, `[]`)
	dir := filepath.SplitList(os.Getenv("PATH"))[0]
	argLog := filepath.Join(dir, "args.log")
	stubBin(t, dir, "gtk-launch", `printf '%s\n' "$@" > `+argLog)

	if _, err := FocusOrLaunch(context.Background(), "--version"); err != nil {
		t.Fatal(err)
	}
	time.Sleep(200 * time.Millisecond)
	lines := logLines(t, argLog)
	if len(lines) != 2 || lines[0] != "--" || lines[1] != "--version" {
		t.Errorf("gtk-launch args = %v, want [-- --version]", lines)
	}
}
