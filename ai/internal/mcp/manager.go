package mcp

import (
	"context"
	"errors"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

// Bounds initialize + tools/list so a server that never replies can't hang startup.
const handshakeTimeout = 15 * time.Second

var errManagerClosed = errors.New("mcp: shutting down")

// ServerConfig duplicates a subset of the config-file shape so this package stays free
// of an internal/config import. URL selects Streamable HTTP; Command spawns stdio.
type ServerConfig struct {
	Command  string
	Args     []string
	Env      map[string]string
	URL      string
	Disabled bool
	// Trusted servers keep skipping the destructive-tool confirm gate; see resolveDestructive.
	Trusted bool
}

// ServerStatus is the post-startup outcome for one configured server,
// surfaced over the HTTP API so the Settings GUI can show what loaded.
type ServerStatus struct {
	Name      string `json:"name"`
	Connected bool   `json:"connected"`
	ToolCount int    `json:"tool_count"`
	Error     string `json:"error,omitempty"`
	Disabled  bool   `json:"disabled"`
}

// Manager owns the connected MCP clients for the process lifetime. A crashed server is
// re-dialed lazily on next use; mu guards the clients map against those swaps.
type Manager struct {
	mu       sync.Mutex
	clients  map[string]*Client
	configs  map[string]ServerConfig // immutable after Connect; for re-dial
	statuses []ServerStatus
	closed   bool
}

// Connect never fails outright: a server that can't spawn or handshake is recorded with
// its error and skipped, so one broken entry can't stop mugen-ai from starting.
func Connect(ctx context.Context, servers map[string]ServerConfig) *Manager {
	m := &Manager{clients: map[string]*Client{}, configs: servers}

	names := make([]string, 0, len(servers))
	for name := range servers {
		names = append(names, name)
	}
	sort.Strings(names)

	m.statuses = make([]ServerStatus, len(names))
	clients := make([]*Client, len(names))
	var wg sync.WaitGroup
	for i, name := range names {
		wg.Go(func() { m.statuses[i], clients[i] = connectOne(ctx, name, servers[name]) })
	}
	wg.Wait()
	for i, name := range names {
		if clients[i] != nil {
			m.clients[name] = clients[i]
		}
	}
	return m
}

func connectOne(ctx context.Context, name string, sc ServerConfig) (ServerStatus, *Client) {
	st := ServerStatus{Name: name, Disabled: sc.Disabled}
	switch {
	case sc.Disabled:
		// Recorded but not spawned.
	case !ValidServerName(name):
		st.Error = "invalid server name: start with a letter, then use only letters, digits and -"
		fmt.Fprintf(os.Stderr, "mcp[%s]: %s, skipping\n", name, st.Error)
	case sc.Command == "" && sc.URL == "":
		st.Error = "no command or url configured"
		fmt.Fprintf(os.Stderr, "mcp[%s]: %s, skipping\n", name, st.Error)
	default:
		client, err := dial(ctx, name, sc)
		if err != nil {
			st.Error = err.Error()
			fmt.Fprintf(os.Stderr, "mcp[%s]: %v\n", name, err)
			return st, nil
		}
		st.Connected = true
		st.ToolCount = len(client.Tools())
		fmt.Fprintf(os.Stderr, "mcp[%s]: connected (%d tools)\n", name, st.ToolCount)
		return st, client
	}
	return st, nil
}

// ValidServerName reports whether name can prefix every tool as "<name>__<tool>": providers must accept it and CategoryOf must split it back out.
func ValidServerName(name string) bool {
	if name == "" || !isASCIILetter(name[0]) || strings.Contains(name, "__") || strings.HasSuffix(name, "_") {
		return false
	}
	for i := 1; i < len(name); i++ {
		c := name[i]
		if !isASCIILetter(c) && !(c >= '0' && c <= '9') && c != '_' && c != '-' {
			return false
		}
	}
	return true
}

func isASCIILetter(c byte) bool { return c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' }

func dial(ctx context.Context, name string, sc ServerConfig) (*Client, error) {
	var tr transport
	var err error
	if sc.URL != "" {
		tr, err = newHTTPTransport(name, sc.URL)
		if err != nil {
			return nil, err
		}
	} else {
		tr, err = newStdioTransport(name, sc.Command, sc.Args, sc.Env)
		if err != nil {
			return nil, fmt.Errorf("spawn failed: %w", err)
		}
	}
	client := newClient(name, tr, sc.Trusted)

	hctx, cancel := context.WithTimeout(ctx, handshakeTimeout)
	defer cancel()
	if err := client.Initialize(hctx); err != nil {
		client.Close()
		return nil, fmt.Errorf("handshake failed: %w", err)
	}
	if _, err := client.ListTools(hctx); err != nil {
		client.Close()
		return nil, fmt.Errorf("tools/list failed: %w", err)
	}
	return client, nil
}

// Reads the map without the lock, so it is only safe for the one-shot tool
// merge right after Connect, before any re-dial can race it.
func (m *Manager) Clients() map[string]*Client { return m.clients }

// A server that crashed since startup is re-dialed once and the call retried, so a crash
// self-heals instead of failing until mugen-ai restarts. A call the crash may have
// interrupted is not retried unless repeating it is harmless: approval covers one run.
func (m *Manager) Call(ctx context.Context, server, tool string, args map[string]any) (string, error) {
	m.mu.Lock()
	client, closed := m.clients[server], m.closed
	m.mu.Unlock()
	if closed {
		return "", errManagerClosed
	}
	if client == nil {
		return "", fmt.Errorf("mcp server %q is not connected", server)
	}

	closedBefore := client.Closed()
	out, err := client.CallTool(ctx, tool, args)
	if err == nil || !client.Closed() {
		return out, err
	}
	if !closedBefore && !client.repeatIsHarmless(tool, err) {
		return "", fmt.Errorf("mcp server %q went away during %s, which may have run, so it was not repeated: %w", server, tool, err)
	}

	fresh, derr := m.redial(ctx, server)
	if derr != nil {
		return "", fmt.Errorf("mcp server %q crashed; re-dial failed: %w", server, derr)
	}
	return fresh.CallTool(ctx, tool, args)
}

// configs is immutable after Connect; the lock guards the map swap against a concurrent re-dial or Close.
func (m *Manager) redial(ctx context.Context, server string) (*Client, error) {
	sc, ok := m.configs[server]
	if !ok {
		return nil, fmt.Errorf("no configuration for server %q", server)
	}
	m.mu.Lock()
	closed := m.closed
	m.mu.Unlock()
	if closed {
		return nil, errManagerClosed
	}
	client, err := dial(ctx, server, sc)
	if err != nil {
		return nil, err
	}

	m.mu.Lock()
	defer m.mu.Unlock()
	if m.closed {
		client.Close()
		return nil, errManagerClosed
	}
	if existing := m.clients[server]; existing != nil && !existing.Closed() {
		client.Close() // another caller already recovered this server
		return existing, nil
	}
	if old := m.clients[server]; old != nil {
		old.Close()
	}
	m.clients[server] = client
	fmt.Fprintf(os.Stderr, "mcp[%s]: re-dialed after crash (%d tools)\n", server, len(client.Tools()))
	return client, nil
}

// Statuses returns every configured server in name order. Connected state is read live;
// the startup baseline covers servers that never had a live client.
func (m *Manager) Statuses() []ServerStatus {
	m.mu.Lock()
	defer m.mu.Unlock()
	out := make([]ServerStatus, len(m.statuses))
	copy(out, m.statuses)
	for i := range out {
		if out[i].Disabled {
			continue
		}
		c := m.clients[out[i].Name]
		if c == nil {
			continue // startup failure; keep the baseline error
		}
		if c.Closed() {
			out[i].Connected = false
			out[i].Error = "connection lost since startup"
		} else {
			out[i].Connected = true
			out[i].ToolCount = len(c.Tools())
			out[i].Error = ""
		}
	}
	return out
}

// Close terminates every connected server, and later calls fail instead of
// re-dialing. Safe to call on a Manager with no servers.
func (m *Manager) Close() {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.closed = true
	for _, c := range m.clients {
		_ = c.Close()
	}
}
