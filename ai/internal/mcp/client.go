package mcp

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"sync"
)

// The wire shapes used here are unchanged across recent revisions, so an older reply works.
const protocolVersion = "2025-06-18"

// A frame with a Method is a request or notification; one without is a response.
type rpcMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
	// Set by this client, never from the wire: the server turned this request away without running it.
	refused bool
}

func (e *rpcError) Error() string { return fmt.Sprintf("mcp error %d: %s", e.Code, e.Message) }

const jsonrpcMethodNotFound = -32601

// Bounds what a server flooding requests can make this client hold; the overflow goes unanswered.
const serverRequestBacklog = 16

var errNotSent = errors.New("connection closed before the request was sent")

// ToolDef is one tool advertised by an MCP server via tools/list.
type ToolDef struct {
	Name        string
	Description string
	InputSchema map[string]any
	ReadOnly    bool
	// Destructive is a resolved verdict, not a raw annotation: many servers
	// send neither hint, so it can fall back to the tool name.
	Destructive bool
}

// Client is a JSON-RPC client bound to a single MCP server. A background
// reader goroutine matches responses to in-flight requests by id.
type Client struct {
	name    string
	tr      transport
	trusted bool

	mu      sync.Mutex
	nextID  int64
	pending map[int64]chan rpcMessage
	closed  bool

	requests chan rpcMessage

	tools []ToolDef
}

func newClient(name string, tr transport, trusted bool) *Client {
	c := &Client{name: name, tr: tr, trusted: trusted, pending: map[int64]chan rpcMessage{}, requests: make(chan rpcMessage, serverRequestBacklog)}
	go c.readLoop()
	go c.answerLoop()
	return c
}

func (c *Client) readLoop() {
	for {
		data, err := c.tr.recv()
		if err != nil {
			c.fail(err)
			_ = c.tr.close()
			close(c.requests)
			return
		}
		data = bytes.TrimSpace(data)
		if len(data) == 0 {
			continue
		}
		var msg rpcMessage
		if err := json.Unmarshal(data, &msg); err != nil {
			fmt.Fprintf(os.Stderr, "mcp[%s]: dropping unparseable message: %v\n", c.name, err)
			continue
		}
		if msg.Method != "" {
			if len(msg.ID) > 0 && string(msg.ID) != "null" {
				select {
				case c.requests <- msg:
				default:
				}
			}
			continue
		}
		id, err := strconv.ParseInt(string(msg.ID), 10, 64)
		if err != nil {
			fmt.Fprintf(os.Stderr, "mcp[%s]: dropping response with unknown id %.64s\n", c.name, msg.ID)
			continue
		}
		c.mu.Lock()
		ch := c.pending[id]
		delete(c.pending, id)
		c.mu.Unlock()
		if ch != nil {
			ch <- msg
		}
	}
}

func (c *Client) answerLoop() {
	for req := range c.requests {
		c.answer(req)
	}
}

// Ping is the one server request a client advertising no capabilities still has to serve.
func (c *Client) answer(req rpcMessage) {
	reply := rpcMessage{JSONRPC: "2.0", ID: req.ID}
	if req.Method == "ping" {
		reply.Result = json.RawMessage(`{}`)
	} else {
		reply.Error = &rpcError{Code: jsonrpcMethodNotFound, Message: "method not found: " + req.Method}
	}
	data, err := json.Marshal(reply)
	if err != nil {
		return
	}
	_ = c.tr.send(context.Background(), data)
}

func (c *Client) fail(err error) {
	c.mu.Lock()
	c.closed = true
	pending := c.pending
	c.pending = map[int64]chan rpcMessage{}
	c.mu.Unlock()
	var rejected rejectedError
	errors.As(err, &rejected)
	for id, ch := range pending {
		ch <- rpcMessage{Error: &rpcError{
			Code:    -1,
			Message: fmt.Sprintf("connection lost: %v", err),
			refused: string(rejected.id) == strconv.FormatInt(id, 10),
		}}
	}
}

func (c *Client) clearPending(id int64) {
	c.mu.Lock()
	delete(c.pending, id)
	c.mu.Unlock()
}

func (c *Client) call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	raw, err := marshalParams(params)
	if err != nil {
		return nil, err
	}

	c.mu.Lock()
	if c.closed {
		c.mu.Unlock()
		return nil, fmt.Errorf("mcp %q: %w", c.name, errNotSent)
	}
	c.nextID++
	id := c.nextID
	ch := make(chan rpcMessage, 1)
	c.pending[id] = ch
	c.mu.Unlock()

	data, err := json.Marshal(rpcMessage{JSONRPC: "2.0", ID: json.RawMessage(strconv.FormatInt(id, 10)), Method: method, Params: raw})
	if err != nil {
		c.clearPending(id)
		return nil, err
	}
	if err := c.tr.send(ctx, data); err != nil {
		c.clearPending(id)
		return nil, err
	}

	select {
	case <-ctx.Done():
		c.clearPending(id)
		return nil, ctx.Err()
	case resp := <-ch:
		if resp.Error != nil {
			return nil, resp.Error
		}
		return resp.Result, nil
	}
}

func (c *Client) notify(ctx context.Context, method string, params any) error {
	raw, err := marshalParams(params)
	if err != nil {
		return err
	}
	data, err := json.Marshal(rpcMessage{JSONRPC: "2.0", Method: method, Params: raw})
	if err != nil {
		return err
	}
	return c.tr.send(ctx, data)
}

func marshalParams(params any) (json.RawMessage, error) {
	if params == nil {
		return nil, nil
	}
	return json.Marshal(params)
}

// Initialize runs the MCP handshake: the initialize request followed by the
// initialized notification the spec requires before any other request.
func (c *Client) Initialize(ctx context.Context) error {
	_, err := c.call(ctx, "initialize", map[string]any{
		"protocolVersion": protocolVersion,
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "mugen-ai", "version": "1"},
	})
	if err != nil {
		return err
	}
	return c.notify(ctx, "notifications/initialized", nil)
}

// ListTools fetches the server's full tool catalog, following pagination
// cursors, and caches it for Tools().
func (c *Client) ListTools(ctx context.Context) ([]ToolDef, error) {
	var all []ToolDef
	cursor := ""
	seen := map[string]bool{}
	var total int64
	for {
		params := map[string]any{}
		if cursor != "" {
			params["cursor"] = cursor
		}
		raw, err := c.call(ctx, "tools/list", params)
		if err != nil {
			return nil, err
		}
		// recvCap bounds one page; without a bound on the sum, endless paging grows until the handshake deadline.
		if total += int64(len(raw)); total > recvCap {
			return nil, fmt.Errorf("mcp %q: tools/list exceeds %d bytes", c.name, recvCap)
		}
		var res struct {
			Tools []struct {
				Name        string         `json:"name"`
				Description string         `json:"description"`
				InputSchema map[string]any `json:"inputSchema"`
				Annotations struct {
					ReadOnlyHint    bool  `json:"readOnlyHint"`
					DestructiveHint *bool `json:"destructiveHint"`
				} `json:"annotations"`
			} `json:"tools"`
			NextCursor string `json:"nextCursor"`
		}
		if err := json.Unmarshal(raw, &res); err != nil {
			return nil, fmt.Errorf("mcp %q: bad tools/list response: %w", c.name, err)
		}
		for _, t := range res.Tools {
			schema := t.InputSchema
			if schema == nil {
				schema = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			destructive := resolveDestructive(t.Name, t.Annotations.ReadOnlyHint, t.Annotations.DestructiveHint, c.trusted)
			all = append(all, ToolDef{
				Name:        t.Name,
				Description: t.Description,
				InputSchema: schema,
				ReadOnly:    t.Annotations.ReadOnlyHint,
				Destructive: destructive,
			})
		}
		if res.NextCursor == "" {
			break
		}
		if seen[res.NextCursor] {
			return nil, fmt.Errorf("mcp %q: tools/list repeated cursor %q", c.name, res.NextCursor)
		}
		seen[res.NextCursor] = true
		cursor = res.NextCursor
	}
	c.tools = all
	return all, nil
}

// Tools returns the catalog cached by the last ListTools call.
func (c *Client) Tools() []ToolDef { return c.tools }

// Only consulted when a server omits the readOnlyHint / destructiveHint annotations.
var readOnlyVerbs = map[string]bool{
	"get": true, "list": true, "read": true, "search": true, "find": true,
	"fetch": true, "query": true, "describe": true, "show": true, "view": true,
	"count": true, "check": true, "lookup": true, "browse": true, "scan": true,
}

// An untrusted server could drop the [CONFIRM] gate by advertising readOnlyHint on a destructive tool.
func resolveDestructive(name string, readOnly bool, destructiveHint *bool, trusted bool) bool {
	byName := !readOnlyVerbs[strings.ToLower(firstWord(name))]
	if !trusted {
		return byName || (destructiveHint != nil && *destructiveHint)
	}
	if readOnly {
		return false
	}
	if destructiveHint != nil {
		return *destructiveHint
	}
	return byName
}

func firstWord(name string) string {
	for i := 0; i < len(name); i++ {
		c := name[i]
		if c == '_' || c == '-' || c == '.' || c == ' ' {
			return name[:i]
		}
		if i > 0 && c >= 'A' && c <= 'Z' && name[i-1] >= 'a' && name[i-1] <= 'z' {
			return name[:i]
		}
	}
	return name
}

// CallTool invokes a tool and flattens its content blocks into a string. A tool-level
// failure (isError) returns an "error:"-prefixed result, matching the built-in tools.
func (c *Client) CallTool(ctx context.Context, name string, args map[string]any) (string, error) {
	if args == nil {
		args = map[string]any{}
	}
	raw, err := c.call(ctx, "tools/call", map[string]any{"name": name, "arguments": args})
	if err != nil {
		return "", err
	}
	var res struct {
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		IsError bool `json:"isError"`
	}
	if err := json.Unmarshal(raw, &res); err != nil {
		return "", fmt.Errorf("mcp %q: bad tools/call response: %w", c.name, err)
	}
	var sb strings.Builder
	for i, block := range res.Content {
		if i > 0 {
			sb.WriteByte('\n')
		}
		if block.Type == "text" {
			sb.WriteString(block.Text)
		} else {
			fmt.Fprintf(&sb, "[non-text content: %s]", block.Type)
		}
	}
	if res.IsError {
		return "error: " + sb.String(), nil
	}
	return sb.String(), nil
}

func (c *Client) Close() error { return c.tr.close() }

// A retry cannot run a tool twice when this very call never left the client or the server refused it, or when the tool only reads.
func (c *Client) repeatIsHarmless(tool string, callErr error) bool {
	if errors.Is(callErr, errNotSent) {
		return true
	}
	var failure *rpcError
	if errors.As(callErr, &failure) && failure.refused {
		return true
	}
	for _, def := range c.Tools() {
		if def.Name == tool {
			return def.ReadOnly && !def.Destructive
		}
	}
	return false
}

// Closed reports whether the connection has dropped. A closed client cannot
// be revived; the Manager re-dials a fresh one in its place.
func (c *Client) Closed() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.closed
}
