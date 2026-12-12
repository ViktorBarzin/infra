package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"syscall"
	"time"
)

// codexStore is the Codex budget's state: JSON-lines files in one directory
// (data-model.md) that every devvm user in the codex-shared group writes. One
// lock file guards every append and rewrite. Rewrites (trim, Stop updates) go
// in place, never temp + rename: an appender holding the old inode would lose
// its line, and a rename would change the file's owner.
type codexStore struct{ Dir string }

const (
	codexDefaultDir    = "/var/lib/codex-budget"
	codexReadingsFile  = "readings.jsonl"
	codexTurnsFile     = "turns.jsonl"
	codexOverridesFile = "overrides.jsonl"
	codexStopsFile     = "stops.jsonl"
	codexOwnerFile     = "owner.jsonl"
	codexLockFile      = ".lock"
	// The last usage request that failed without a refusal, one JSON object.
	// It holds back retries for 2 min (outcome.reading-budget).
	codexAttemptFile = "last-failed-attempt.json"
	codexRetention   = 12 * 7 * 24 * time.Hour
)

// codexOpenShared opens path read-write, creating it with mode 0660 whatever
// the umask. It never passes O_CREAT for a file that exists (see openShared).
func codexOpenShared(path string, flag int) (*os.File, error) {
	for i := 0; i < 3; i++ {
		f, err := os.OpenFile(path, flag, 0)
		if err == nil {
			return f, nil
		}
		if !errors.Is(err, os.ErrNotExist) {
			return nil, err
		}
		f, err = os.OpenFile(path, flag|os.O_CREATE|os.O_EXCL, 0o660)
		if err == nil {
			_ = f.Chmod(0o660) // the umask took some bits away
			return f, nil
		}
		if !errors.Is(err, os.ErrExist) {
			return nil, err
		}
	}
	return nil, fmt.Errorf("could not open %s", path)
}

// lock takes the store lock, shared or exclusive, waiting at most wait. The
// returned function releases it.
func (s codexStore) lock(exclusive bool, wait time.Duration) (func(), error) {
	if st, err := os.Stat(s.Dir); err != nil {
		return nil, fmt.Errorf("codex budget state dir: %w", err)
	} else if !st.IsDir() {
		return nil, fmt.Errorf("codex budget state dir %s is not a directory", s.Dir)
	}
	f, err := codexOpenShared(filepath.Join(s.Dir, codexLockFile), os.O_RDWR)
	if err != nil {
		return nil, err
	}
	how := syscall.LOCK_SH
	if exclusive {
		how = syscall.LOCK_EX
	}
	deadline := time.Now().Add(wait)
	for {
		err := syscall.Flock(int(f.Fd()), how|syscall.LOCK_NB)
		if err == nil {
			break
		}
		if !errors.Is(err, syscall.EWOULDBLOCK) {
			f.Close()
			return nil, fmt.Errorf("lock %s: %w", f.Name(), err)
		}
		if time.Now().After(deadline) {
			f.Close()
			return nil, fmt.Errorf("waited %s for the codex budget lock", wait)
		}
		time.Sleep(10 * time.Millisecond)
	}
	return func() {
		_ = syscall.Flock(int(f.Fd()), syscall.LOCK_UN)
		f.Close()
	}, nil
}

// codexAppend writes one record as a line. The caller holds the exclusive lock.
func codexAppend[T any](s codexStore, file string, rec T) error {
	line, err := json.Marshal(rec)
	if err != nil {
		return err
	}
	f, err := codexOpenShared(filepath.Join(s.Dir, file), os.O_WRONLY|os.O_APPEND)
	if err != nil {
		return err
	}
	_, werr := f.Write(append(line, '\n'))
	cerr := f.Close()
	if werr != nil {
		return werr
	}
	return cerr
}

// codexReadLines returns the non-empty lines of file; a missing file is empty.
func codexReadLines(path string) ([][]byte, error) {
	raw, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var out [][]byte
	sc := bufio.NewScanner(bytes.NewReader(raw))
	sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for sc.Scan() {
		if line := bytes.TrimSpace(sc.Bytes()); len(line) > 0 {
			out = append(out, append([]byte(nil), line...))
		}
	}
	return out, sc.Err()
}

// codexLoadFile decodes every line of file into T, skipping and counting the
// malformed ones.
func codexLoadFile[T any](s codexStore, file string) ([]T, int, error) {
	lines, err := codexReadLines(filepath.Join(s.Dir, file))
	if err != nil {
		return nil, 0, err
	}
	out := make([]T, 0, len(lines))
	bad := 0
	for _, l := range lines {
		var rec T
		if err := json.Unmarshal(l, &rec); err != nil {
			bad++
			continue
		}
		out = append(out, rec)
	}
	return out, bad, nil
}

// load reads the whole history. The caller holds the lock.
func (s codexStore) load() (codexHistory, int, error) {
	var h codexHistory
	var bad, n int
	var err error
	if h.Readings, n, err = codexLoadFile[codexReading](s, codexReadingsFile); err != nil {
		return h, bad, err
	}
	bad += n
	if h.Turns, n, err = codexLoadFile[codexTurnEvent](s, codexTurnsFile); err != nil {
		return h, bad, err
	}
	bad += n
	if h.Overrides, n, err = codexLoadFile[codexOverride](s, codexOverridesFile); err != nil {
		return h, bad, err
	}
	bad += n
	if h.Stops, n, err = codexLoadFile[codexStop](s, codexStopsFile); err != nil {
		return h, bad, err
	}
	bad += n
	if h.Owner, n, err = codexLoadFile[codexOwnerSwitch](s, codexOwnerFile); err != nil {
		return h, bad, err
	}
	return h, bad + n, nil
}

// rewrite replaces file's content in place. The caller holds the exclusive lock.
func (s codexStore) rewrite(file string, lines [][]byte) error {
	f, err := codexOpenShared(filepath.Join(s.Dir, file), os.O_RDWR)
	if err != nil {
		return err
	}
	var buf bytes.Buffer
	for _, l := range lines {
		buf.Write(l)
		buf.WriteByte('\n')
	}
	if err := f.Truncate(0); err != nil {
		f.Close()
		return err
	}
	if _, err := f.WriteAt(buf.Bytes(), 0); err != nil {
		f.Close()
		return err
	}
	return f.Close()
}

// codexAttempt is a usage request that failed with no Stop: a timeout, a 5xx,
// a body that does not parse.
type codexAttempt struct {
	At    time.Time `json:"at"`
	By    string    `json:"by"`
	Error string    `json:"error"`
}

// lastFailedAttempt returns the last failed request, if any. A missing or
// unreadable record counts as none. The caller holds the lock.
func (s codexStore) lastFailedAttempt() (codexAttempt, bool) {
	lines, err := codexReadLines(filepath.Join(s.Dir, codexAttemptFile))
	if err != nil || len(lines) == 0 {
		return codexAttempt{}, false
	}
	var a codexAttempt
	if json.Unmarshal(lines[len(lines)-1], &a) != nil || a.At.IsZero() {
		return codexAttempt{}, false
	}
	return a, true
}

// writeFailedAttempt replaces the failed-attempt record. The caller holds the
// exclusive lock.
func (s codexStore) writeFailedAttempt(a codexAttempt) error {
	b, err := json.Marshal(a)
	if err != nil {
		return err
	}
	return s.rewrite(codexAttemptFile, [][]byte{b})
}

// writeStops rewrites stops.jsonl with stops. The caller holds the exclusive lock.
func (s codexStore) writeStops(stops []codexStop) error {
	lines := make([][]byte, 0, len(stops))
	for _, st := range stops {
		b, err := json.Marshal(st)
		if err != nil {
			return err
		}
		lines = append(lines, b)
	}
	return s.rewrite(codexStopsFile, lines)
}

// trim drops records older than cutoff (reading.history keeps 12 weeks), and
// lines that do not parse. An uncleared Stop is kept whatever its age, and so
// is the latest Owner switch (away.kept). The caller holds the exclusive lock.
func (s codexStore) trim(cutoff time.Time) error {
	type stamped struct {
		At        time.Time       `json:"at"`
		ClearedAt json.RawMessage `json:"cleared_at"`
	}
	for _, file := range []string{codexReadingsFile, codexTurnsFile, codexOverridesFile, codexStopsFile, codexOwnerFile} {
		path := filepath.Join(s.Dir, file)
		lines, err := codexReadLines(path)
		if err != nil {
			return err
		}
		if lines == nil {
			continue
		}
		latestSwitch := -1
		if file == codexOwnerFile {
			var latestAt time.Time
			for i, l := range lines {
				var st stamped
				if json.Unmarshal(l, &st) == nil && (latestSwitch < 0 || !st.At.Before(latestAt)) {
					latestSwitch, latestAt = i, st.At
				}
			}
		}
		kept := make([][]byte, 0, len(lines))
		for i, l := range lines {
			var st stamped
			if err := json.Unmarshal(l, &st); err != nil {
				continue
			}
			uncleared := file == codexStopsFile && (len(st.ClearedAt) == 0 || string(st.ClearedAt) == "null")
			if uncleared || i == latestSwitch || !st.At.Before(cutoff) {
				kept = append(kept, l)
			}
		}
		if len(kept) == len(lines) {
			continue
		}
		if err := s.rewrite(file, kept); err != nil {
			return err
		}
	}
	return nil
}
