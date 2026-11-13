package history

import (
	"encoding/json"
	"fmt"
	"strings"
	"sync"

	"github.com/tmy7533018/mugen-ai/internal/attach"
	"github.com/tmy7533018/mugen-ai/internal/provider"
	"github.com/tmy7533018/mugen-ai/internal/store"
)

const defaultMaxMessages = 100

// MarkInterrupted tags a cut-off reply, even an empty one, so it does not read back as complete.
func MarkInterrupted(reply string) string {
	if text := strings.TrimRight(reply, "\n"); text != "" {
		return text + "\n\n[interrupted]"
	}
	return "[interrupted]"
}

type History struct {
	mu           sync.Mutex
	store        *store.Store
	convID       int64
	convModel    string
	convThinking bool
	// Another process (the CLI) appends to the same store, so Switch compares this against it.
	lastMsgID int64
	msgCount  int64
	messages  []provider.Message
	system    string
	max       int
	maxTokens int
}

// New builds the history layer. maxTokens caps the estimated token footprint
// per turn (0 = uncapped); the message-count cap applies regardless.
func New(s *store.Store, systemPrompt string, maxTokens int) (*History, error) {
	h := &History{store: s, system: systemPrompt, max: defaultMaxMessages, maxTokens: maxTokens}
	if err := h.loadCurrent(); err != nil {
		return nil, fmt.Errorf("load current conversation: %w", err)
	}
	return h, nil
}

// Deliberately overshoots: English is ~4 bytes/token and Japanese ~3, so 3 stays inside.
func estimateTokens(s string) int {
	return len(s)/3 + 1
}

// Roughly what a full-frame image costs on the providers that bill for one.
const imageTokens = 1600

func messageTokens(m provider.Message) int {
	n := estimateTokens(m.Content) + len(m.Images)*imageTokens
	for _, tc := range m.ToolCalls {
		args, _ := json.Marshal(tc.Arguments)
		n += estimateTokens(tc.Name) + estimateTokens(string(args))
	}
	return n
}

func expandStored(stored []store.Message, loadAttachments func([]string) attach.Attachments) (msgs []provider.Message, rowStarts []int) {
	rowStarts = make([]int, len(stored))
	for i, m := range stored {
		rowStarts[i] = len(msgs)
		att := loadAttachments(m.Attachments)
		msgs = append(msgs, expandRow(m.ID, m.Role, m.Content, m.ToolCalls, att)...)
	}
	return msgs, rowStarts
}

func (h *History) loadCurrent() error {
	id, err := h.store.GetCurrentConversationID()
	if err != nil {
		return err
	}
	if id == 0 {
		return nil
	}
	conv, err := h.store.GetConversation(id)
	if err != nil {
		return err
	}
	if conv == nil {
		// Stale pointer to a deleted conversation.
		return h.store.ClearCurrentConversationID()
	}
	return h.switchLocked(id)
}

func (h *History) switchLocked(id int64) error {
	if id == 0 {
		h.convID = 0
		h.convModel = ""
		h.convThinking = false
		h.lastMsgID = 0
		h.msgCount = 0
		h.messages = nil
		return nil
	}
	conv, err := h.store.GetConversation(id)
	if err != nil {
		return err
	}
	msgs, err := h.store.ListMessages(id)
	if err != nil {
		return err
	}
	h.convID = id
	if conv != nil {
		h.convModel = conv.Model
		h.convThinking = conv.Thinking
	} else {
		h.convModel = ""
		h.convThinking = false
	}
	h.lastMsgID = 0
	h.msgCount = int64(len(msgs))
	for _, m := range msgs {
		h.lastMsgID = max(h.lastMsgID, m.ID)
	}
	expanded, _ := expandStored(msgs, attach.LoadBestEffort)
	h.messages = append(h.messages[:0], expanded...)
	h.truncateLocked()
	return nil
}

func (h *History) ConvID() int64 {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.convID
}

// ConvModel returns the model bound to the current conversation, or "".
func (h *History) ConvModel() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.convModel
}

// ConvThinking returns the thinking flag bound to the current conversation.
func (h *History) ConvThinking() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.convThinking
}

// SetConvThinking updates the thinking flag for the current conversation.
func (h *History) SetConvThinking(thinking bool) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.convID == 0 {
		h.convThinking = thinking
		return nil
	}
	if err := h.store.UpdateConversationThinking(h.convID, thinking); err != nil {
		return err
	}
	h.convThinking = thinking
	return nil
}

// SetConvModel rebinds the current conversation to a different model.
func (h *History) SetConvModel(model string) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.convID == 0 {
		h.convModel = model
		return nil
	}
	if err := h.store.UpdateConversationModel(h.convID, model); err != nil {
		return err
	}
	h.convModel = model
	return nil
}

func (h *History) Switch(id int64) error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if id == h.convID {
		if id == 0 {
			return nil
		}
		count, last, err := h.store.MessageStamp(id)
		if err != nil {
			return err
		}
		if last == h.lastMsgID && count == h.msgCount {
			return nil
		}
	}
	if id != 0 {
		conv, err := h.store.GetConversation(id)
		if err != nil {
			return err
		}
		if conv == nil {
			return fmt.Errorf("conversation %d not found", id)
		}
	}
	if err := h.switchLocked(id); err != nil {
		return err
	}
	if id == 0 {
		return h.store.ClearCurrentConversationID()
	}
	return h.store.SetCurrentConversationID(id)
}

func (h *History) Add(role, content, model string, thinking bool) (int64, error) {
	return h.AddWithAttachments(role, content, model, thinking, nil, attach.Attachments{})
}

// AddWithAttachments takes what the caller already decoded from the paths, and returns the new row's id.
func (h *History) AddWithAttachments(role, content, model string, thinking bool, paths []string, att attach.Attachments) (int64, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.convID == 0 {
		title := ""
		if role == "user" {
			title = store.DeriveTitle(content)
		}
		id, err := h.store.CreateConversation(title, model, thinking)
		if err != nil {
			return 0, err
		}
		if err := h.store.SetCurrentConversationID(id); err != nil {
			return 0, err
		}
		h.convID = id
		h.convModel = model
		h.convThinking = thinking
	} else if role == "user" {
		conv, err := h.store.GetConversation(h.convID)
		if err == nil && conv != nil && conv.Title == "" {
			_ = h.store.UpdateConversationTitle(h.convID, store.DeriveTitle(content))
		}
	}
	msgID, err := h.store.AppendMessage(h.convID, role, content, paths, "")
	if err != nil {
		return 0, err
	}
	h.lastMsgID = msgID
	h.msgCount++
	h.messages = append(h.messages, provider.Message{
		Role:    role,
		Content: att.Prompt(content),
		Images:  att.Images,
	})
	h.truncateLocked()
	return msgID, nil
}

// AddAssistantTo targets a conversation explicitly so a long streaming turn lands where it started.
func (h *History) AddAssistantTo(convID int64, content, toolCalls string) error {
	if convID == 0 {
		return nil
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	msgID, err := h.store.AppendMessage(convID, "assistant", content, nil, toolCalls)
	if err != nil {
		return err
	}
	if convID == h.convID {
		h.lastMsgID = msgID
		h.msgCount++
		h.messages = append(h.messages, expandRow(msgID, "assistant", content, []byte(toolCalls), attach.Attachments{})...)
		h.truncateLocked()
	}
	return nil
}

// RemoveMessage rolls back the user message of a turn that failed before any side effect.
func (h *History) RemoveMessage(convID, msgID int64) {
	if convID == 0 || msgID == 0 {
		return
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := h.store.RemoveMessage(convID, msgID); err != nil {
		return
	}
	if convID == h.convID {
		_ = h.switchLocked(convID)
	}
}

// TruncateFrom drops msgID and everything after it — how retry and edit rewind before
// resending. Reloads the in-memory copy so the next turn uses the shortened history.
func (h *History) TruncateFrom(convID, msgID int64) (int64, error) {
	if convID == 0 || msgID == 0 {
		return 0, nil
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	removed, err := h.store.TruncateFrom(convID, msgID)
	if err != nil {
		return 0, err
	}
	if convID == h.convID {
		if err := h.switchLocked(convID); err != nil {
			return removed, err
		}
	}
	return removed, nil
}

func (h *History) Messages() []provider.Message {
	h.mu.Lock()
	defer h.mu.Unlock()
	result := make([]provider.Message, 0, len(h.messages)+1)
	if h.system != "" {
		result = append(result, provider.Message{Role: "system", Content: h.system})
	}
	return append(result, h.messages...)
}

func (h *History) SetSystem(prompt string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.system = prompt
}

// NewConversation creates a fresh conversation, makes it current, and clears the cache.
func (h *History) NewConversation(model string, thinking bool) (int64, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	id, err := h.store.CreateConversation("", model, thinking)
	if err != nil {
		return 0, err
	}
	if err := h.store.SetCurrentConversationID(id); err != nil {
		return 0, err
	}
	h.convID = id
	h.convModel = model
	h.convThinking = thinking
	h.lastMsgID = 0
	h.msgCount = 0
	h.messages = h.messages[:0]
	return id, nil
}

// DeleteConversation removes a conversation and reports whether it existed; if it
// was current, falls back to the most recent remaining one (or no current at all).
func (h *History) DeleteConversation(id int64) (bool, error) {
	h.mu.Lock()
	defer h.mu.Unlock()
	deleted, err := h.store.DeleteConversation(id)
	if err != nil {
		return false, err
	}
	if h.convID != id {
		return deleted, nil
	}
	convs, err := h.store.ListConversations()
	if err != nil {
		return deleted, err
	}
	var newID int64
	if len(convs) > 0 {
		newID = convs[0].ID
	}
	if err := h.switchLocked(newID); err != nil {
		return deleted, err
	}
	if newID == 0 {
		return deleted, h.store.ClearCurrentConversationID()
	}
	return deleted, h.store.SetCurrentConversationID(newID)
}

// RestartIfGone starts a new conversation when another process deleted the current one, and reports whether it did.
func (h *History) RestartIfGone(model string, thinking bool) (bool, error) {
	h.mu.Lock()
	id := h.convID
	h.mu.Unlock()
	if id == 0 {
		return false, nil
	}
	conv, err := h.store.GetConversation(id)
	if err != nil || conv != nil {
		return false, err
	}
	_, err = h.NewConversation(model, thinking)
	return err == nil, err
}

// DeleteConversationIfEmpty drops a conversation with no messages; unlike DeleteConversation, deleting the current one leaves none current.
func (h *History) DeleteConversationIfEmpty(id int64) (bool, error) {
	if id == 0 {
		return false, nil
	}
	h.mu.Lock()
	defer h.mu.Unlock()
	deleted, err := h.store.DeleteConversationIfEmpty(id)
	if err != nil || !deleted || h.convID != id {
		return deleted, err
	}
	if err := h.switchLocked(0); err != nil {
		return true, err
	}
	return true, h.store.ClearCurrentConversationID()
}

// DeleteAll removes every conversation and resets the current pointer, so the
// next message starts a fresh conversation.
func (h *History) DeleteAll() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if err := h.store.DeleteAllConversations(); err != nil {
		return err
	}
	if err := h.switchLocked(0); err != nil {
		return err
	}
	return h.store.ClearCurrentConversationID()
}

// Every stage drops from the front, so the window sent to the model is a suffix.
func dropCount(msgs []provider.Message, max, maxTokens int) int {
	keep := lastAnsweredTurn(msgs)
	drop := 0
	if max > 0 && len(msgs) > max {
		drop = min(len(msgs)-max, keep)
	}
	if maxTokens > 0 {
		total := 0
		for i := drop; i < len(msgs); i++ {
			total += messageTokens(msgs[i])
		}
		for total > maxTokens && drop < keep {
			total -= messageTokens(msgs[drop])
			drop++
		}
	}
	// Anthropic rejects an opening assistant message, and a user start keeps every tool result with its call.
	for drop < len(msgs) && msgs[drop].Role != "user" {
		drop++
	}
	return drop
}

// The latest exchange that got a reply always stays, however large, so a follow-up can still refer to it.
func lastAnsweredTurn(msgs []provider.Message) int {
	answered := false
	for i := len(msgs) - 1; i >= 0; i-- {
		switch msgs[i].Role {
		case "assistant":
			answered = true
		case "user":
			if answered {
				return i
			}
		}
	}
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" {
			return i
		}
	}
	return len(msgs)
}

// ContextDropped counts the stored messages that fall outside that window.
func (h *History) ContextDropped(convID int64) (int, error) {
	if convID == 0 {
		return 0, nil
	}
	stored, err := h.store.ListMessages(convID)
	if err != nil {
		return 0, err
	}
	msgs, rowStarts := expandStored(stored, attach.PeekBestEffort)
	h.mu.Lock()
	defer h.mu.Unlock()
	drop := dropCount(msgs, h.max, h.maxTokens)
	rows := 0
	for _, start := range rowStarts {
		if start < drop {
			rows++
		}
	}
	return rows, nil
}

func (h *History) truncateLocked() {
	if drop := dropCount(h.messages, h.max, h.maxTokens); drop > 0 {
		h.messages = h.messages[drop:]
	}
}
