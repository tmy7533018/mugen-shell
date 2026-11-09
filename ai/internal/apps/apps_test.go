package apps

import (
	"os"
	"path/filepath"
	"testing"
)

func writeDesktop(t *testing.T, dataDir, id, body string) {
	t.Helper()
	dir := filepath.Join(dataDir, "applications")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, id), []byte("[Desktop Entry]\n"+body), 0o644); err != nil {
		t.Fatal(err)
	}
}

func dataDirs(t *testing.T) (user, system string) {
	t.Helper()
	user, system = t.TempDir(), t.TempDir()
	t.Setenv("XDG_DATA_HOME", user)
	t.Setenv("XDG_DATA_DIRS", system+":"+system)
	return user, system
}

func TestAUserEntryReplacesTheSystemOneWithTheSameID(t *testing.T) {
	user, system := dataDirs(t)
	writeDesktop(t, system, "com.spotify.Client.desktop", "Name=Spotify\nExec=flatpak run com.spotify.Client\n")
	writeDesktop(t, user, "com.spotify.Client.desktop", "Name=Spotify\nExec=flatpak run --branch=stable com.spotify.Client\n")

	app, ok := Load().FindByDisplay("spot")
	if !ok {
		t.Fatal("FindByDisplay(spot) found nothing: the same app counted once per directory")
	}
	if app.Exec != "flatpak run --branch=stable com.spotify.Client" {
		t.Errorf("Exec = %q, want the user entry's", app.Exec)
	}
}

func TestAHiddenUserEntryRemovesTheApp(t *testing.T) {
	for _, key := range []string{"Hidden=true", "NoDisplay=true"} {
		user, system := dataDirs(t)
		writeDesktop(t, system, "foo.desktop", "Name=Foo Viewer\nExec=/opt/foo/foo-viewer\n")
		writeDesktop(t, user, "foo.desktop", "Name=Foo Viewer\n"+key+"\n")

		r := Load()
		if app, ok := r.FindByDisplay("Foo Viewer"); ok {
			t.Errorf("%s: FindByDisplay still finds %+v", key, app)
		}
		if got := r.Resolve("foo-viewer"); got != "" {
			t.Errorf("%s: Resolve(foo-viewer) = %q, want nothing", key, got)
		}
	}
}
