package calendar

import (
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

// All-day events have no minute to match, so they fire once the morning is up.
const allDayFireTime = "08:00"

// A run after suspend still fires what the sleep crossed, without unloading a whole morning at once.
const missedEventGrace = 30 * time.Minute

const firedRetention = 7 * 24 * time.Hour

func stateHome() string {
	if dir := os.Getenv("XDG_STATE_HOME"); dir != "" {
		return dir
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ".local/state"
	}
	return filepath.Join(home, ".local", "state")
}

func firedPath() string {
	return filepath.Join(stateHome(), "mugen-shell", "notified.json")
}

type firedState struct {
	Fired []string `json:"fired"`
}

// Notify fires a desktop notification for each of today's events whose moment
// has come, and records them so a later run does not repeat one.
func Notify(now time.Time) error {
	tighten(filepath.Dir(firedPath()), 0o700)
	tighten(firedPath(), 0o600)

	fired := loadFired()

	store, err := Open("")
	if err != nil {
		return fmt.Errorf("open calendar: %w", err)
	}
	defer store.Close()

	events, err := store.notifyCandidates(now.Add(-missedEventGrace), now)
	if err != nil {
		return fmt.Errorf("list due events: %w", err)
	}

	var added []string
	for _, e := range events {
		if e.ID == "" || e.Title == "" {
			continue
		}
		dayKey := e.Date + ":" + e.ID
		key := dayKey
		if e.Time != "" {
			key += ":" + e.Time
		}
		if fired[key] {
			continue
		}

		var body string
		switch {
		case e.Time != "" && e.dueAt(now):
			body = e.Time + " — " + e.Title
		case e.Time == "" && e.allDayDueAt(now):
			body = "Today — " + e.Title
		default:
			continue
		}
		// The login catch-up runs before the shell serves notifications, so a failure stays due for the next run.
		if send("Mugen Calendar", body) {
			added = append(added, dayKey, key)
		}
	}

	if len(added) == 0 {
		return nil
	}
	for _, key := range added {
		fired[key] = true
	}
	return saveFired(pruneFired(fired, now))
}

type notifyCandidate struct {
	Event
	lastWritten int64
}

func (s *Store) notifyCandidates(from, to time.Time) ([]notifyCandidate, error) {
	rows, err := s.db.Query("SELECT id, date, time, title, MAX(created_at, modified_at) FROM events WHERE date >= ? AND date <= ? "+orderClause,
		from.Format("2006-01-02"), to.Format("2006-01-02"))
	if err != nil {
		return nil, err
	}
	defer rows.Close()

	var out []notifyCandidate
	for rows.Next() {
		var c notifyCandidate
		if err := rows.Scan(&c.ID, &c.Date, &c.Time, &c.Title, &c.lastWritten); err != nil {
			return nil, err
		}
		out = append(out, c)
	}
	return out, rows.Err()
}

func (c notifyCandidate) dueAt(now time.Time) bool {
	due, ok := c.moment(c.Time, now.Location())
	return ok && !now.Before(due) && now.Sub(due) <= missedEventGrace && c.pendingAt(due)
}

// No grace limit, only the same day: an afternoon boot still announces an all-day event.
func (c notifyCandidate) allDayDueAt(now time.Time) bool {
	due, ok := c.moment(allDayFireTime, now.Location())
	return ok && c.Date == now.Format("2006-01-02") && !now.Before(due) && c.pendingAt(due)
}

func (c notifyCandidate) moment(hm string, loc *time.Location) (time.Time, bool) {
	t, err := time.ParseInLocation("2006-01-02 15:04", c.Date+" "+hm, loc)
	return t, err == nil
}

// An event written after its own minute was never pending, so there is nothing to announce.
func (c notifyCandidate) pendingAt(due time.Time) bool {
	return c.lastWritten < due.Add(time.Minute).Unix()
}

// Reported to the journal: a silent failure here is a notification the user never learns was due.
func send(summary, body string) bool {
	out, err := exec.Command("notify-send", "-a", "mugen-shell",
		"-i", "x-office-calendar", summary, body).CombinedOutput()
	if err != nil {
		fmt.Fprintf(os.Stderr, "notify-send: %v: %s\n", err, out)
		return false
	}
	return true
}

func loadFired() map[string]bool {
	out := map[string]bool{}
	raw, err := os.ReadFile(firedPath())
	if err != nil {
		return out
	}
	var state firedState
	if json.Unmarshal(raw, &state) != nil {
		return out
	}
	for _, key := range state.Fired {
		out[key] = true
	}
	return out
}

func pruneFired(fired map[string]bool, now time.Time) map[string]bool {
	cutoff := now.Add(-firedRetention)
	kept := map[string]bool{}
	for key := range fired {
		date, _, found := strings.Cut(key, ":")
		if !found {
			continue
		}
		when, err := time.ParseInLocation("2006-01-02", date, now.Location())
		if err != nil || when.Before(cutoff) {
			continue
		}
		kept[key] = true
	}
	return kept
}

func saveFired(fired map[string]bool) error {
	keys := make([]string, 0, len(fired))
	for key := range fired {
		keys = append(keys, key)
	}
	sort.Strings(keys)

	path := firedPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	raw, err := json.Marshal(firedState{Fired: keys})
	if err != nil {
		return err
	}
	return os.WriteFile(path, raw, 0o600)
}
