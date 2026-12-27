package main

import (
	"bytes"
	"compress/gzip"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

type emitted struct {
	Offset int64
	Line   string
	Hint   string
}

func collect(t *testing.T, data string, from int64, hint string) ([]emitted, int64, string) {
	t.Helper()
	var got []emitted
	end, last, err := readNewLines(strings.NewReader(data[from:]), from, hint, func(off int64, line []byte, h string) error {
		got = append(got, emitted{off, string(line), h})
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	return got, end, last
}

func TestReadNewLinesEmitsCompleteLinesWithOffsets(t *testing.T) {
	data := `{"a":1}` + "\n" + `{"b":22}` + "\n"
	got, end, _ := collect(t, data, 0, "")
	if len(got) != 2 || got[0].Offset != 0 || got[1].Offset != 8 || got[1].Line != `{"b":22}` {
		t.Fatalf("got %+v", got)
	}
	if end != int64(len(data)) {
		t.Fatalf("end = %d, want %d", end, len(data))
	}
}

func TestReadNewLinesLeavesAPartialLastLineForNextRun(t *testing.T) {
	data := `{"a":1}` + "\n" + `{"half":`
	got, end, _ := collect(t, data, 0, "")
	if len(got) != 1 || end != 8 {
		t.Fatalf("got %+v end %d; a partial line must not be consumed", got, end)
	}
	// The writer finishes the line; the next run starts where the last stopped.
	data += `true}` + "\n"
	got, end, _ = collect(t, data, end, "")
	if len(got) != 1 || got[0].Offset != 8 || got[0].Line != `{"half":true}` || end != int64(len(data)) {
		t.Fatalf("resume got %+v end %d", got, end)
	}
}

func TestReadNewLinesHasNoLineSizeLimit(t *testing.T) {
	// claude-usage's scanner stops at 16 MiB; an archive must not drop lines.
	big := `{"x":"` + strings.Repeat("y", 20<<20) + `"}`
	got, _, _ := collect(t, big+"\n", 0, "")
	if len(got) != 1 || len(got[0].Line) != len(big) {
		t.Fatalf("a %d-byte line was not emitted whole", len(big))
	}
}

func TestReadNewLinesCarriesTheTimestampHint(t *testing.T) {
	data := `{"type":"mode"}` + "\n" +
		`{"type":"user","timestamp":"2026-10-01T10:00:00Z"}` + "\n" +
		`{"type":"last-prompt"}` + "\n"
	got, _, last := collect(t, data, 0, "")
	if got[0].Hint != "" {
		t.Fatalf("no timestamp seen yet, hint should be empty, got %q", got[0].Hint)
	}
	if got[2].Hint != "2026-10-01T10:00:00Z" || last != "2026-10-01T10:00:00Z" {
		t.Fatalf("hint not carried: %+v last=%q", got, last)
	}
	// A hint from the previous run seeds the next one.
	got, _, _ = collect(t, `{"type":"mode"}`+"\n", 0, "2026-09-09T09:09:09Z")
	if got[0].Hint != "2026-09-09T09:09:09Z" {
		t.Fatalf("seeded hint lost: %+v", got)
	}
}

func TestReadNewLinesSkipsBlankLines(t *testing.T) {
	got, end, _ := collect(t, "\n"+`{"a":1}`+"\n", 0, "")
	if len(got) != 1 || got[0].Offset != 1 || end != 9 {
		t.Fatalf("got %+v end %d", got, end)
	}
}

func TestPlanFile(t *testing.T) {
	prev := &fileState{Inode: 7, Size: 100, MtimeNs: 5, Offset: 100, TsHint: "h"}
	cases := []struct {
		name       string
		prev       *fileState
		inode      uint64
		size       int64
		mtime      int64
		wantSkip   bool
		wantOffset int64
		wantHint   string
	}{
		{"new file", nil, 7, 50, 1, false, 0, ""},
		{"unchanged", prev, 7, 100, 5, true, 0, ""},
		{"grown", prev, 7, 150, 6, false, 100, "h"},
		{"touched but same size", prev, 7, 100, 9, false, 100, "h"},
		{"truncated", prev, 7, 40, 9, false, 0, ""},
		{"replaced", prev, 8, 150, 9, false, 0, ""},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			skip, off, hint := planFile(c.prev, c.inode, c.size, c.mtime)
			if skip != c.wantSkip || (!skip && (off != c.wantOffset || hint != c.wantHint)) {
				t.Fatalf("planFile = (%v,%d,%q), want (%v,%d,%q)", skip, off, hint, c.wantSkip, c.wantOffset, c.wantHint)
			}
		})
	}
}

func TestClassifyTranscriptPath(t *testing.T) {
	root := "/home/emo/.claude/projects"
	cases := []struct {
		rel  string
		want pathInfo
		ok   bool
	}{
		{"-home-emo-code/1111.jsonl", pathInfo{Project: "-home-emo-code", Session: "1111", Kind: kindTranscript}, true},
		{"-home-emo-code/1111/subagents/agent-ab12.jsonl", pathInfo{Project: "-home-emo-code", Session: "1111", Agent: "agent-ab12", Kind: kindTranscript}, true},
		{"-home-emo-code/1111/subagents/agent-ab12.meta.json", pathInfo{Project: "-home-emo-code", Session: "1111", Agent: "agent-ab12", Kind: kindSubagentMeta}, true},
		{"-home-emo-code/1111/tool-results/bx9.txt", pathInfo{Project: "-home-emo-code", Session: "1111", Kind: kindToolResult}, true},
		{"-home-emo-code/1111/subagents/workflows/wf_1/agent-c3.jsonl", pathInfo{Project: "-home-emo-code", Session: "1111", Agent: "agent-c3", Kind: kindTranscript}, true},
		{"-home-emo-code/1111/subagents/workflows/wf_1/agent-c3.meta.json", pathInfo{Project: "-home-emo-code", Session: "1111", Agent: "agent-c3", Kind: kindSubagentMeta}, true},
		{"-home-emo-code/1111/other/x.txt", pathInfo{}, false},
		{"-home-emo-code/notes.md", pathInfo{}, false},
	}
	for _, c := range cases {
		got, ok := classifyTranscriptPath(root, filepath.Join(root, c.rel))
		if ok != c.ok || (ok && got != c.want) {
			t.Errorf("%s: got %+v,%v want %+v,%v", c.rel, got, ok, c.want, c.ok)
		}
	}
}

func TestBatchTokensAreDeterministic(t *testing.T) {
	var b1, b2 []string
	for _, out := range []*[]string{&b1, &b2} {
		bt := newBatcher(30, func(token string, body []byte) error {
			*out = append(*out, token)
			return nil
		})
		for i, off := range []int64{0, 10, 20, 30} {
			if err := bt.add("/f.jsonl", off, []byte(`{"n":`+string(rune('0'+i))+`}`)); err != nil {
				t.Fatal(err)
			}
		}
		if err := bt.flush(); err != nil {
			t.Fatal(err)
		}
	}
	if len(b1) < 2 {
		t.Fatalf("budget of 30 bytes should split 4 rows, got %v", b1)
	}
	if strings.Join(b1, ",") != strings.Join(b2, ",") {
		t.Fatalf("tokens differ between identical runs: %v vs %v", b1, b2)
	}
	if b1[0] != "/f.jsonl:0" {
		t.Fatalf("token should name the file and first offset, got %q", b1[0])
	}
}

func TestStateRoundTrip(t *testing.T) {
	p := filepath.Join(t.TempDir(), "state.json")
	s := ingestState{Files: map[string]*fileState{"/a": {Inode: 1, Size: 2, MtimeNs: 3, Offset: 2, TsHint: "x"}}}
	if err := saveState(p, &s); err != nil {
		t.Fatal(err)
	}
	got, err := loadState(p)
	if err != nil || got.Files["/a"].TsHint != "x" || got.Files["/a"].Offset != 2 {
		t.Fatalf("got %+v err %v", got, err)
	}
	// A missing state file is a first run, not an error.
	empty, err := loadState(filepath.Join(t.TempDir(), "none.json"))
	if err != nil || len(empty.Files) != 0 {
		t.Fatalf("missing state: %+v %v", empty, err)
	}
}

func TestParseEnvFile(t *testing.T) {
	got := parseEnvFile("# comment\nA=1\n\nB = two words \nC='q'\nD=\"dq\"\nbroken\n")
	want := map[string]string{"A": "1", "B": "two words", "C": "q", "D": "dq"}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("%s = %q, want %q", k, got[k], v)
		}
	}
	if _, ok := got["broken"]; ok {
		t.Error("a line without = must be ignored")
	}
}

// fakeClickHouse records every INSERT body and the dedup token it came with.
type fakeClickHouse struct {
	mu      sync.Mutex
	inserts []recordedInsert
}

type recordedInsert struct {
	Query, Token string
	Rows         []map[string]any
}

func (f *fakeClickHouse) handler(t *testing.T) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-ClickHouse-User") != "ingest" || r.Header.Get("X-ClickHouse-Key") != "pw" {
			http.Error(w, "auth", http.StatusUnauthorized)
			return
		}
		var rd io.Reader = r.Body
		if r.Header.Get("Content-Encoding") == "gzip" {
			zr, err := gzip.NewReader(r.Body)
			if err != nil {
				t.Errorf("bad gzip body: %v", err)
				return
			}
			rd = zr
		}
		body, _ := io.ReadAll(rd)
		ins := recordedInsert{Query: r.URL.Query().Get("query"), Token: r.URL.Query().Get("insert_deduplication_token")}
		for _, l := range bytes.Split(bytes.TrimSpace(body), []byte("\n")) {
			if len(l) == 0 {
				continue
			}
			var m map[string]any
			if err := json.Unmarshal(l, &m); err != nil {
				t.Errorf("body is not JSONEachRow: %v", err)
			}
			ins.Rows = append(ins.Rows, m)
		}
		f.mu.Lock()
		f.inserts = append(f.inserts, ins)
		f.mu.Unlock()
	}
}

func (f *fakeClickHouse) rows(table string) []map[string]any {
	f.mu.Lock()
	defer f.mu.Unlock()
	var out []map[string]any
	for _, i := range f.inserts {
		if strings.Contains(i.Query, "INTO claude."+table+" ") {
			out = append(out, i.Rows...)
		}
	}
	return out
}

func TestIngestEndToEndIsIncremental(t *testing.T) {
	fake := &fakeClickHouse{}
	srv := httptest.NewServer(fake.handler(t))
	defer srv.Close()

	homes := t.TempDir()
	proj := filepath.Join(homes, "emo", ".claude", "projects", "-home-emo-code")
	sess := "5e55"
	if err := os.MkdirAll(filepath.Join(proj, sess, "subagents"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(proj, sess, "tool-results"), 0o755); err != nil {
		t.Fatal(err)
	}
	main := filepath.Join(proj, sess+".jsonl")
	write := func(p, s string) {
		if err := os.WriteFile(p, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write(main, `{"type":"user","timestamp":"2026-10-01T10:00:00Z"}`+"\n"+`{"type":"mode"}`+"\n")
	write(filepath.Join(proj, sess, "subagents", "agent-a1.jsonl"), `{"type":"assistant","timestamp":"2026-10-01T10:00:05Z"}`+"\n")
	write(filepath.Join(proj, sess, "subagents", "agent-a1.meta.json"), `{"agentType":"Explore"}`)
	write(filepath.Join(proj, sess, "tool-results", "bx.txt"), "big output")

	cfg := ingestConfig{
		HomesRoot: homes,
		StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB:        dbConn{URL: srv.URL, User: "ingest", Password: "pw"},
		Budget:    1 << 20,
	}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	lines := fake.rows("lines_in")
	if len(lines) != 3 {
		t.Fatalf("first run: want 3 lines (2 main + 1 subagent), got %d: %v", len(lines), lines)
	}
	for _, r := range lines {
		if r["os_user"] != "emo" || r["session_id"] != sess || r["project"] != "-home-emo-code" {
			t.Fatalf("bad identity columns: %v", r)
		}
	}
	var sawHint, sawAgent bool
	for _, r := range lines {
		if strings.Contains(r["raw"].(string), `"mode"`) && r["ts_hint"] == "2026-10-01T10:00:00Z" {
			sawHint = true
		}
		if r["agent_id"] == "agent-a1" {
			sawAgent = true
		}
	}
	if !sawHint || !sawAgent {
		t.Fatalf("hint=%v agent=%v in %v", sawHint, sawAgent, lines)
	}
	if files := fake.rows("files"); len(files) != 2 {
		t.Fatalf("want tool-result and meta.json in files, got %v", files)
	}

	// Second run with nothing changed sends nothing.
	before := len(fake.inserts)
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if len(fake.inserts) != before {
		t.Fatalf("unchanged files were re-sent: %d inserts after %d", len(fake.inserts), before)
	}

	// Appending one line sends exactly that line, at its byte offset.
	f, _ := os.OpenFile(main, os.O_APPEND|os.O_WRONLY, 0)
	f.WriteString(`{"type":"assistant","timestamp":"2026-10-01T10:01:00Z"}` + "\n")
	f.Close()
	time.Sleep(10 * time.Millisecond)
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	newRows := fake.inserts[before:]
	if len(newRows) != 1 || len(newRows[0].Rows) != 1 {
		t.Fatalf("want one insert of one row, got %+v", newRows)
	}
	if off := newRows[0].Rows[0]["byte_offset"].(float64); off != 67 {
		t.Fatalf("appended line offset = %v, want 67", off)
	}
}

// shortInsertRetries makes the transient-error retry loop fit a test.
func shortInsertRetries(t *testing.T) {
	w, p := insertRetryWindow, insertRetryPause
	insertRetryWindow, insertRetryPause = 50*time.Millisecond, 5*time.Millisecond
	t.Cleanup(func() { insertRetryWindow, insertRetryPause = w, p })
}

// A ClickHouse that is away for a few attempts (a pod rescheduled after a
// preemption, Traefik answering 503) costs the run nothing: the insert is
// resent with its dedup token and the run succeeds.
func TestIngestRidesOutAShortDatabaseOutage(t *testing.T) {
	shortInsertRetries(t)
	fake := &fakeClickHouse{}
	var calls int
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if calls <= 3 {
			http.Error(w, "no available server", http.StatusServiceUnavailable)
			return
		}
		fake.handler(t)(w, r)
	}))
	defer srv.Close()
	homes := t.TempDir()
	proj := filepath.Join(homes, "wizard", ".claude", "projects", "p")
	os.MkdirAll(proj, 0o755)
	os.WriteFile(filepath.Join(proj, "s.jsonl"), []byte(`{"type":"user"}`+"\n"), 0o644)
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	if _, err := runIngest(cfg); err != nil {
		t.Fatalf("a short 503 outage must not fail the run: %v", err)
	}
	if got := len(fake.rows("lines_in")); got != 1 {
		t.Fatalf("want the line stored once, got %d", got)
	}
}

// A refusal is not an outage: a 500 or 401 fails at once, without waiting.
func TestTransientDBError(t *testing.T) {
	for msg, want := range map[string]bool{
		"clickhouse 503: no available server": true,
		"clickhouse 502: bad gateway":         true,
		"clickhouse 504: gateway timeout":     true,
		"clickhouse 500: boom":                false,
		"clickhouse 401: auth":                false,
	} {
		if got := transientDBError(errors.New(msg)); got != want {
			t.Errorf("%q: got %v, want %v", msg, got, want)
		}
	}
	if !transientDBError(&url.Error{Op: "Post", URL: "x", Err: errors.New("connection refused")}) {
		t.Error("a failed connection should be retried")
	}
}

func TestIngestKeepsStateWhenTheDatabaseFails(t *testing.T) {
	shortInsertRetries(t)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "down", http.StatusServiceUnavailable)
	}))
	defer srv.Close()
	homes := t.TempDir()
	proj := filepath.Join(homes, "wizard", ".claude", "projects", "p")
	os.MkdirAll(proj, 0o755)
	os.WriteFile(filepath.Join(proj, "s.jsonl"), []byte(`{"type":"user"}`+"\n"), 0o644)
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	if _, err := runIngest(cfg); err == nil {
		t.Fatal("a failed insert must surface as an error")
	}
	st, _ := loadState(cfg.StatePath)
	if fs := st.Files[filepath.Join(proj, "s.jsonl")]; fs != nil && fs.Offset > 0 {
		t.Fatalf("offset advanced past data the database never accepted: %+v", fs)
	}
}

func TestIngestResumesAfterFailingMidFile(t *testing.T) {
	fake := &fakeClickHouse{}
	var calls int
	failSecond := true
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if failSecond && calls == 2 {
			http.Error(w, "boom", http.StatusInternalServerError)
			return
		}
		fake.handler(t)(w, r)
	}))
	defer srv.Close()
	homes := t.TempDir()
	proj := filepath.Join(homes, "wizard", ".claude", "projects", "p")
	os.MkdirAll(proj, 0o755)
	var b strings.Builder
	for i := 0; i < 6; i++ {
		b.WriteString(`{"type":"user","n":` + string(rune('0'+i)) + `}` + "\n")
	}
	os.WriteFile(filepath.Join(proj, "s.jsonl"), []byte(b.String()), 0o644)
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Budget: 60}
	if _, err := runIngest(cfg); err == nil {
		t.Fatal("want an error from the failed second batch")
	}
	sent := len(fake.rows("lines_in"))
	if sent == 0 || sent == 6 {
		t.Fatalf("expected a partial first run, sent %d", sent)
	}
	failSecond = false
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if got := len(fake.rows("lines_in")); got != 6 {
		t.Fatalf("after the retry every line should be sent exactly once, got %d", got)
	}
}

func TestIngestIgnoresSymlinks(t *testing.T) {
	fake := &fakeClickHouse{}
	srv := httptest.NewServer(fake.handler(t))
	defer srv.Close()
	homes := t.TempDir()
	proj := filepath.Join(homes, "emo", ".claude", "projects", "p")
	os.MkdirAll(filepath.Join(proj, "sess", "tool-results"), 0o755)
	secret := filepath.Join(t.TempDir(), "shadow")
	os.WriteFile(secret, []byte(`{"secret":true}`+"\n"), 0o600)
	os.Symlink(secret, filepath.Join(proj, "evil.jsonl"))
	os.Symlink(secret, filepath.Join(proj, "sess", "tool-results", "evil.txt"))
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if len(fake.inserts) != 0 {
		t.Fatalf("a symlinked file was ingested: %+v", fake.inserts)
	}
}

// bigState is a state with n unrelated files, the shape of the live one
// (21k entries, 5.9 MB), so a full rewrite is easy to tell from a delta.
func bigState(n int) *ingestState {
	s := &ingestState{Files: map[string]*fileState{}}
	for i := 0; i < n; i++ {
		s.Files["/home/u/.claude/projects/p/"+strconv.Itoa(i)+".jsonl"] = &fileState{Inode: uint64(i), Size: 10, MtimeNs: 1, Offset: 10}
	}
	return s
}

func fileBytes(t *testing.T, p string) []byte {
	t.Helper()
	b, err := os.ReadFile(p)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func journalBytes(statePath string) int64 {
	var n int64
	matches, _ := filepath.Glob(statePath + ".journal.*")
	for _, m := range matches {
		if fi, err := os.Stat(m); err == nil {
			n += fi.Size()
		}
	}
	return n
}

func TestPersistStateWritesOnlyWhatChanged(t *testing.T) {
	p := filepath.Join(t.TempDir(), "state.json")
	if err := saveState(p, bigState(2000)); err != nil {
		t.Fatal(err)
	}
	snapshot := fileBytes(t, p)

	s, err := loadState(p)
	if err != nil {
		t.Fatal(err)
	}
	s.Files["/new"] = &fileState{Inode: 9, Size: 5, Offset: 5, TsHint: "h"}
	s.Files["/home/u/.claude/projects/p/1.jsonl"].Offset = 99
	delete(s.Files, "/home/u/.claude/projects/p/2.jsonl")
	if err := persistState(p, s); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(fileBytes(t, p), snapshot) {
		t.Fatal("a three-entry change rewrote the whole state file")
	}
	if n := journalBytes(p); n == 0 || n > 1024 {
		t.Fatalf("journal holds %d bytes for three changed entries", n)
	}

	got, err := loadState(p)
	if err != nil {
		t.Fatal(err)
	}
	if got.Files["/new"] == nil || got.Files["/new"].TsHint != "h" {
		t.Fatalf("added entry lost: %+v", got.Files["/new"])
	}
	if got.Files["/home/u/.claude/projects/p/1.jsonl"].Offset != 99 {
		t.Fatal("changed entry lost")
	}
	if _, ok := got.Files["/home/u/.claude/projects/p/2.jsonl"]; ok {
		t.Fatal("deleted entry came back")
	}
	if len(got.Files) != 2000 {
		t.Fatalf("want 2000 entries, got %d", len(got.Files))
	}
}

func TestPersistStateWritesNothingWhenNothingChanged(t *testing.T) {
	p := filepath.Join(t.TempDir(), "state.json")
	if err := saveState(p, bigState(10)); err != nil {
		t.Fatal(err)
	}
	before, _ := os.Stat(p)
	s, _ := loadState(p)
	if err := persistState(p, s); err != nil {
		t.Fatal(err)
	}
	after, _ := os.Stat(p)
	if !os.SameFile(before, after) || journalBytes(p) != 0 {
		t.Fatal("an unchanged state was written")
	}
}

func TestStateJournalSurvivesATornRecord(t *testing.T) {
	p := filepath.Join(t.TempDir(), "state.json")
	if err := saveState(p, bigState(3)); err != nil {
		t.Fatal(err)
	}
	s, _ := loadState(p)
	s.Files["/a"] = &fileState{Offset: 1}
	if err := persistState(p, s); err != nil {
		t.Fatal(err)
	}
	// A run killed halfway through an append leaves half a record.
	matches, _ := filepath.Glob(p + ".journal.*")
	if len(matches) != 1 {
		t.Fatalf("want one journal, got %v", matches)
	}
	f, _ := os.OpenFile(matches[0], os.O_APPEND|os.O_WRONLY, 0)
	f.WriteString(`{"p":"/torn","s":{"off`)
	f.Close()

	// The next run reads past it and appends after it.
	s, err := loadState(p)
	if err != nil {
		t.Fatal(err)
	}
	s.Files["/b"] = &fileState{Offset: 2}
	if err := persistState(p, s); err != nil {
		t.Fatal(err)
	}
	got, err := loadState(p)
	if err != nil {
		t.Fatal(err)
	}
	if got.Files["/a"] == nil || got.Files["/b"] == nil || got.Files["/b"].Offset != 2 {
		t.Fatalf("records around a torn one were lost: a=%+v b=%+v", got.Files["/a"], got.Files["/b"])
	}
	if _, ok := got.Files["/torn"]; ok {
		t.Fatal("a torn record was applied")
	}
}

func TestStateJournalIsFoldedInOnceItGrows(t *testing.T) {
	old := journalCompactBytes
	journalCompactBytes = 512
	defer func() { journalCompactBytes = old }()

	p := filepath.Join(t.TempDir(), "state.json")
	if err := saveState(p, bigState(3)); err != nil {
		t.Fatal(err)
	}
	s, _ := loadState(p)
	for i := 0; i < 20; i++ {
		s.Files["/f"+strconv.Itoa(i)] = &fileState{Offset: int64(i)}
		if err := persistState(p, s); err != nil {
			t.Fatal(err)
		}
	}
	if n := journalBytes(p); n > 512 {
		t.Fatalf("journal grew to %d bytes past the 512-byte limit", n)
	}
	got, _ := loadState(p)
	if len(got.Files) != 23 || got.Files["/f19"].Offset != 19 {
		t.Fatalf("folding the journal in lost entries: %d", len(got.Files))
	}
}

// A crash after the new state file is in place but before the old journal
// is removed must not replay that journal's older offsets over it.
func TestAStaleJournalIsNotReplayed(t *testing.T) {
	p := filepath.Join(t.TempDir(), "state.json")
	if err := saveState(p, &ingestState{Files: map[string]*fileState{"/a": {Offset: 1}}}); err != nil {
		t.Fatal(err)
	}
	s, _ := loadState(p)
	s.Files["/a"] = &fileState{Offset: 5}
	if err := persistState(p, s); err != nil {
		t.Fatal(err)
	}
	stale, _ := filepath.Glob(p + ".journal.*")
	kept, _ := os.ReadFile(stale[0])

	s.Files["/a"] = &fileState{Offset: 9}
	if err := saveState(p, s); err != nil {
		t.Fatal(err)
	}
	os.WriteFile(stale[0], kept, 0o600) // as if the remove never happened

	got, _ := loadState(p)
	if got.Files["/a"].Offset != 9 {
		t.Fatalf("offset went back to %d from a stale journal", got.Files["/a"].Offset)
	}
}

// Each accepted batch is on disk before the next one is sent, so a run
// killed at any point re-sends at most the batch in flight, and the big
// state file is not rewritten for it.
func TestIngestRecordsEachBatchWithoutRewritingTheStateFile(t *testing.T) {
	homes := t.TempDir()
	proj := filepath.Join(homes, "wizard", ".claude", "projects", "p")
	os.MkdirAll(proj, 0o755)
	transcript := filepath.Join(proj, "s.jsonl")
	var b strings.Builder
	for i := 0; i < 6; i++ {
		b.WriteString(`{"type":"user","n":` + strconv.Itoa(i) + `}` + "\n")
	}
	os.WriteFile(transcript, []byte(b.String()), 0o644)
	statePath := filepath.Join(t.TempDir(), "state.json")
	if err := saveState(statePath, bigState(500)); err != nil {
		t.Fatal(err)
	}
	snapshot := fileBytes(t, statePath)

	fake := &fakeClickHouse{}
	var calls int
	var offsetsOnDisk []int64
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls++
		if !bytes.Equal(fileBytes(t, statePath), snapshot) {
			t.Errorf("state file rewritten before insert %d", calls)
		}
		st, err := loadState(statePath)
		if err != nil {
			t.Errorf("state unreadable mid-run: %v", err)
		}
		var off int64
		if fs := st.Files[transcript]; fs != nil {
			off = fs.Offset
		}
		offsetsOnDisk = append(offsetsOnDisk, off)
		fake.handler(t)(w, r)
	}))
	defer srv.Close()
	cfg := ingestConfig{HomesRoot: homes, StatePath: statePath,
		DB: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Budget: 120}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if calls < 3 {
		t.Fatalf("want several batches, got %d inserts", calls)
	}
	sent := int64(0)
	for i, ins := range fake.inserts {
		if offsetsOnDisk[i] != sent {
			t.Fatalf("insert %d: offset on disk %d, want %d (the end of the batches before it)", i, offsetsOnDisk[i], sent)
		}
		for _, r := range ins.Rows {
			sent += int64(len(r["raw"].(string))) + 1
		}
	}
	got, _ := loadState(statePath)
	if fs := got.Files[transcript]; fs == nil || fs.Offset != int64(b.Len()) || fs.Size != int64(b.Len()) {
		t.Fatalf("final state %+v, want the whole file", fs)
	}
}

// Claude Code moves a session's files to another project directory when the
// session enters or leaves a worktree. The lines already stored are not sent
// again under the new path: only what was appended after the move is, and a
// second run sends nothing. Before 2026-12-27 each move sent the whole
// transcript again, ~23% of claude.blocks.
func TestIngestDoesNotResendAMovedSession(t *testing.T) {
	fake := &fakeClickHouse{}
	srv := httptest.NewServer(fake.handler(t))
	defer srv.Close()

	homes := t.TempDir()
	projects := filepath.Join(homes, "emo", ".claude", "projects")
	oldProj := filepath.Join(projects, "-home-emo-code")
	newProj := filepath.Join(projects, "-home-emo-code--worktrees-x")
	sess := "5e55"
	if err := os.MkdirAll(filepath.Join(oldProj, sess, "subagents"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(newProj, 0o755); err != nil {
		t.Fatal(err)
	}
	write := func(p, s string) {
		if err := os.WriteFile(p, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	appendTo := func(p, s string) {
		f, err := os.OpenFile(p, os.O_APPEND|os.O_WRONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		f.WriteString(s)
		f.Close()
	}
	write(filepath.Join(oldProj, sess+".jsonl"), `{"type":"user","timestamp":"2026-10-01T10:00:00Z"}`+"\n"+`{"type":"assistant","timestamp":"2026-10-01T10:00:01Z"}`+"\n")
	write(filepath.Join(oldProj, sess, "subagents", "agent-a1.jsonl"), `{"type":"assistant","timestamp":"2026-10-01T10:00:05Z"}`+"\n")

	cfg := ingestConfig{
		HomesRoot: homes,
		StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB:        dbConn{URL: srv.URL, User: "ingest", Password: "pw"},
		Budget:    1 << 20,
	}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if n := len(fake.rows("lines_in")); n != 3 {
		t.Fatalf("first run: want 3 lines, got %d", n)
	}

	move := func(from, to string) {
		if err := os.Rename(filepath.Join(from, sess+".jsonl"), filepath.Join(to, sess+".jsonl")); err != nil {
			t.Fatal(err)
		}
		if err := os.Rename(filepath.Join(from, sess), filepath.Join(to, sess)); err != nil {
			t.Fatal(err)
		}
	}
	newLines := func(before int) []map[string]any { return fake.rows("lines_in")[before:] }

	// Moved, then one line appended to the main transcript: only that line
	// is sent, under the new project and path.
	move(oldProj, newProj)
	appendTo(filepath.Join(newProj, sess+".jsonl"), `{"type":"user","timestamp":"2026-10-01T10:01:00Z"}`+"\n")
	before := len(fake.rows("lines_in"))
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	got := newLines(before)
	if len(got) != 1 {
		t.Fatalf("after the move: want only the appended line, got %d: %v", len(got), got)
	}
	if got[0]["project"] != "-home-emo-code--worktrees-x" || got[0]["file"] != filepath.Join(newProj, sess+".jsonl") || got[0]["byte_offset"].(float64) != 107 {
		t.Fatalf("appended line has the wrong identity: %v", got[0])
	}

	// A second run with nothing changed sends nothing.
	before = len(fake.rows("lines_in"))
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if got := newLines(before); len(got) != 0 {
		t.Fatalf("second run re-sent %d lines: %v", len(got), got)
	}

	// Moved back to the first project directory: nothing is sent again.
	move(newProj, oldProj)
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if got := newLines(before); len(got) != 0 {
		t.Fatalf("moving back re-sent %d lines: %v", len(got), got)
	}
}

// A session file at a new path whose start differs from the stored copy (not
// the same transcript) is sent whole, even when an old path of the same name
// is gone.
func TestIngestSendsADifferentFileAtAMovedPathWhole(t *testing.T) {
	fake := &fakeClickHouse{}
	srv := httptest.NewServer(fake.handler(t))
	defer srv.Close()

	homes := t.TempDir()
	projects := filepath.Join(homes, "emo", ".claude", "projects")
	oldProj := filepath.Join(projects, "-home-emo-code")
	newProj := filepath.Join(projects, "-home-emo-other")
	for _, d := range []string{oldProj, newProj} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	oldFile := filepath.Join(oldProj, "5e55.jsonl")
	if err := os.WriteFile(oldFile, []byte(`{"type":"user","timestamp":"2026-10-01T10:00:00Z"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	cfg := ingestConfig{
		HomesRoot: homes,
		StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB:        dbConn{URL: srv.URL, User: "ingest", Password: "pw"},
		Budget:    1 << 20,
	}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(oldFile); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(newProj, "5e55.jsonl"), []byte(`{"type":"user","timestamp":"2026-10-02T10:00:00Z"}`+"\n"+`{"type":"user","timestamp":"2026-10-02T10:00:01Z"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if n := len(fake.rows("lines_in")); n != 3 {
		t.Fatalf("want 1 + 2 lines, got %d", n)
	}
}
