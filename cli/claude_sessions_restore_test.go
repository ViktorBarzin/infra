package main

import (
	"archive/tar"
	"bytes"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

// memSource serves what the fake ClickHouse recorded, the way the real
// queries do: newest row per key, sorted, from/after paging.
type memSource struct {
	lines, files, hFiles, hLines, cLines, pLines []map[string]any
}

func newMemSource(f *fakeClickHouse) *memSource {
	return &memSource{lines: f.rows("lines_in"), files: f.rows("files"), hFiles: f.rows("home_files"), hLines: f.rows("home_lines"),
		cLines: f.rows("codex_lines"), pLines: f.rows("pi_lines")}
}

func (m *memSource) transcriptFiles(user, session string) ([]storedRef, error) {
	seen := map[string]storedRef{} // by session and agent; the latest row's file wins
	for _, r := range m.lines {
		if r["os_user"] != user || (session != "" && r["session_id"] != session) {
			continue
		}
		agent, _ := r["agent_id"].(string)
		_, tail, _ := sessionTailOf(r["file"].(string))
		seen[r["session_id"].(string)+"/"+tail] = storedRef{Path: r["file"].(string), Session: r["session_id"].(string), Agent: agent, Tail: tail, MtimeMs: 1_700_000_000_000}
	}
	var out []storedRef
	for _, k := range sortedRefKeys(seen) {
		ref := seen[k]
		lines := m.linesOf(m.lines, m.transcriptMatch(user, []storedRef{ref}), 0, math.MaxUint64, -1)
		ref.Lines = uint64(len(lines))
		ref.Last = lines[len(lines)-1].Offset
		out = append(out, ref)
	}
	return out, nil
}

// withLast sets each ref's Last and Lines from the rows of its generation,
// as max(byte_offset) and uniqExact(byte_offset) do.
func (m *memSource) withLast(refs []storedRef, rows []map[string]any, match func(storedRef) func(map[string]any) bool) []storedRef {
	for i := range refs {
		offs := map[uint64]bool{}
		for _, r := range rows {
			if match(refs[i])(r) && r["generation"] == refs[i].Generation {
				o := uint64(r["byte_offset"].(float64))
				offs[o] = true
				refs[i].Last = max(refs[i].Last, o)
			}
		}
		refs[i].Lines = uint64(len(offs))
	}
	return refs
}

// linesOf returns the newest row per file and offset in [from, to), sorted
// by file and offset, at most limit rows (-1: all).
func (m *memSource) linesOf(rows []map[string]any, match func(map[string]any) bool, from, to uint64, limit int) []storedLine {
	byKey := map[storedLine]string{}
	for _, r := range rows {
		if match(r) {
			agent, _ := r["agent_id"].(string)
			tail := ""
			if f, ok := r["file"].(string); ok {
				_, tail, _ = sessionTailOf(f)
			}
			byKey[storedLine{Agent: agent, Tail: tail, Offset: uint64(r["byte_offset"].(float64))}] = r["raw"].(string) // later rows win
		}
	}
	var keys []storedLine
	for k := range byKey {
		if k.Offset >= from && k.Offset < to {
			keys = append(keys, k)
		}
	}
	sort.Slice(keys, func(i, j int) bool {
		a, b := keys[i], keys[j]
		if a.Agent != b.Agent {
			return a.Agent < b.Agent
		}
		if a.Tail != b.Tail {
			return a.Tail < b.Tail
		}
		return a.Offset < b.Offset
	})
	var out []storedLine
	for _, k := range keys {
		if len(out) == limit {
			break
		}
		k.Raw = byKey[k]
		out = append(out, k)
	}
	return out
}

func (m *memSource) transcriptMatch(user string, files []storedRef) func(map[string]any) bool {
	return func(r map[string]any) bool {
		agent, _ := r["agent_id"].(string)
		_, tail, _ := sessionTailOf(r["file"].(string))
		for _, f := range files {
			if r["os_user"] == user && r["session_id"] == f.Session && agent == f.Agent && tail == f.Tail {
				return true
			}
		}
		return false
	}
}

func (m *memSource) transcriptLines(user string, files []storedRef, from, to uint64, limit int) ([]storedLine, error) {
	return m.linesOf(m.lines, m.transcriptMatch(user, files), from, to, limit), nil
}

func (m *memSource) pageFiles(rows []map[string]any, match func(map[string]any) bool, after string, limit int) []storedFile {
	latest := map[string]storedFile{}
	for _, r := range rows {
		if !match(r) {
			continue
		}
		f := storedFile{Path: r["path"].(string), MtimeMs: 1_700_000_000_000, Content: r["content"].(string), Encoding: "text"}
		if v, ok := r["mode"].(float64); ok {
			f.Mode = uint32(v)
		}
		if v, ok := r["encoding"].(string); ok {
			f.Encoding = v
		}
		if v, ok := r["redacted"].(bool); ok {
			f.Redacted = v
		}
		// One copy per file a session's move left under several projects:
		// the newest, as the real query reads.
		key := f.Path
		if k, ok := moveKey("/" + f.Path); ok {
			key = k
		}
		latest[key] = f
	}
	var out []storedFile
	byPath := map[string]storedFile{}
	for _, f := range latest {
		byPath[f.Path] = f
	}
	for _, k := range sortedFileKeys(byPath) {
		if k > after && len(out) < limit {
			out = append(out, byPath[k])
		}
	}
	return out
}

func (m *memSource) sideFiles(user, session, after string, limit int) ([]storedFile, error) {
	return m.pageFiles(m.files, func(r map[string]any) bool {
		return r["os_user"] == user && (session == "" || r["session_id"] == session)
	}, after, limit), nil
}

func (m *memSource) homeFiles(user, session, after string, limit int) ([]storedFile, error) {
	return m.pageFiles(m.hFiles, func(r map[string]any) bool {
		p := r["path"].(string)
		return r["os_user"] == user && (session == "" || strings.Contains(p, "/"+session+"/") || strings.Contains(p, "_"+session+"/"))
	}, after, limit), nil
}

func (m *memSource) homeLineFiles(user, session string) ([]storedRef, error) {
	seen := map[string]storedRef{}
	for _, r := range m.hLines {
		if r["os_user"] != user || (session != "" && !strings.Contains(r["path"].(string), session)) {
			continue
		}
		seen[r["path"].(string)] = storedRef{Path: r["path"].(string), Generation: r["generation"].(string), MtimeMs: 1_700_000_000_000}
	}
	var out []storedRef
	for _, k := range sortedRefKeys(seen) {
		out = append(out, seen[k])
	}
	return m.withLast(out, m.hLines, func(ref storedRef) func(map[string]any) bool {
		return func(r map[string]any) bool { return r["os_user"] == user && r["path"] == ref.Path }
	}), nil
}

func (m *memSource) homeLines(user string, ref storedRef, from, to uint64, limit int) ([]storedLine, error) {
	return m.linesOf(m.hLines, func(r map[string]any) bool {
		return r["os_user"] == user && r["path"] == ref.Path && r["generation"] == ref.Generation
	}, from, to, limit), nil
}

func (m *memSource) agentRows(t agentLinesTable) []map[string]any {
	if t == piLinesTable {
		return m.pLines
	}
	return m.cLines
}

// agentLineFiles keeps the generation of the newest row per path, as
// argMax(generation, ingested_at) does.
func (m *memSource) agentLineFiles(t agentLinesTable, user, session string) ([]storedRef, error) {
	seen := map[string]storedRef{}
	for _, r := range m.agentRows(t) {
		if r["os_user"] != user || (session != "" && r["session_id"] != session) {
			continue
		}
		p := r["path"].(string)
		key := p
		if t == codexLinesTable {
			key = r["session_id"].(string) // one rollout per session, at its newest path
		}
		seen[key] = storedRef{Path: p, Session: r["session_id"].(string), Generation: r["generation"].(string), MtimeMs: 1_700_000_000_000}
	}
	var out []storedRef
	for _, k := range sortedRefKeys(seen) {
		out = append(out, seen[k])
	}
	return m.withLast(out, m.agentRows(t), func(ref storedRef) func(map[string]any) bool {
		return func(r map[string]any) bool {
			return r["os_user"] == user && r["session_id"] == ref.Session && (t == codexLinesTable || r["path"] == ref.Path)
		}
	}), nil
}

func (m *memSource) agentLines(t agentLinesTable, user string, ref storedRef, from, to uint64, limit int) ([]storedLine, error) {
	return m.linesOf(m.agentRows(t), func(r map[string]any) bool {
		return r["os_user"] == user && r["session_id"] == ref.Session && (t == codexLinesTable || r["path"] == ref.Path) && r["generation"] == ref.Generation
	}, from, to, limit), nil
}

func sortedRefKeys(m map[string]storedRef) []string {
	var k []string
	for x := range m {
		k = append(k, x)
	}
	sort.Strings(k)
	return k
}

func sortedFileKeys(m map[string]storedFile) []string {
	var k []string
	for x := range m {
		k = append(k, x)
	}
	sort.Strings(k)
	return k
}

// ingestFixture runs the real ingest over agentHomeFixture and returns what
// the store would hold.
func ingestFixture(t *testing.T) (*memSource, string) {
	t.Helper()
	fake, url, done := startFake(t)
	defer done()
	homes, home := agentHomeFixture(t)
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: url, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	return newMemSource(fake), home
}

func TestRestoreRoundTrip(t *testing.T) {
	src, home := ingestFixture(t)
	dest := t.TempDir()
	smallLinePages(t, 2, 1<<20)
	st, err := runRestore(src, "emo", "", &dirSink{root: dest}, 2) // page size 2 exercises paging
	if err != nil {
		t.Fatal(err)
	}
	for _, rel := range []string{
		".claude/history.jsonl",
		".claude/plans/p.md",
		".claude/file-history/5e55/abc@v1",
		".claude/projects/-home-emo-code/5e55.jsonl",
		".claude/projects/-home-emo-code/5e55/workflows/wf.json",
		".codex/sessions/2026/11/01/rollout-x.jsonl",
	} {
		want, _ := os.ReadFile(filepath.Join(home, rel))
		got, err := os.ReadFile(filepath.Join(dest, rel))
		if err != nil || !bytes.Equal(got, want) {
			t.Errorf("%s: got %q (%v), want %q", rel, got, err, want)
		}
	}
	for _, never := range []string{".claude/.credentials.json", ".codex/auth.json", ".claude/cache/changelog.md", ".claude/settings.json.from-store"} {
		if _, err := os.Stat(filepath.Join(dest, never)); err == nil {
			t.Errorf("%s must not be restored", never)
		}
	}
	// The redacted settings file comes back under its real name, without the
	// redacted key, so provisioning can fill it from Vault.
	red, err := os.ReadFile(filepath.Join(dest, ".claude/settings.json"))
	if err != nil || strings.Contains(string(red), "k-1") || strings.Contains(string(red), "MEMORY_API_KEY") || strings.Contains(string(red), redactedValue) || !strings.Contains(string(red), "opus") {
		t.Errorf("redacted settings should come back under the real name without the secret: %q %v", red, err)
	}
	if len(st.Redacted) != 1 || st.Written != 7 {
		t.Errorf("stats %+v", st)
	}
	fi, _ := os.Stat(filepath.Join(dest, ".claude/plans/p.md"))
	if fi.Mode().Perm() != 0o640 {
		t.Errorf("mode = %v, want 0640", fi.Mode().Perm())
	}

	// A second restore leaves what is there alone.
	st, err = runRestore(src, "emo", "", &dirSink{root: dest}, 100)
	if err != nil || st.Written != 0 || st.Skipped != 7 || len(st.Beside) != 0 {
		t.Fatalf("second run: %+v %v", st, err)
	}

	// A settings file of the user's own that differs gets the stored copy
	// beside it.
	os.WriteFile(filepath.Join(dest, ".claude/settings.json"), []byte(`{"theme":"dark"}`), 0o600)
	st, err = runRestore(src, "emo", "", &dirSink{root: dest}, 100)
	if err != nil || len(st.Beside) != 1 || st.Beside[0] != ".claude/settings.json.from-store" {
		t.Fatalf("third run: %+v %v", st, err)
	}
	if b, _ := os.ReadFile(filepath.Join(dest, ".claude/settings.json")); string(b) != `{"theme":"dark"}` {
		t.Fatalf("the user's file was changed: %q", b)
	}
	if b, _ := os.ReadFile(filepath.Join(dest, ".claude/settings.json.from-store")); !strings.Contains(string(b), "opus") {
		t.Fatalf("beside copy %q", b)
	}
}

func TestRestoreOneSession(t *testing.T) {
	src, _ := ingestFixture(t)
	dest := t.TempDir()
	st, err := runRestore(src, "emo", "5e55", &dirSink{root: dest}, 100)
	if err != nil {
		t.Fatal(err)
	}
	for _, rel := range []string{".claude/projects/-home-emo-code/5e55.jsonl", ".claude/file-history/5e55/abc@v1",
		".claude/projects/-home-emo-code/5e55/workflows/wf.json"} {
		if _, err := os.Stat(filepath.Join(dest, rel)); err != nil {
			t.Errorf("%s missing: %v", rel, err)
		}
	}
	for _, rel := range []string{".claude/history.jsonl", ".claude/plans/p.md"} {
		if _, err := os.Stat(filepath.Join(dest, rel)); err == nil {
			t.Errorf("%s is not part of the session", rel)
		}
	}
	if st.Written != 3 {
		t.Errorf("stats %+v", st)
	}
}

func TestRestoreTar(t *testing.T) {
	src, home := ingestFixture(t)
	var buf bytes.Buffer
	sink := newTarSink(&buf)
	if _, err := runRestore(src, "emo", "", sink, 100); err != nil {
		t.Fatal(err)
	}
	if err := sink.Close(); err != nil {
		t.Fatal(err)
	}
	tr := tar.NewReader(&buf)
	got := map[string][]byte{}
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		if h.Typeflag == tar.TypeReg {
			b, _ := io.ReadAll(tr)
			got[h.Name] = b
		} else if h.Typeflag == tar.TypeDir && h.Mode != 0o700 {
			t.Errorf("dir %s mode %o", h.Name, h.Mode)
		}
	}
	want, _ := os.ReadFile(filepath.Join(home, ".claude/projects/-home-emo-code/5e55.jsonl"))
	if !bytes.Equal(got[".claude/projects/-home-emo-code/5e55.jsonl"], want) || len(got) != 7 {
		t.Fatalf("tar entries %v", len(got))
	}
}

type evilSource struct{ memSource }

func (evilSource) homeFiles(user, session, after string, limit int) ([]storedFile, error) {
	if after != "" {
		return nil, nil
	}
	return []storedFile{
		{Path: "../../etc/evil", Encoding: "text", Content: "x"},
		{Path: ".claude/../../evil", Encoding: "text", Content: "x"},
		{Path: "/abs/evil", Encoding: "text", Content: "x"},
		{Path: ".bashrc", Encoding: "text", Content: "x"},
		{Path: ".claude/big.bin", Encoding: "omitted"},
	}, nil
}

func TestRestoreRefusesPathsOutsideTheAgentDirs(t *testing.T) {
	dest := filepath.Join(t.TempDir(), "home")
	os.Mkdir(dest, 0o700)
	st, err := runRestore(&evilSource{}, "emo", "", &dirSink{root: dest}, 100)
	if err != nil {
		t.Fatal(err)
	}
	if st.Written != 0 || st.Refused != 4 || st.Omitted != 1 {
		t.Fatalf("stats %+v", st)
	}
	if _, err := os.Stat(filepath.Join(filepath.Dir(dest), "evil")); err == nil {
		t.Fatal("a path escaped the target")
	}
}

func TestTranscriptRel(t *testing.T) {
	cases := map[string]string{
		"/home/emo/.claude/projects/p/s.jsonl":      ".claude/projects/p/s.jsonl",
		"/srv/homes/emo/.claude/projects/p/s.jsonl": ".claude/projects/p/s.jsonl",
		"/home/wizard/.claude/projects/p/s.jsonl":   "",
		"/home/emo/notes.txt":                       "",
	}
	for abs, want := range cases {
		if got := transcriptRel("emo", abs); got != want {
			t.Errorf("%s -> %q, want %q", abs, got, want)
		}
	}
}

// The SQL source pages with keyset queries and passes user input only as
// query parameters.
func TestSQLSourceUsesParameters(t *testing.T) {
	var queries []string
	var params []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r.ParseForm()
		q := r.URL.Query()
		queries = append(queries, q.Get("query"))
		params = append(params, q.Get("param_u")+"|"+q.Get("param_s")+"|"+q.Get("param_f"))
		if strings.Contains(q.Get("query"), "byte_offset >= 0") {
			io.WriteString(w, `{"byte_offset":0,"raw":"{\"a\":1}"}`+"\n"+`{"byte_offset":8,"raw":"{\"b\":2}"}`+"\n")
		}
	}))
	defer srv.Close()
	src := sqlSource{db: dbConn{URL: srv.URL, User: "reader", Password: "pw"}}
	got, err := src.transcriptLines("emo", []storedRef{{Path: "/home/emo/.claude/projects/p/s.jsonl", Session: "s", Agent: "agent-x'; DROP"}}, 0, 100, 50)
	if err != nil || len(got) != 2 || got[1].Offset != 8 || got[1].Raw != `{"b":2}` {
		t.Fatalf("got %+v %v", got, err)
	}
	if strings.Contains(queries[0], "DROP") || !strings.Contains(params[0], "DROP") {
		t.Fatalf("user input must travel as a parameter: %q %q", queries[0], params[0])
	}
}

// Synthetic Pi and Codex files: invented ids, paths and text.
const (
	testPiSid    = "0a1b2c3d-0000-4000-8000-000000000001"
	testPiDir    = ".pi/agent/sessions/--home-emo-code--/2026-12-01T10-00-00-000Z_" + testPiSid
	testPiMain   = testPiDir + ".jsonl"
	testPiRun    = testPiDir + "/r1a2b3c4/run-0/session.jsonl"
	testPiFork   = testPiDir + "/forks/r5e6f7a8/2026-12-01T10-05-00-000Z_0a1b2c3d-0000-4000-8000-0000000000f1.jsonl"
	testPiCtx    = testPiDir + "/context.md"
	testPiArt    = ".pi/agent/sessions/--home-emo-code--/subagent-artifacts/r1a2b3c4_worker_output.md"
	testCodexSid = "0f0e0d0c-0000-4000-8000-00000000000a"
	testRollout  = ".codex/sessions/2026/12/01/rollout-2026-12-01T10-00-00-" + testCodexSid + ".jsonl"
)

// piCodexHomeFixture adds Pi and Codex session files to agentHomeFixture.
func piCodexHomeFixture(t *testing.T) (homes string, home string) {
	t.Helper()
	homes, home = agentHomeFixture(t)
	head := `{"type":"session","version":3,"id":"` + testPiSid + `","timestamp":"2026-12-01T10:00:00.000Z","cwd":"/home/emo/code"}` + "\n" +
		`{"type":"message","id":"a1","parentId":null,"message":{"role":"user","content":"list the files"}}` + "\n"
	files := map[string]string{
		testPiMain:             head + `{"type":"message","id":"a2","parentId":"a1","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"usage":{"input":3,"output":2,"cost":{"total":0.01}}}}` + "\n",
		testPiRun:              `{"type":"session","version":3,"id":"run-sid","parentSession":"` + testPiSid + `"}` + "\n" + `{"type":"message","id":"b1","message":{"role":"user","content":"sub task"}}` + "\n",
		testPiFork:             head + `{"type":"message","id":"c1","parentId":"a1","message":{"role":"user","content":"fork question"}}` + "\n",
		testPiCtx:              "# context\n",
		testPiArt:              "worker output\n",
		".pi/agent/trust.json": `{"/home/emo/code":true}`,
		".pi/agent/auth.json":  `{"provider":{"key":"never"}}`,
		testRollout:            `{"timestamp":"2026-12-01T10:00:00.000Z","type":"session_meta","payload":{"session_id":"` + testCodexSid + `"}}` + "\n" + `{"type":"event_msg","payload":{"type":"task_started"}}` + "\n",
	}
	for rel, body := range files {
		p := filepath.Join(home, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o640); err != nil {
			t.Fatal(err)
		}
	}
	return homes, home
}

func ingestPiCodexFixture(t *testing.T) (*memSource, string, string) {
	t.Helper()
	fake, url, done := startFake(t)
	defer done()
	homes, home := piCodexHomeFixture(t)
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: url, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	return newMemSource(fake), homes, home
}

// storedGen is the generation the store holds for rel in rows.
func storedGen(rows []map[string]any, rel string) string {
	for _, r := range rows {
		if r["path"] == rel {
			return r["generation"].(string)
		}
	}
	return ""
}

// Pi session files (main, run, fork) and a Codex rollout come back byte for
// byte from their own tables, with the stored generation for the ingest state.
func TestRestorePiAndCodexRoundTrip(t *testing.T) {
	src, _, home := ingestPiCodexFixture(t)
	if len(src.pLines) == 0 || len(src.cLines) == 0 {
		t.Fatalf("the ingest sent pi_lines=%d codex_lines=%d", len(src.pLines), len(src.cLines))
	}
	dest := t.TempDir()
	st, err := runRestore(src, "emo", "", &dirSink{root: dest}, 2)
	if err != nil {
		t.Fatal(err)
	}
	gens := map[string]string{}
	for _, f := range st.Files {
		gens[f.Rel] = f.Gen
	}
	for rel, rows := range map[string][]map[string]any{testPiMain: src.pLines, testPiRun: src.pLines, testPiFork: src.pLines, testRollout: src.cLines} {
		want, _ := os.ReadFile(filepath.Join(home, rel))
		got, err := os.ReadFile(filepath.Join(dest, rel))
		if err != nil || !bytes.Equal(got, want) {
			t.Errorf("%s: got %q (%v), want %q", rel, got, err, want)
		}
		if g := storedGen(rows, rel); g == "" || gens[rel] != g {
			t.Errorf("%s: restored with generation %q, stored %q", rel, gens[rel], g)
		}
	}
	for _, rel := range []string{testPiCtx, testPiArt, ".pi/agent/trust.json"} {
		want, _ := os.ReadFile(filepath.Join(home, rel))
		if got, err := os.ReadFile(filepath.Join(dest, rel)); err != nil || !bytes.Equal(got, want) {
			t.Errorf("%s: got %q (%v), want %q", rel, got, err, want)
		}
	}
	if _, err := os.Stat(filepath.Join(dest, ".pi/agent/auth.json")); err == nil {
		t.Error(".pi/agent/auth.json must not be restored")
	}
	if st.Refused != 0 || len(st.Gapped) != 0 {
		t.Errorf("stats %+v", st)
	}
}

func TestSafeRelAcceptsPiAgentOnly(t *testing.T) {
	for _, ok := range []string{".pi/agent/sessions/x.jsonl", ".pi/agent/settings.json", ".claude/x", ".codex/x"} {
		if !safeRel(ok) {
			t.Errorf("%s should be accepted", ok)
		}
	}
	for _, bad := range []string{".pi/other/x", ".pi/agent/../x", "/abs", ".pi/x", ".pi/agent", "../.pi/agent/x"} {
		if safeRel(bad) {
			t.Errorf("%s should be refused", bad)
		}
	}
}

// Until the backfill DELETE, a rollout is in home_lines and codex_lines; it
// goes into the tar once, from codex_lines.
func TestRestoreWritesARolloutInBothTablesOnce(t *testing.T) {
	src := &memSource{
		hLines: []map[string]any{{"os_user": "emo", "path": testRollout, "generation": "1-1", "byte_offset": float64(0), "raw": `{"from":"home_lines"}`}},
		cLines: []map[string]any{{"os_user": "emo", "session_id": testCodexSid, "path": testRollout, "generation": "1-1", "byte_offset": float64(0), "raw": `{"from":"codex_lines"}`}},
	}
	var buf bytes.Buffer
	sink := newTarSink(&buf)
	st, err := runRestore(src, "emo", "", sink, 100)
	if err != nil {
		t.Fatal(err)
	}
	if err := sink.Close(); err != nil {
		t.Fatal(err)
	}
	tr := tar.NewReader(&buf)
	var entries []string
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			t.Fatal(err)
		}
		if h.Typeflag == tar.TypeReg {
			b, _ := io.ReadAll(tr)
			entries = append(entries, h.Name+" "+string(b))
		}
	}
	if len(entries) != 1 || entries[0] != testRollout+" "+`{"from":"codex_lines"}`+"\n" || st.Written != 1 {
		t.Fatalf("entries %q, stats %+v", entries, st)
	}
}

// --session reaches a Pi session's lines and the files under its
// "<ISO>_<sid>/" directory, and nothing of another session.
func TestRestoreOnePiSession(t *testing.T) {
	src, _, _ := ingestPiCodexFixture(t)
	dest := t.TempDir()
	st, err := runRestore(src, "emo", testPiSid, &dirSink{root: dest}, 100)
	if err != nil {
		t.Fatal(err)
	}
	for _, rel := range []string{testPiMain, testPiRun, testPiFork, testPiCtx} {
		if _, err := os.Stat(filepath.Join(dest, rel)); err != nil {
			t.Errorf("%s missing: %v", rel, err)
		}
	}
	for _, rel := range []string{testRollout, testPiArt, ".pi/agent/trust.json", ".claude/history.jsonl"} {
		if _, err := os.Stat(filepath.Join(dest, rel)); err == nil {
			t.Errorf("%s is not part of the session", rel)
		}
	}
	if st.Written != 4 {
		t.Errorf("stats %+v", st)
	}
}

// --path with a Codex rollout restores it from codex_lines, and nothing else.
func TestRestorePathTakesACodexRollout(t *testing.T) {
	src, _, home := ingestPiCodexFixture(t)
	dest := t.TempDir()
	st, err := runRestore(onlyPaths(src, []string{testRollout}), "emo", "", &dirSink{root: dest}, 100)
	if err != nil {
		t.Fatal(err)
	}
	want, _ := os.ReadFile(filepath.Join(home, testRollout))
	if got, err := os.ReadFile(filepath.Join(dest, testRollout)); err != nil || !bytes.Equal(got, want) {
		t.Fatalf("rollout %q (%v), want %q", got, err, want)
	}
	if st.Written != 1 {
		t.Fatalf("stats %+v", st)
	}
}

// The agent line queries name the table from the typed const only, group by
// path and session_id, and read one generation with FINAL.
func TestSQLSourceAgentLineQueries(t *testing.T) {
	var queries []string
	var params []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		q := r.URL.Query()
		queries = append(queries, q.Get("query"))
		params = append(params, q.Get("param_u")+"|"+q.Get("param_s")+"|"+q.Get("param_p")+"|"+q.Get("param_g")+"|"+q.Get("param_only"))
		if strings.Contains(q.Get("query"), "GROUP BY") {
			io.WriteString(w, `{"path":"`+testPiMain+`","session_id":"`+testPiSid+`","generation":"7-8","mtime_ms":1700000000000}`+"\n")
		}
	}))
	defer srv.Close()
	src := sqlSource{db: dbConn{URL: srv.URL, User: "reader", Password: "pw"}, paths: []string{testPiMain}}
	refs, err := src.agentLineFiles(piLinesTable, "emo", testPiSid)
	if err != nil || len(refs) != 1 || refs[0].Generation != "7-8" || refs[0].Session != testPiSid {
		t.Fatalf("refs %+v %v", refs, err)
	}
	if _, err := src.agentLines(codexLinesTable, "emo", storedRef{Path: "p'; DROP", Session: "s", Generation: "g"}, 5, 100, 50); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(queries[0], "FROM claude.pi_lines ") || !strings.Contains(queries[0], "GROUP BY path, session_id") ||
		!strings.Contains(queries[0], "has({only:Array(String)}, path)") || params[0] != "emo|"+testPiSid+"|||['"+testPiMain+"']" {
		t.Errorf("agentLineFiles query %q params %q", queries[0], params[0])
	}
	if !strings.Contains(queries[1], "FROM claude.codex_lines FINAL") || !strings.Contains(queries[1], "generation = {g:String}") ||
		!strings.Contains(queries[1], "byte_offset >= 5") || strings.Contains(queries[1], "DROP") || params[1] != "emo|s|p'; DROP|g|" {
		t.Errorf("agentLines query %q params %q", queries[1], params[1])
	}
}

// A session that moved to another project directory comes back whole, once,
// at the path it was last stored under: the lines sent before the move are
// stored under the old path and only the later ones under the new path.
func TestRestoreJoinsAMovedSession(t *testing.T) {
	fake, url, done := startFake(t)
	defer done()
	homes := t.TempDir()
	projects := filepath.Join(homes, "emo", ".claude", "projects")
	oldProj := filepath.Join(projects, "-home-emo-code")
	newProj := filepath.Join(projects, "-home-emo-code--worktrees-x")
	for _, d := range []string{oldProj, newProj} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	first := `{"type":"user","timestamp":"2026-10-01T10:00:00Z"}` + "\n"
	later := `{"type":"assistant","timestamp":"2026-10-01T10:01:00Z"}` + "\n"
	if err := os.WriteFile(filepath.Join(oldProj, "5e55.jsonl"), []byte(first), 0o644); err != nil {
		t.Fatal(err)
	}
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: url, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(oldProj, "5e55.jsonl"), filepath.Join(newProj, "5e55.jsonl")); err != nil {
		t.Fatal(err)
	}
	f, _ := os.OpenFile(filepath.Join(newProj, "5e55.jsonl"), os.O_APPEND|os.O_WRONLY, 0)
	f.WriteString(later)
	f.Close()
	if _, err := runIngest(cfg); err != nil {
		t.Fatal(err)
	}

	dest := t.TempDir()
	st, err := runRestore(newMemSource(fake), "emo", "", &dirSink{root: dest}, 100)
	if err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(filepath.Join(dest, ".claude/projects/-home-emo-code--worktrees-x/5e55.jsonl"))
	if err != nil || string(got) != first+later || len(st.Gapped) != 0 {
		t.Fatalf("moved session: got %q (%v), gaps %v", got, err, st.Gapped)
	}
	if _, err := os.Stat(filepath.Join(dest, ".claude/projects/-home-emo-code/5e55.jsonl")); err == nil {
		t.Fatal("the old path must not be restored as well")
	}
}

// sessionTailOf splits a transcript path at its project directory, as the
// store's replaceRegexpOne does.
func sessionTailOf(path string) (root, tail string, ok bool) {
	i := strings.Index(path, projectsMarker)
	if i < 0 {
		return "", "", false
	}
	rest := path[i+len(projectsMarker):]
	j := strings.IndexByte(rest, '/')
	if j < 0 {
		return "", "", false
	}
	return path[:i+len(projectsMarker)], rest[j+1:], true
}
