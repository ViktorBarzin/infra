package main

import (
	"bytes"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

// prefixStore is a session store that holds the first n lines of each named
// transcript, built by the disk scanner itself, the way the hourly ingest
// leaves the store between runs: everything up to some line, nothing after.
func prefixStore(t *testing.T, home string, n map[string]int, tweak func(*storedSession)) sessionStore {
	t.Helper()
	return func(users, sessions []string, since time.Time) (map[sessionKey]*storedSession, error) {
		out := map[sessionKey]*storedSession{}
		for _, user := range users {
			for _, s := range sessions {
				keep, ok := n[s]
				if !ok {
					continue
				}
				paths, _ := filepath.Glob(filepath.Join(home, ".claude", "projects", "*", s+".jsonl"))
				if len(paths) != 1 {
					continue
				}
				body, err := os.ReadFile(paths[0])
				if err != nil {
					t.Fatal(err)
				}
				lines := bytes.SplitAfter(body, []byte("\n"))
				var off int64
				for _, l := range lines[:keep-1] {
					off += int64(len(l))
				}
				rep := &usageReport{Users: map[string]map[harness]*userStats{}}
				st := newUserStats()
				counted := scanClaudeLines(rep, st, bytes.NewReader(bytes.Join(lines[:keep], nil)), since)
				ss := &storedSession{EndOff: off, EndUUID: lineUUID(lines[keep-1]), Counted: counted, Stats: st}
				if tweak != nil {
					tweak(ss)
				}
				out[sessionKey{user, s}] = ss
			}
		}
		return out, nil
	}
}

func usageFixture(t *testing.T) string {
	t.Helper()
	home := t.TempDir()
	withUUID := func(m map[string]interface{}, id string) map[string]interface{} { m["uuid"] = id; return m }
	writeTranscript(t, home, "-home-x-code", "11111111-aaaa-4bbb-8ccc-000000000001", []map[string]interface{}{
		withUUID(userTurn("2026-08-15T10:00:00Z"), "u1"),
		withUUID(assistant("2026-08-15T10:00:05Z", "claude-opus-5", 10, 20, 100, "Bash", "Read"), "a1"),
		{"type": "custom-title", "customTitle": "x"},
		withUUID(userTurn("2026-08-16T10:00:00Z"), "u2"),
		withUUID(assistant("2026-08-16T10:00:09Z", "claude-opus-5", 5, 7, 50, "Bash"), "a2"),
	})
	writeTranscript(t, home, "-home-x-other", "11111111-aaaa-4bbb-8ccc-000000000002", []map[string]interface{}{
		withUUID(userTurn("2026-08-16T11:00:00Z"), "u3"),
		withUUID(assistant("2026-08-16T11:00:05Z", "claude-fable-5", 1, 2, 3, "Edit"), "a3"),
	})
	return home
}

// Reading what the store holds and only the unsent tail from disk must give
// the same report as reading every byte from disk.
func TestStoreAndTailMatchTheDiskScan(t *testing.T) {
	home := usageFixture(t)
	roots := []userRoot{{User: "emo", Home: home, Claude: true}}
	for _, since := range []time.Time{{}, time.Date(2026, 8, 16, 0, 0, 0, 0, time.UTC)} {
		want, _ := scanTranscripts(roots, since)
		store := prefixStore(t, home, map[string]int{
			"11111111-aaaa-4bbb-8ccc-000000000001": 3, // two lines left on disk only
			"11111111-aaaa-4bbb-8ccc-000000000002": 2, // all of it sent
		}, nil)
		got, _ := scanTranscriptsVia(roots, since, store)
		if !reflect.DeepEqual(got.Users, want.Users) {
			t.Errorf("since %v: store+tail = %+v, disk = %+v", since, got.Users["emo"][harnessClaude], want.Users["emo"][harnessClaude])
		}
		if got.Files[harnessClaude] != want.Files[harnessClaude] {
			t.Errorf("files = %d, want %d", got.Files[harnessClaude], want.Files[harnessClaude])
		}
	}
}

// When the store's last line is not the line at that offset on disk (the file
// was rewritten, or the store is behind a move it never saw), the store's
// figures for that session are dropped and the file is read whole.
func TestStoreMismatchFallsBackToTheWholeFile(t *testing.T) {
	home := usageFixture(t)
	roots := []userRoot{{User: "emo", Home: home, Claude: true}}
	want, _ := scanTranscripts(roots, time.Time{})
	for name, tweak := range map[string]func(*storedSession){
		"other uuid":    func(s *storedSession) { s.EndUUID = "not-on-disk" },
		"mid-line":      func(s *storedSession) { s.EndOff += 3 },
		"past the file": func(s *storedSession) { s.EndOff = 1 << 30 },
	} {
		// The store's figures are of other lines too, so using them would show.
		store := prefixStore(t, home, map[string]int{"11111111-aaaa-4bbb-8ccc-000000000001": 4}, func(s *storedSession) {
			s.Stats.Turns += 100
			tweak(s)
		})
		got, _ := scanTranscriptsVia(roots, time.Time{}, store)
		if !reflect.DeepEqual(got.Users, want.Users) {
			t.Errorf("%s: got %+v, want %+v", name, got.Users["emo"][harnessClaude], want.Users["emo"][harnessClaude])
		}
	}
}

// A store that cannot answer leaves the report to the disk scan.
func TestStoreErrorFallsBackToDisk(t *testing.T) {
	home := usageFixture(t)
	roots := []userRoot{{User: "emo", Home: home, Claude: true}}
	want, _ := scanTranscripts(roots, time.Time{})
	got, _ := scanTranscriptsVia(roots, time.Time{}, func([]string, []string, time.Time) (map[sessionKey]*storedSession, error) {
		return nil, errors.New("clickhouse 503: no available server")
	})
	if !reflect.DeepEqual(got.Users, want.Users) {
		t.Errorf("got %+v, want %+v", got.Users, want.Users)
	}
}

func TestSinceLiteralRoundsUpToTheMillisecond(t *testing.T) {
	for in, want := range map[time.Time]string{
		time.Date(2026, 8, 16, 10, 0, 0, 0, time.UTC):         "2026-08-16 10:00:00.000",
		time.Date(2026, 8, 16, 10, 0, 0, 123000000, time.UTC): "2026-08-16 10:00:00.123",
		time.Date(2026, 8, 16, 10, 0, 0, 123000001, time.UTC): "2026-08-16 10:00:00.124",
	} {
		if got := sinceLiteral(in); got != want {
			t.Errorf("sinceLiteral(%v) = %s, want %s", in, got, want)
		}
	}
}

// A session with a second file outside the window is still two copies: the
// store mixes their lines, so its figures must not be used.
func TestSessionWithACopyOutsideTheWindowIsReadFromDisk(t *testing.T) {
	home := usageFixture(t)
	const s = "11111111-aaaa-4bbb-8ccc-000000000001"
	writeTranscript(t, home, "-home-x-old", s, []map[string]interface{}{userTurn("2026-01-01T10:00:00Z")})
	old := time.Date(2026, 1, 2, 0, 0, 0, 0, time.UTC)
	if err := os.Chtimes(filepath.Join(home, ".claude", "projects", "-home-x-old", s+".jsonl"), old, old); err != nil {
		t.Fatal(err)
	}
	roots := []userRoot{{User: "emo", Home: home, Claude: true}}
	since := time.Date(2026, 8, 1, 0, 0, 0, 0, time.UTC)
	want, _ := scanTranscripts(roots, since)
	got, _ := scanTranscriptsVia(roots, since, func(users, sessions []string, _ time.Time) (map[sessionKey]*storedSession, error) {
		bogus := newUserStats()
		bogus.Turns = 100
		return map[sessionKey]*storedSession{{"emo", s}: {EndOff: 0, EndUUID: "u1", Counted: true, Stats: bogus}}, nil
	})
	if !reflect.DeepEqual(got.Users, want.Users) {
		t.Errorf("got %+v, want %+v", got.Users["emo"][harnessClaude], want.Users["emo"][harnessClaude])
	}
}
