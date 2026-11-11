package provider

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type Ollama struct {
	host      string
	numCtx    int
	keepAlive string
	http      *http.Client
	// Overridden in tests, which can't wait out the real window.
	stallTimeout time.Duration

	capsMu    sync.Mutex
	capsCache map[string][]string
}

// Past the cold load (covered by the header timeout) a silence this long means generation wedged.
const ollamaStallTimeout = 60 * time.Second

func NewOllama(host string, numCtx int, keepAlive string) *Ollama {
	return &Ollama{
		host:         strings.TrimRight(host, "/"),
		numCtx:       numCtx,
		keepAlive:    keepAlive,
		http:         streamingHTTPClient(),
		stallTimeout: ollamaStallTimeout,
		capsCache:    map[string][]string{},
	}
}

func (o *Ollama) capabilities(ctx context.Context, model string) ([]string, bool) {
	o.capsMu.Lock()
	cached, ok := o.capsCache[model]
	o.capsMu.Unlock()
	if ok {
		return cached, true
	}

	body, err := json.Marshal(map[string]any{"model": model})
	if err != nil {
		return nil, false
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.host+"/api/show", bytes.NewReader(body))
	if err != nil {
		return nil, false
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := o.http.Do(req)
	if err != nil {
		return nil, false
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, false
	}
	var shown struct {
		Capabilities []string `json:"capabilities"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&shown); err != nil {
		return nil, false
	}
	o.capsMu.Lock()
	o.capsCache[model] = shown.Capabilities
	o.capsMu.Unlock()
	return shown.Capabilities, true
}

func (o *Ollama) supportsVision(ctx context.Context, model string) bool {
	caps, ok := o.capabilities(ctx, model)
	return !ok || slices.Contains(caps, "vision")
}

// Only a model that lists capabilities without "completion" is hidden, so an unanswered or old Ollama hides nothing.
func (o *Ollama) cannotChat(ctx context.Context, model string) bool {
	caps, ok := o.capabilities(ctx, model)
	return ok && len(caps) > 0 && !slices.Contains(caps, "completion")
}

func (o *Ollama) Name() string { return "ollama" }

func (o *Ollama) Ping(ctx context.Context) bool {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, o.host+"/api/tags", nil)
	if err != nil {
		return false
	}
	resp, err := o.http.Do(req)
	if err != nil {
		return false
	}
	resp.Body.Close()
	return resp.StatusCode == http.StatusOK
}

type ollamaToolCall struct {
	Function struct {
		Name      string         `json:"name"`
		Arguments map[string]any `json:"arguments"`
	} `json:"function"`
}

func (o *Ollama) Chat(ctx context.Context, model string, messages []Message, opts ChatOptions, fn func(ChatChunk) error) error {
	// Unlike OpenAI, ollama wants tool results as plain {role:"tool", content} with no id.
	msgs := make([]map[string]any, 0, len(messages))
	lastUser := -1
	for i, m := range messages {
		if m.Role == "user" {
			lastUser = i
		}
	}
	for i, m := range messages {
		msg := map[string]any{
			"role":    m.Role,
			"content": m.Content,
		}
		if len(m.Images) > 0 {
			switch {
			case o.supportsVision(ctx, model):
				data := make([]string, len(m.Images))
				for j, img := range m.Images {
					data[j] = img.Data
				}
				msg["images"] = data
			case i == lastUser:
				return fmt.Errorf("%s cannot read images — switch to a vision model", model)
			default:
				placeholder := fmt.Sprintf("[image omitted: %s cannot see images]", model)
				if m.Content != "" {
					placeholder = m.Content + "\n" + placeholder
				}
				msg["content"] = placeholder
			}
		}
		if len(m.ToolCalls) > 0 {
			calls := make([]map[string]any, 0, len(m.ToolCalls))
			for _, tc := range m.ToolCalls {
				calls = append(calls, map[string]any{
					"function": map[string]any{
						"name":      tc.Name,
						"arguments": tc.Arguments,
					},
				})
			}
			msg["tool_calls"] = calls
		}
		msgs = append(msgs, msg)
	}

	payload := map[string]any{
		"model":    model,
		"messages": msgs,
		"stream":   true,
		"think":    opts.Thinking,
	}
	if tw := toolsAsOpenAI(opts.Tools); len(tw) > 0 {
		payload["tools"] = tw
	}
	// Ollama's 4k num_ctx default truncates our tools + prompt + history silently.
	if o.numCtx > 0 {
		payload["options"] = map[string]any{"num_ctx": o.numCtx}
	}
	// The default 5m unload makes the first reply after an idle stretch pay a cold load.
	if o.keepAlive != "" {
		payload["keep_alive"] = o.keepAlive
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return err
	}

	ctx, cancel := context.WithCancel(ctx)
	defer cancel()

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.host+"/api/chat", bytes.NewReader(body))
	if err != nil {
		return err
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := o.http.Do(req)
	if err != nil {
		return fmt.Errorf("ollama unreachable: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		bodyStr := string(bodyBytes)
		// Ollama 400s think:true on a model without the thinking capability instead of ignoring it.
		if resp.StatusCode == http.StatusBadRequest &&
			strings.Contains(bodyStr, "does not support thinking") &&
			opts.Thinking {
			fmt.Fprintf(os.Stderr, "ollama: %s rejected the thinking request, retrying without it: %s\n",
				model, strings.TrimSpace(bodyStr))
			retry := opts
			retry.Thinking = false
			resp.Body.Close()
			return o.Chat(ctx, model, messages, retry, fn)
		}
		// Older / smaller models reject tools with a 400; retry without them so chat still works.
		if resp.StatusCode == http.StatusBadRequest &&
			strings.Contains(bodyStr, "does not support tools") &&
			len(opts.Tools) > 0 {
			retry := opts
			retry.Tools = nil
			// The deferred close would otherwise hold this connection for the whole retry.
			resp.Body.Close()
			return o.Chat(ctx, model, messages, retry, fn)
		}
		return fmt.Errorf("ollama returned status %d: %s", resp.StatusCode, strings.TrimSpace(bodyStr))
	}

	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 64*1024), 10*1024*1024)

	// Armed only after the retry-without-tools branch: a live timer would cancel the retry.
	var stalled atomic.Bool
	stall := time.AfterFunc(o.stallTimeout, func() {
		stalled.Store(true)
		cancel()
	})
	defer stall.Stop()

	var toolCalls []ToolCall
	var thinkingBuf strings.Builder
	finished := false
	for scanner.Scan() {
		stall.Reset(o.stallTimeout)
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		var raw struct {
			Message struct {
				Content   string           `json:"content"`
				Thinking  string           `json:"thinking"`
				ToolCalls []ollamaToolCall `json:"tool_calls,omitempty"`
			} `json:"message"`
			Done       bool   `json:"done"`
			DoneReason string `json:"done_reason"`
		}
		if err := json.Unmarshal(line, &raw); err != nil {
			continue
		}

		// Ollama streams tool calls ahead of the done chunk, which carries none — accumulate here.
		for _, tc := range raw.Message.ToolCalls {
			toolCalls = append(toolCalls, ToolCall{
				ID:        fmt.Sprintf("call_%d_%d", time.Now().UnixNano(), len(toolCalls)),
				Name:      tc.Function.Name,
				Arguments: tc.Function.Arguments,
			})
		}

		thinkingBuf.WriteString(raw.Message.Thinking)

		cutOff := raw.Done && raw.DoneReason == "length"
		chunk := ChatChunk{Content: raw.Message.Content, ThinkingDelta: raw.Message.Thinking, Done: raw.Done && !cutOff}
		if chunk.Done {
			chunk.ToolCalls = toolCalls
			chunk.Thinking = thinkingBuf.String()
		}
		if err := fn(chunk); err != nil {
			return err
		}
		if cutOff {
			return truncatedStream("ollama")
		}
		if raw.Done {
			finished = true
			break
		}
	}
	if err := scanner.Err(); err != nil {
		// Without this the caller sees only "context canceled", which a disconnect also looks like.
		if stalled.Load() {
			return fmt.Errorf("ollama stopped sending output for %s", o.stallTimeout)
		}
		return err
	}
	if !finished {
		return truncatedStream("ollama")
	}
	return nil
}

// Embed returns one embedding vector per input text. Not part of the Provider
// interface.
func (o *Ollama) Embed(ctx context.Context, model string, input []string) ([][]float32, error) {
	body, err := json.Marshal(map[string]any{"model": model, "input": input})
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, o.host+"/api/embed", bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")

	resp, err := o.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("ollama unreachable: %w", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		return nil, fmt.Errorf("ollama embed returned status %d: %s", resp.StatusCode, strings.TrimSpace(string(bodyBytes)))
	}
	var out struct {
		Embeddings [][]float32 `json:"embeddings"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
		return nil, err
	}
	if len(out.Embeddings) != len(input) {
		return nil, fmt.Errorf("ollama embed returned %d vectors for %d inputs", len(out.Embeddings), len(input))
	}
	return out.Embeddings, nil
}

func (o *Ollama) Models(ctx context.Context) ([]string, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, o.host+"/api/tags", nil)
	if err != nil {
		return nil, err
	}

	resp, err := o.http.Do(req)
	if err != nil {
		return nil, fmt.Errorf("ollama unreachable: %w", err)
	}
	defer resp.Body.Close()

	var result struct {
		Models []struct {
			Name string `json:"name"`
		} `json:"models"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&result); err != nil {
		return nil, err
	}

	hidden := make([]bool, len(result.Models))
	var wg sync.WaitGroup
	for i, m := range result.Models {
		wg.Go(func() { hidden[i] = o.cannotChat(ctx, m.Name) })
	}
	wg.Wait()

	names := make([]string, 0, len(result.Models))
	for i, m := range result.Models {
		if !hidden[i] {
			names = append(names, m.Name)
		}
	}
	return names, nil
}
