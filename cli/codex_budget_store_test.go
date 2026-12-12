package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

func cbStoreIn(t *testing.T) codexStore {
	t.Helper()
	return codexStore{Dir: t.TempDir()}
}

func cbAppend[T any](t *testing.T, s codexStore, file string, rec T) {
	t.Helper()
	unlock, err := s.lock(true, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	if err := codexAppend(s, file, rec); err != nil {
		t.Fatal(err)
	}
}

func cbLoad(t *testing.T, s codexStore) (codexHistory, int) {
	t.Helper()
	unlock, err := s.lock(false, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	h, bad, err := s.load()
	if err != nil {
		t.Fatal(err)
	}
	return h, bad
}

func TestCodexBudget_store_roundTrip(t *testing.T) {
	old := syscall.Umask(0o022)
	defer syscall.Umask(old)
	s := cbStoreIn(t)
	issue := 7
	cbAppend(t, s, codexReadingsFile, cbReadingAt(cbT0, cbFiveHour(12, cbT0.Add(time.Hour)), cbWeekly(40, cbT0.Add(48*time.Hour))))
	cbAppend(t, s, codexTurnsFile, codexTurnEvent{At: cbT0, User: "emo", SessionID: "s", TurnID: "t", Event: "start"})
	cbAppend(t, s, codexOverridesFile, codexOverride{At: cbT0, User: "wizard", Until: cbT0.Add(2 * time.Hour)})
	cbAppend(t, s, codexStopsFile, codexStop{At: cbT0, By: "emo", Status: 429, Issue: &issue})

	h, bad := cbLoad(t, s)
	if bad != 0 || len(h.Readings) != 1 || len(h.Turns) != 1 || len(h.Overrides) != 1 || len(h.Stops) != 1 {
		t.Fatalf("loaded %+v (bad %d)", h, bad)
	}
	if h.Readings[0].Windows[1].UsedPercent != 40 || !h.Readings[0].Windows[0].ResetAt.Equal(cbT0.Add(time.Hour)) {
		t.Fatalf("reading %+v", h.Readings[0])
	}
	if *h.Stops[0].Issue != 7 || h.Stops[0].ClearedAt != nil {
		t.Fatalf("stop %+v", h.Stops[0])
	}
	t.Run("store/files are created 0660 whatever the umask", func(t *testing.T) {
		for _, f := range []string{codexReadingsFile, codexTurnsFile, codexOverridesFile, codexStopsFile, ".lock"} {
			st, err := os.Stat(filepath.Join(s.Dir, f))
			if err != nil {
				t.Fatal(err)
			}
			if st.Mode().Perm() != 0o660 {
				t.Fatalf("%s mode %v, want 0660", f, st.Mode().Perm())
			}
		}
	})
	t.Run("store/records use the data-model field names", func(t *testing.T) {
		raw, err := os.ReadFile(filepath.Join(s.Dir, codexReadingsFile))
		if err != nil {
			t.Fatal(err)
		}
		var m map[string]json.RawMessage
		if err := json.Unmarshal(raw, &m); err != nil {
			t.Fatal(err)
		}
		for _, k := range []string{"at", "by", "windows", "limit_reached"} {
			if _, ok := m[k]; !ok {
				t.Fatalf("reading lacks %q: %s", k, raw)
			}
		}
		if !strings.Contains(string(raw), `"seconds":18000`) || !strings.Contains(string(raw), `"reset_at":"2026-12-12T11:00:00Z"`) {
			t.Fatalf("window fields: %s", raw)
		}
		stops, _ := os.ReadFile(filepath.Join(s.Dir, codexStopsFile))
		if !strings.Contains(string(stops), `"cleared_at":null`) {
			t.Fatalf("stop lacks cleared_at null: %s", stops)
		}
	})
}

func TestCodexBudget_store_malformedLines(t *testing.T) {
	s := cbStoreIn(t)
	cbAppend(t, s, codexTurnsFile, codexTurnEvent{At: cbT0, User: "emo", Event: "start"})
	f, err := os.OpenFile(filepath.Join(s.Dir, codexTurnsFile), os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.WriteString("{not json\n\n")
	f.Close()
	cbAppend(t, s, codexTurnsFile, codexTurnEvent{At: cbT0, User: "emo", Event: "end"})
	h, bad := cbLoad(t, s)
	if bad != 1 || len(h.Turns) != 2 {
		t.Fatalf("turns %d bad %d, want 2 and 1", len(h.Turns), bad)
	}
}

func TestCodexBudget_store_concurrentAppends(t *testing.T) {
	s := cbStoreIn(t)
	var wg sync.WaitGroup
	for i := 0; i < 40; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			unlock, err := s.lock(true, 5*time.Second)
			if err != nil {
				t.Error(err)
				return
			}
			defer unlock()
			if err := codexAppend(s, codexTurnsFile, codexTurnEvent{At: cbT0, User: "emo", TurnID: fmt.Sprint(i), Event: "start"}); err != nil {
				t.Error(err)
			}
		}(i)
	}
	wg.Wait()
	h, bad := cbLoad(t, s)
	if len(h.Turns) != 40 || bad != 0 {
		t.Fatalf("turns %d bad %d, want 40 and 0", len(h.Turns), bad)
	}
}

func TestCodexBudget_reading_history(t *testing.T) {
	s := cbStoreIn(t)
	now := cbT0
	old := now.Add(-13 * 7 * 24 * time.Hour)
	recent := now.Add(-11 * 7 * 24 * time.Hour)
	cleared := old.Add(time.Hour)
	cbAppend(t, s, codexReadingsFile, cbReadingAt(old, cbWeekly(1, old.Add(time.Hour))))
	cbAppend(t, s, codexReadingsFile, cbReadingAt(recent, cbWeekly(2, recent.Add(time.Hour))))
	cbAppend(t, s, codexTurnsFile, codexTurnEvent{At: old, User: "emo", Event: "start"})
	cbAppend(t, s, codexOverridesFile, codexOverride{At: old, User: "wizard", Until: old.Add(time.Hour)})
	cbAppend(t, s, codexStopsFile, codexStop{At: old, By: "emo", Status: 401})
	cbAppend(t, s, codexStopsFile, codexStop{At: old, By: "emo", Status: 429, ClearedAt: &cleared})
	ino := cbInode(t, filepath.Join(s.Dir, codexReadingsFile))

	unlock, err := s.lock(true, time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if err := s.trim(now.Add(-codexRetention)); err != nil {
		t.Fatal(err)
	}
	unlock()

	h, _ := cbLoad(t, s)
	t.Run("reading.history/keeps 12 weeks and drops older records", func(t *testing.T) {
		if len(h.Readings) != 1 || !h.Readings[0].At.Equal(recent) {
			t.Fatalf("readings %+v, want only the 11-week-old one", h.Readings)
		}
		if len(h.Turns) != 0 || len(h.Overrides) != 0 {
			t.Fatalf("turns %d overrides %d, want 0", len(h.Turns), len(h.Overrides))
		}
	})
	t.Run("reading.stop-on-refusal/an uncleared Stop survives the trim", func(t *testing.T) {
		if len(h.Stops) != 1 || h.Stops[0].Status != 401 {
			t.Fatalf("stops %+v, want only the uncleared 401", h.Stops)
		}
	})
	t.Run("store/the trim rewrites in place", func(t *testing.T) {
		if got := cbInode(t, filepath.Join(s.Dir, codexReadingsFile)); got != ino {
			t.Fatalf("inode changed %d -> %d", ino, got)
		}
	})
}

func cbInode(t *testing.T, path string) uint64 {
	t.Helper()
	st, err := os.Stat(path)
	if err != nil {
		t.Fatal(err)
	}
	return st.Sys().(*syscall.Stat_t).Ino
}

func TestCodexBudget_store_missingDir(t *testing.T) {
	s := codexStore{Dir: filepath.Join(t.TempDir(), "absent")}
	if _, err := s.lock(true, 100*time.Millisecond); err == nil {
		t.Fatal("lock in a missing dir succeeded, want an error")
	}
}
