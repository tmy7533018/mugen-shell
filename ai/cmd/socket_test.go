package cmd

import (
	"net"
	"os"
	"path/filepath"
	"testing"
)

func TestListenSocketLeavesNonSocketsAlone(t *testing.T) {
	dir := t.TempDir()

	file := filepath.Join(dir, "notes.txt")
	if err := os.WriteFile(file, []byte("keep"), 0o600); err != nil {
		t.Fatal(err)
	}
	if ln, err := listenSocket(file); err == nil {
		ln.Close()
		t.Fatal("listenSocket replaced a regular file")
	}
	if b, err := os.ReadFile(file); err != nil || string(b) != "keep" {
		t.Fatalf("file = %q, %v; want it untouched", b, err)
	}

	sub := filepath.Join(dir, "sub")
	if err := os.Mkdir(sub, 0o700); err != nil {
		t.Fatal(err)
	}
	if ln, err := listenSocket(sub); err == nil {
		ln.Close()
		t.Fatal("listenSocket replaced a directory")
	}
	if fi, err := os.Stat(sub); err != nil || !fi.IsDir() {
		t.Fatalf("directory was removed: %v", err)
	}
}

func TestListenSocketReplacesAStaleSocket(t *testing.T) {
	path := filepath.Join(t.TempDir(), "s.sock")
	old, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	old.(*net.UnixListener).SetUnlinkOnClose(false)
	old.Close()

	ln, err := listenSocket(path)
	if err != nil {
		t.Fatalf("listenSocket: %v", err)
	}
	ln.Close()
}
