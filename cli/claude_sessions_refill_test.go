package main

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

// refillStore answers the two reader queries from a fixed set of stored
// lines and records the inserts.
type refillStore struct {
	mu      sync.Mutex
	gaps    []refillGap
	stored  map[int64]string // byte_offset -> raw
	inserts []map[string]any
	tokens  []string
}

func (s *refillStore) handler(t *testing.T) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query().Get("query")
		switch {
		case strings.HasPrefix(q, "INSERT"):
			zr, err := gzip.NewReader(r.Body)
			if err != nil {
				t.Errorf("bad gzip: %v", err)
				return
			}
			body, _ := io.ReadAll(zr)
			s.mu.Lock()
			s.tokens = append(s.tokens, r.URL.Query().Get("insert_deduplication_token"))
			for _, l := range bytes.Split(bytes.TrimSpace(body), []byte("\n")) {
				var m map[string]any
				if err := json.Unmarshal(l, &m); err != nil {
					t.Errorf("not JSONEachRow: %v", err)
				}
				s.inserts = append(s.inserts, m)
			}
			s.mu.Unlock()
		case strings.Contains(q, "arrayConcat"):
			for _, g := range s.gaps {
				b, _ := json.Marshal(g)
				fmt.Fprintf(w, "%s\n", b)
			}
		case strings.Contains(q, "SHA256(raw)"):
			for _, k := range []string{"param_p", "param_n"} {
				var off int64
				fmt.Sscan(r.URL.Query().Get(k), &off)
				raw, ok := s.stored[off]
				if !ok {
					continue
				}
				sum := sha256.Sum256([]byte(raw))
				b, _ := json.Marshal(refillEdge{Offset: off, Plain: 1, Len: int64(len(raw)), Sha: strings.ToUpper(hex.EncodeToString(sum[:])), TsHint: "2026-12-07T13:00:00.000000Z"})
				fmt.Fprintf(w, "%s\n", b)
			}
		default:
			t.Errorf("unexpected query %q", q)
		}
	}
}

// refillFixture writes a transcript of four lines under a moved project
// directory and returns its path and each line's offset.
func refillFixture(t *testing.T) (homes, path string, lines []string, offs []int64) {
	homes = t.TempDir()
	proj := filepath.Join(homes, "wizard", ".claude", "projects", "-home-wizard-code-infra")
	if err := os.MkdirAll(proj, 0o755); err != nil {
		t.Fatal(err)
	}
	lines = []string{
		`{"type":"user","timestamp":"2026-12-07T13:00:00Z"}`,
		`{"type":"assistant","timestamp":"2026-12-07T13:00:01Z"}`,
		`{"type":"user","timestamp":"2026-12-07T13:00:02Z"}`,
		`{"type":"assistant","timestamp":"2026-12-07T13:00:03Z"}`,
	}
	var buf bytes.Buffer
	for _, l := range lines {
		offs = append(offs, int64(buf.Len()))
		buf.WriteString(l + "\n")
	}
	path = filepath.Join(proj, "0f23.jsonl")
	if err := os.WriteFile(path, buf.Bytes(), 0o644); err != nil {
		t.Fatal(err)
	}
	return homes, path, lines, offs
}

func TestRefillSendsTheMissingLinesFromDisk(t *testing.T) {
	homes, path, lines, offs := refillFixture(t)
	// The store holds lines 0 and 3; lines 1 and 2 are the hole.
	store := &refillStore{
		stored: map[int64]string{offs[0]: lines[0], offs[3]: lines[3]},
		gaps:   []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3]}},
	}
	srv := httptest.NewServer(store.handler(t))
	defer srv.Close()
	var out bytes.Buffer
	st, err := runRefill(refillConfig{HomesRoot: homes, Reader: dbConn{URL: srv.URL, User: "reader", Password: "pw"},
		Ingest: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Out: &out})
	if err != nil {
		t.Fatal(err)
	}
	if st.Filled != 1 || st.Lines != 2 || st.Skipped != 0 {
		t.Fatalf("stats %+v, output %s", st, out.String())
	}
	if len(store.inserts) != 2 {
		t.Fatalf("inserted %d rows, want 2", len(store.inserts))
	}
	for i, want := range []int{1, 2} {
		r := store.inserts[i]
		if r["raw"] != lines[want] || int64(r["byte_offset"].(float64)) != offs[want] || r["file"] != path ||
			r["session_id"] != "0f23" || r["project"] != "-home-wizard-code-infra" || r["os_user"] != "wizard" {
			t.Errorf("row %d = %v", i, r)
		}
	}
	if !strings.HasSuffix(store.tokens[0], ":refill:"+fmt.Sprint(offs[1])) {
		t.Errorf("token %q", store.tokens[0])
	}
}

func TestRefillLeavesAHoleAloneWhenTheFileDiffers(t *testing.T) {
	homes, _, lines, offs := refillFixture(t)
	cases := map[string]*refillStore{
		// The stored line after the hole is not what the file holds there.
		"next differs": {stored: map[int64]string{offs[0]: lines[0], offs[3]: strings.Replace(lines[3], "03Z", "09Z", 1)},
			gaps: []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3]}}},
		// The stored line before the hole differs.
		"prev differs": {stored: map[int64]string{offs[0]: strings.Replace(lines[0], "00Z", "07Z", 1), offs[3]: lines[3]},
			gaps: []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3]}}},
		// The hole ends inside a line of the file.
		"not a boundary": {stored: map[int64]string{offs[0]: lines[0], offs[3] + 2: lines[3][2:]},
			gaps: []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3] + 2}}},
		// No file with that name.
		"gone": {stored: map[int64]string{offs[0]: lines[0], offs[3]: lines[3]},
			gaps: []refillGap{{Session: "7777", Rel: "7777.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3]}}},
	}
	for name, store := range cases {
		t.Run(name, func(t *testing.T) {
			srv := httptest.NewServer(store.handler(t))
			defer srv.Close()
			var out bytes.Buffer
			st, err := runRefill(refillConfig{HomesRoot: homes, Reader: dbConn{URL: srv.URL, User: "reader", Password: "pw"},
				Ingest: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Out: &out})
			if err != nil {
				t.Fatal(err)
			}
			if st.Skipped != 1 || len(store.inserts) != 0 {
				t.Fatalf("stats %+v, %d rows inserted, output %s", st, len(store.inserts), out.String())
			}
			if !strings.Contains(out.String(), "status=skipped") {
				t.Errorf("output %s", out.String())
			}
		})
	}
}

func TestRefillSkipsANameFoundInTwoProjects(t *testing.T) {
	homes, path, lines, offs := refillFixture(t)
	other := filepath.Join(homes, "wizard", ".claude", "projects", "-home-wizard-code-infra--worktrees-x")
	if err := os.MkdirAll(other, 0o755); err != nil {
		t.Fatal(err)
	}
	b, _ := os.ReadFile(path)
	if err := os.WriteFile(filepath.Join(other, "0f23.jsonl"), b, 0o644); err != nil {
		t.Fatal(err)
	}
	store := &refillStore{stored: map[int64]string{offs[0]: lines[0], offs[3]: lines[3]},
		gaps: []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3]}}}
	srv := httptest.NewServer(store.handler(t))
	defer srv.Close()
	var out bytes.Buffer
	st, err := runRefill(refillConfig{HomesRoot: homes, Reader: dbConn{URL: srv.URL, User: "reader", Password: "pw"},
		Ingest: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Out: &out})
	if err != nil {
		t.Fatal(err)
	}
	if st.Skipped != 1 || len(store.inserts) != 0 || !strings.Contains(out.String(), "2 files with this name") {
		t.Fatalf("stats %+v, output %s", st, out.String())
	}
}

func TestRefillFillsAHoleAtTheStart(t *testing.T) {
	homes, _, lines, offs := refillFixture(t)
	store := &refillStore{stored: map[int64]string{offs[2]: lines[2]},
		gaps: []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: -1, Start: 0, End: offs[2]}}}
	srv := httptest.NewServer(store.handler(t))
	defer srv.Close()
	var out bytes.Buffer
	st, err := runRefill(refillConfig{HomesRoot: homes, Reader: dbConn{URL: srv.URL, User: "reader", Password: "pw"},
		Ingest: dbConn{URL: srv.URL, User: "ingest", Password: "pw"}, Out: &out})
	if err != nil {
		t.Fatal(err)
	}
	if st.Filled != 1 || len(store.inserts) != 2 || store.inserts[0]["raw"] != lines[0] {
		t.Fatalf("stats %+v, rows %v, output %s", st, store.inserts, out.String())
	}
}

func TestRefillDryRunInsertsNothing(t *testing.T) {
	homes, _, lines, offs := refillFixture(t)
	store := &refillStore{stored: map[int64]string{offs[0]: lines[0], offs[3]: lines[3]},
		gaps: []refillGap{{Session: "0f23", Rel: "0f23.jsonl", PrevOff: offs[0], Start: offs[1], End: offs[3]}}}
	srv := httptest.NewServer(store.handler(t))
	defer srv.Close()
	var out bytes.Buffer
	st, err := runRefill(refillConfig{HomesRoot: homes, DryRun: true, Reader: dbConn{URL: srv.URL, User: "reader", Password: "pw"}, Out: &out})
	if err != nil {
		t.Fatal(err)
	}
	if st.Filled != 1 || st.Lines != 2 || len(store.inserts) != 0 || !strings.Contains(out.String(), "status=would-fill") {
		t.Fatalf("stats %+v, output %s", st, out.String())
	}
}
