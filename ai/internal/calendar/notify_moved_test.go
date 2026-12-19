package calendar

import (
	"strings"
	"testing"
)

func TestNotifyFiresAgainForAnEventMovedLater(t *testing.T) {
	log := notifySandbox(t)
	seedEvent(t, "2030-06-15", "09:00", "standup")

	if err := Notify(clock(9, 0)); err != nil {
		t.Fatalf("notify: %v", err)
	}

	st, err := Open("")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	events, err := st.ListDay(catchUpDay)
	if err != nil || len(events) != 1 {
		t.Fatalf("list: %v %v", events, err)
	}
	if _, err := st.Update(events[0].ID, "standup", "14:00"); err != nil {
		t.Fatalf("update: %v", err)
	}
	if _, err := st.db.Exec("UPDATE events SET modified_at = ?", clock(10, 0).Unix()); err != nil {
		t.Fatalf("modified_at: %v", err)
	}
	st.Close()

	for _, at := range []struct{ h, m int }{{14, 0}, {14, 1}} {
		if err := Notify(clock(at.h, at.m)); err != nil {
			t.Fatalf("notify: %v", err)
		}
	}
	out := readLog(t, log)
	if got := strings.Count(out, "standup"); got != 2 {
		t.Fatalf("fired %d times, want 2:\n%s", got, out)
	}
	if !strings.Contains(out, "14:00") {
		t.Fatalf("second notification lacks 14:00:\n%s", out)
	}
}

func TestNotifyStaysQuietWhenAFiredEventBecomesAllDay(t *testing.T) {
	log := notifySandbox(t)
	seedEvent(t, "2030-06-15", "09:00", "standup")

	if err := Notify(clock(9, 0)); err != nil {
		t.Fatalf("notify: %v", err)
	}

	st, err := Open("")
	if err != nil {
		t.Fatalf("open: %v", err)
	}
	events, err := st.ListDay(catchUpDay)
	if err != nil || len(events) != 1 {
		t.Fatalf("list: %v %v", events, err)
	}
	if _, err := st.Update(events[0].ID, "standup", ""); err != nil {
		t.Fatalf("update: %v", err)
	}
	st.Close()

	if err := Notify(clock(9, 5)); err != nil {
		t.Fatalf("notify: %v", err)
	}
	out := readLog(t, log)
	if got := strings.Count(out, "standup"); got != 1 {
		t.Fatalf("fired %d times, want 1:\n%s", got, out)
	}
}
