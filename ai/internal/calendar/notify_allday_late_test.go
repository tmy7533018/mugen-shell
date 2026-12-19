package calendar

import (
	"strings"
	"testing"
	"time"
)

func TestNotifyAllDayOnlyWhenPendingAtItsFireTime(t *testing.T) {
	yesterday := clock(0, 0).Add(-12 * time.Hour)
	for _, tc := range []struct {
		name    string
		written time.Time
		at      time.Time
		want    int
	}{
		{"added after the fire time", clock(14, 0), clock(14, 1), 0},
		{"added before the fire time", clock(7, 0), clock(8, 0), 1},
		{"added the day before, first run in the afternoon", yesterday, clock(14, 0), 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			log := notifySandbox(t)
			seedEvent(t, "2030-06-15", "", "errand")
			st, err := Open("")
			if err != nil {
				t.Fatalf("open: %v", err)
			}
			if _, err := st.db.Exec("UPDATE events SET created_at = ?", tc.written.Unix()); err != nil {
				t.Fatalf("created_at: %v", err)
			}
			st.Close()

			if err := Notify(tc.at); err != nil {
				t.Fatalf("notify: %v", err)
			}
			if got := strings.Count(readLog(t, log), "errand"); got != tc.want {
				t.Fatalf("fired %d times, want %d", got, tc.want)
			}
		})
	}
}
