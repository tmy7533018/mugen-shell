// Package store persists conversations and messages in a local SQLite database.
package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"time"

	_ "modernc.org/sqlite"
)

const (
	settingCurrentConvID = "current_conversation_id"
	maxTitleLen          = 60
)

type Conversation struct {
	ID        int64  `json:"id"`
	Title     string `json:"title"`
	Model     string `json:"model"`
	Thinking  bool   `json:"thinking"`
	CreatedAt int64  `json:"created_at"`
	UpdatedAt int64  `json:"updated_at"`
}

type Message struct {
	// ID is what retry and edit address: both truncate the conversation from
	// one message onward before resending.
	ID      int64  `json:"id"`
	Role    string `json:"role"`
	Content string `json:"content"`
	// Absolute paths; the bytes are read per request, never copied in here.
	Attachments []string `json:"attachments,omitempty"`
	// The turn's tool calls, in the same shape the stream sent them.
	ToolCalls json.RawMessage `json:"tool_calls,omitempty"`
	CreatedAt int64           `json:"created_at"`
}

// Memory is one durable fact about the user. The full list is injected into
// the system prompt each turn.
type Memory struct {
	ID        int64  `json:"id"`
	Content   string `json:"content"`
	CreatedAt int64  `json:"created_at"`
}

type Store struct {
	db   *sql.DB
	path string
}

func Open(path string) (*Store, error) {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("mkdir state: %w", err)
	}
	// `mugen-ai chat` opens this alongside a running serve, and the default is 0.
	db, err := sql.Open("sqlite", path+"?_pragma=foreign_keys(1)&_pragma=journal_mode(WAL)&_pragma=busy_timeout(5000)")
	if err != nil {
		return nil, fmt.Errorf("open sqlite: %w", err)
	}
	db.SetMaxOpenConns(1)
	s := &Store{db: db, path: path}
	if err := s.migrate(); err != nil {
		db.Close()
		return nil, fmt.Errorf("migrate: %w", err)
	}
	s.restrict(dir)
	return s, nil
}

// WAL parks the same data in two sidecar files, so they get config.toml's permissions too.
func (s *Store) restrict(dir string) {
	tighten(dir, 0o700)
	for _, p := range []string{s.path, s.path + "-wal", s.path + "-shm"} {
		tighten(p, 0o600)
	}
}

func tighten(path string, mode os.FileMode) {
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm()&0o077 == 0 {
		return
	}
	_ = os.Chmod(path, mode)
}

func (s *Store) Close() error { return s.db.Close() }

func (s *Store) migrate() error {
	stmts := []string{
		`CREATE TABLE IF NOT EXISTS conversations (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			title TEXT NOT NULL DEFAULT '',
			model TEXT NOT NULL DEFAULT '',
			created_at INTEGER NOT NULL,
			updated_at INTEGER NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS messages (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			conversation_id INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
			role TEXT NOT NULL,
			content TEXT NOT NULL,
			created_at INTEGER NOT NULL
		)`,
		`CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conversation_id, created_at)`,
		`CREATE TABLE IF NOT EXISTS settings (
			key TEXT PRIMARY KEY,
			value TEXT NOT NULL
		)`,
		`CREATE TABLE IF NOT EXISTS memories (
			id INTEGER PRIMARY KEY AUTOINCREMENT,
			content TEXT NOT NULL,
			created_at INTEGER NOT NULL
		)`,
	}
	for _, stmt := range stmts {
		if _, err := s.db.Exec(stmt); err != nil {
			return err
		}
	}
	if err := s.ensureColumn("conversations", "model", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn("conversations", "thinking", "INTEGER NOT NULL DEFAULT 0"); err != nil {
		return err
	}
	if err := s.ensureColumn("messages", "attachments", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	if err := s.ensureColumn("messages", "tool_calls", "TEXT NOT NULL DEFAULT ''"); err != nil {
		return err
	}
	return nil
}

func (s *Store) ensureColumn(table, column, decl string) error {
	rows, err := s.db.Query(fmt.Sprintf("PRAGMA table_info(%s)", table))
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			return err
		}
		if name == column {
			return nil
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	_, err = s.db.Exec(fmt.Sprintf("ALTER TABLE %s ADD COLUMN %s %s", table, column, decl))
	return err
}

func nowUnix() int64 { return time.Now().Unix() }

func (s *Store) AddMemory(content string) (int64, error) {
	res, err := s.db.Exec(`INSERT INTO memories (content, created_at) VALUES (?, ?)`, content, nowUnix())
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func (s *Store) ListMemories() ([]Memory, error) {
	rows, err := s.db.Query(`SELECT id, content, created_at FROM memories ORDER BY id`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Memory
	for rows.Next() {
		var m Memory
		if err := rows.Scan(&m.ID, &m.Content, &m.CreatedAt); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func (s *Store) CountMemories() (int, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM memories`).Scan(&n)
	return n, err
}

// DeleteMemory reports whether a row with that id existed.
func (s *Store) DeleteMemory(id int64) (bool, error) {
	res, err := s.db.Exec(`DELETE FROM memories WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

func (s *Store) DeleteAllMemories() (int64, error) {
	res, err := s.db.Exec(`DELETE FROM memories`)
	if err != nil {
		return 0, err
	}
	return res.RowsAffected()
}

func (s *Store) ListConversations() ([]Conversation, error) {
	rows, err := s.db.Query(`SELECT id, title, model, thinking, created_at, updated_at FROM conversations ORDER BY updated_at DESC`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Conversation
	for rows.Next() {
		var c Conversation
		var thinking int
		if err := rows.Scan(&c.ID, &c.Title, &c.Model, &thinking, &c.CreatedAt, &c.UpdatedAt); err != nil {
			return nil, err
		}
		c.Thinking = thinking != 0
		out = append(out, c)
	}
	return out, rows.Err()
}

func (s *Store) CreateConversation(title, model string, thinking bool) (int64, error) {
	now := nowUnix()
	thinkingInt := 0
	if thinking {
		thinkingInt = 1
	}
	res, err := s.db.Exec(`INSERT INTO conversations (title, model, thinking, created_at, updated_at) VALUES (?, ?, ?, ?, ?)`,
		title, model, thinkingInt, now, now)
	if err != nil {
		return 0, err
	}
	return res.LastInsertId()
}

func (s *Store) GetConversation(id int64) (*Conversation, error) {
	row := s.db.QueryRow(`SELECT id, title, model, thinking, created_at, updated_at FROM conversations WHERE id = ?`, id)
	var c Conversation
	var thinking int
	if err := row.Scan(&c.ID, &c.Title, &c.Model, &thinking, &c.CreatedAt, &c.UpdatedAt); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return nil, nil
		}
		return nil, err
	}
	c.Thinking = thinking != 0
	return &c, nil
}

func (s *Store) UpdateConversationThinking(id int64, thinking bool) error {
	t := 0
	if thinking {
		t = 1
	}
	_, err := s.db.Exec(`UPDATE conversations SET thinking = ? WHERE id = ?`, t, id)
	return err
}

func (s *Store) UpdateConversationModel(id int64, model string) error {
	_, err := s.db.Exec(`UPDATE conversations SET model = ? WHERE id = ?`, model, id)
	return err
}

func (s *Store) UpdateConversationTitle(id int64, title string) error {
	_, err := s.db.Exec(`UPDATE conversations SET title = ? WHERE id = ?`, title, id)
	return err
}

func (s *Store) TouchConversation(id int64) error {
	_, err := s.db.Exec(`UPDATE conversations SET updated_at = ? WHERE id = ?`, nowUnix(), id)
	return err
}

// DeleteConversation reports whether a row existed to delete.
func (s *Store) DeleteConversation(id int64) (bool, error) {
	res, err := s.db.Exec(`DELETE FROM conversations WHERE id = ?`, id)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// DeleteConversationIfEmpty deletes only while no message references it, and reports whether it did.
func (s *Store) DeleteConversationIfEmpty(id int64) (bool, error) {
	res, err := s.db.Exec(
		`DELETE FROM conversations WHERE id = ? AND NOT EXISTS (SELECT 1 FROM messages WHERE conversation_id = ?)`,
		id, id,
	)
	if err != nil {
		return false, err
	}
	n, err := res.RowsAffected()
	return n > 0, err
}

// ConversationCount returns how many conversations are stored.
func (s *Store) ConversationCount() (int, error) {
	var n int
	err := s.db.QueryRow(`SELECT COUNT(*) FROM conversations`).Scan(&n)
	return n, err
}

// DeleteAllConversations removes every conversation; messages cascade. A failed compaction
// only leaves the pages allocated, so it is logged rather than returned.
func (s *Store) DeleteAllConversations() error {
	if _, err := s.db.Exec(`DELETE FROM conversations`); err != nil {
		return err
	}
	if err := s.compact(); err != nil {
		fmt.Fprintf(os.Stderr, "store: compact after clearing history: %v\n", err)
	}
	return nil
}

// Stays in WAL because leaving it fails while `mugen-ai chat` has the database open.
func (s *Store) compact() error {
	if _, err := s.db.Exec(`VACUUM`); err != nil {
		return err
	}
	var busy, walFrames, checkpointed int
	if err := s.db.QueryRow(`PRAGMA wal_checkpoint(TRUNCATE)`).Scan(&busy, &walFrames, &checkpointed); err != nil {
		return err
	}
	if busy != 0 {
		return errors.New("a reader blocked the checkpoint")
	}
	return nil
}

// PruneConversationsOlderThan deletes conversations whose last activity is
// before cutoff (a Unix timestamp) and returns how many were removed.
func (s *Store) PruneConversationsOlderThan(cutoff int64) (int, error) {
	res, err := s.db.Exec(`DELETE FROM conversations WHERE updated_at < ?`, cutoff)
	if err != nil {
		return 0, err
	}
	n, err := res.RowsAffected()
	return int(n), err
}

// Path is the database file's path.
func (s *Store) Path() string { return s.path }

// SizeBytes excludes the -wal and -shm sidecars so the figure doesn't jump as the WAL grows.
func (s *Store) SizeBytes() int64 {
	info, err := os.Stat(s.path)
	if err != nil {
		return 0
	}
	return info.Size()
}

func (s *Store) AppendMessage(convID int64, role, content string, attachments []string, toolCalls string) (int64, error) {
	encoded, err := encodeAttachments(attachments)
	if err != nil {
		return 0, err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	now := nowUnix()
	res, err := tx.Exec(
		`INSERT INTO messages (conversation_id, role, content, attachments, tool_calls, created_at) VALUES (?, ?, ?, ?, ?, ?)`,
		convID, role, content, encoded, toolCalls, now,
	)
	if err != nil {
		return 0, err
	}
	id, err := res.LastInsertId()
	if err != nil {
		return 0, err
	}
	if _, err := tx.Exec(`UPDATE conversations SET updated_at = ? WHERE id = ?`, now, convID); err != nil {
		return 0, err
	}
	return id, tx.Commit()
}

func (s *Store) MessageStamp(convID int64) (count, last int64, err error) {
	err = s.db.QueryRow(`SELECT COUNT(*), COALESCE(MAX(id), 0) FROM messages WHERE conversation_id = ?`, convID).Scan(&count, &last)
	return
}

func (s *Store) ListMessages(convID int64) ([]Message, error) {
	rows, err := s.db.Query(
		`SELECT id, role, content, attachments, tool_calls, created_at FROM messages WHERE conversation_id = ? ORDER BY created_at ASC, id ASC`,
		convID,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Message
	for rows.Next() {
		var m Message
		var attachments, toolCalls string
		if err := rows.Scan(&m.ID, &m.Role, &m.Content, &attachments, &toolCalls, &m.CreatedAt); err != nil {
			return nil, err
		}
		m.Attachments = decodeAttachments(attachments)
		if toolCalls != "" {
			m.ToolCalls = json.RawMessage(toolCalls)
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func encodeAttachments(paths []string) (string, error) {
	if len(paths) == 0 {
		return "", nil
	}
	b, err := json.Marshal(paths)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func decodeAttachments(encoded string) []string {
	if encoded == "" {
		return nil
	}
	var paths []string
	if err := json.Unmarshal([]byte(encoded), &paths); err != nil {
		return nil
	}
	return paths
}

// RemoveMessage drops one message of a conversation, for when a chat fails after
// the user message was already persisted.
func (s *Store) RemoveMessage(convID, msgID int64) error {
	_, err := s.db.Exec(`DELETE FROM messages WHERE id = ? AND conversation_id = ?`, msgID, convID)
	return err
}

// ErrMessageNotInConversation also covers an unknown msgID.
var ErrMessageNotInConversation = errors.New("message does not belong to this conversation")

// TruncateFrom drops msgID and everything after it, returning how many were removed.
// Ids come from one AUTOINCREMENT sequence, so id order matches ListMessages' order.
func (s *Store) TruncateFrom(convID, msgID int64) (int64, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	var owner int64
	switch err := tx.QueryRow(`SELECT conversation_id FROM messages WHERE id = ?`, msgID).Scan(&owner); {
	case errors.Is(err, sql.ErrNoRows):
		return 0, ErrMessageNotInConversation
	case err != nil:
		return 0, err
	case owner != convID:
		return 0, ErrMessageNotInConversation
	}
	res, err := tx.Exec(
		`DELETE FROM messages WHERE conversation_id = ? AND id >= ?`,
		convID, msgID,
	)
	if err != nil {
		return 0, err
	}
	removed, err := res.RowsAffected()
	if err != nil {
		return 0, err
	}
	if _, err := tx.Exec(`UPDATE conversations SET updated_at = ? WHERE id = ?`, nowUnix(), convID); err != nil {
		return 0, err
	}
	if err := tx.Commit(); err != nil {
		return 0, err
	}
	return removed, nil
}

func (s *Store) GetCurrentConversationID() (int64, error) {
	row := s.db.QueryRow(`SELECT value FROM settings WHERE key = ?`, settingCurrentConvID)
	var v string
	if err := row.Scan(&v); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return 0, nil
		}
		return 0, err
	}
	id, err := strconv.ParseInt(v, 10, 64)
	if err != nil {
		return 0, nil
	}
	return id, nil
}

func (s *Store) SetCurrentConversationID(id int64) error {
	_, err := s.db.Exec(
		`INSERT INTO settings (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value`,
		settingCurrentConvID, strconv.FormatInt(id, 10),
	)
	return err
}

func (s *Store) ClearCurrentConversationID() error {
	_, err := s.db.Exec(`DELETE FROM settings WHERE key = ?`, settingCurrentConvID)
	return err
}

// DeriveTitle picks a conversation title from an early user message.
func DeriveTitle(message string) string {
	for i, r := range message {
		if r == '\n' {
			message = message[:i]
			break
		}
	}
	if len([]rune(message)) <= maxTitleLen {
		return message
	}
	rs := []rune(message)
	return string(rs[:maxTitleLen]) + "…"
}
