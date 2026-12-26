package main

import (
	"io/fs"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"testing"
	"time"
)

// Synthetic ids and paths only: this repo is public.
const (
	fakePiSession   = "0000aaaa-1111-4222-8333-444455556666"
	fakePiRun       = "9999bbbb-2222-4333-8444-555566667777"
	fakePiFork      = "7777cccc-3333-4444-8555-666677778888"
	fakeCodexThread = "1234abcd-5678-4def-8abc-0123456789ab"
	fakePiSlug      = "--home-emo-code-demo--"
)

func TestClassifyAgentHomeFiles(t *testing.T) {
	home := "/home/emo"
	sess := ".pi/agent/sessions/" + fakePiSlug + "/"
	main := sess + "2026-12-18T10-00-00-000Z_" + fakePiSession + ".jsonl"
	run := sess + "2026-12-18T10-00-00-000Z_" + fakePiSession + "/" + fakePiRun + "/run-0/session.jsonl"
	fork := sess + "2026-12-18T10-00-00-000Z_" + fakePiSession + "/forks/" + fakePiRun + "/2026-12-18T10-05-00-000Z_" + fakePiFork + ".jsonl"
	art := sess + "subagent-artifacts/" + fakePiRun + "_worker_0_"
	cases := []struct {
		rel  string
		want homeClass
		info pathInfo
	}{
		{main, homePi, pathInfo{Project: fakePiSlug, Session: fakePiSession}},
		{run, homePi, pathInfo{Project: fakePiSlug, Session: fakePiSession, Agent: fakePiRun + "/run-0"}},
		{fork, homePi, pathInfo{Project: fakePiSlug, Session: fakePiSession, Agent: "forks/" + fakePiRun + "/2026-12-18T10-05-00-000Z_" + fakePiFork}},
		{art + "transcript.jsonl", homeAppend, pathInfo{}},
		{art + "meta.json", homeWhole, pathInfo{}},
		{art + "input.md", homeWhole, pathInfo{}},
		{art + "output.md", homeWhole, pathInfo{}},
		{sess + "subagent-artifacts/outputs/" + fakePiRun + "/context.md", homeWhole, pathInfo{}},
		{sess + "subagent-artifacts/.last-cleanup", homeWhole, pathInfo{}},
		{".pi/agent/auth.json", homeSkip, pathInfo{}},
		{".pi/agent/mcp-auth.json", homeSkip, pathInfo{}},
		{".pi/agent/models.json", homeSkip, pathInfo{}},
		{".pi/agent/models-store.json", homeSkip, pathInfo{}},
		{".pi/agent/mcp.json", homeSkip, pathInfo{}},
		{".pi/agent/web-search.json", homeSkip, pathInfo{}},
		{".pi/agent/settings.json", homeWhole, pathInfo{}},
		{".pi/agent/fabric.json", homeWhole, pathInfo{}},
		{".pi/agent/trust.json", homeWhole, pathInfo{}},
		{".pi/agent/extensions/orca-agent-status.ts", homeWhole, pathInfo{}},
		{".pi/agent/missions/index/m.json", homeWhole, pathInfo{}},
		{".codex/sessions/2026/12/19/rollout-2026-12-19T19-30-05-" + fakeCodexThread + ".jsonl", homeCodex, pathInfo{Session: fakeCodexThread}},
		{".codex/archived_sessions/rollout-2026-12-19T19-30-05-" + fakeCodexThread + ".jsonl", homeCodex, pathInfo{Session: fakeCodexThread}},
		{".codex/sessions/2026/11/01/rollout-2026-11-01T10-00-00-abc.jsonl", homeAppend, pathInfo{}},
		{".codex/history.jsonl", homeAppend, pathInfo{}},
		{".codex/session_index.jsonl", homeAppend, pathInfo{}},
		// A Pi-looking name outside sessions/ is not a session.
		{".pi/agent/other/2026-12-18T10-00-00-000Z_" + fakePiSession + ".jsonl", homeAppend, pathInfo{}},
	}
	for _, c := range cases {
		got, info := classifyHomeFile(home, filepath.Join(home, c.rel), c.rel)
		if got != c.want || info != c.info {
			t.Errorf("%s: got %d %+v, want %d %+v", c.rel, got, info, c.want, c.info)
		}
	}
}

func TestHomeKindPi(t *testing.T) {
	cases := map[string]string{
		".pi/agent/sessions/" + fakePiSlug + "/x.jsonl": "pi:sessions",
		".pi/agent/settings.json":                       "pi:settings.json",
		".pi/agent/extensions/subagent/config.json":     "pi:extensions",
		".claude/plans/p.md":                            "claude:plans",
		".codex/sessions/2026/12/19/r.jsonl":            "codex:sessions",
	}
	for rel, want := range cases {
		if got := homeKind(rel); got != want {
			t.Errorf("homeKind(%s) = %q, want %q", rel, got, want)
		}
	}
}

func writeFixture(t *testing.T, home string, files map[string]string) {
	t.Helper()
	for rel, body := range files {
		p := filepath.Join(home, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestWalkHomeSkipsPiCachesAndLinks(t *testing.T) {
	home := t.TempDir()
	writeFixture(t, home, map[string]string{
		".pi/agent/settings.json":                       `{"defaultModel":"m"}`,
		".pi/agent/npm/lib/node_modules/p/index.js":     "x",
		".pi/agent/git/github.com/o/r/README.md":        "x",
		".pi/agent/pi-blackhole/q-pending.json":         "{}",
		".pi/agent/pi-blackhole/q-pending.stale.json":   "{}",
		".pi/agent/extensions/orca-agent-status.ts":     "export {}",
		".pi/agent/pi-subagents/last-seen-version.json": `{"v":1}`,
		"shared/mcp.json":                               `{"servers":{}}`,
		"shared/AGENTS.md":                              "# a",
	})
	for link, target := range map[string]string{
		".pi/agent/mcp.json":            "../../shared/mcp.json",
		".pi/agent/AGENTS.md":           "../../shared/AGENTS.md",
		".pi/agent/extensions/lobby.js": "../../../shared/AGENTS.md",
		".pi/agent/pstack-models.md":    "../../shared/AGENTS.md",
	} {
		if err := os.Symlink(target, filepath.Join(home, link)); err != nil {
			t.Fatal(err)
		}
	}
	var got []string
	found, err := walkHome(home, func(abs, rel string, d fs.DirEntry) error {
		got = append(got, rel)
		return nil
	})
	if err != nil || !found {
		t.Fatalf("found=%v err=%v", found, err)
	}
	sort.Strings(got)
	want := []string{".pi/agent/extensions/orca-agent-status.ts", ".pi/agent/pi-subagents/last-seen-version.json", ".pi/agent/settings.json"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("walked %v, want %v", got, want)
	}
}

func appendTo(t *testing.T, p, s string) {
	t.Helper()
	f, err := os.OpenFile(p, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.WriteString(s); err != nil {
		t.Fatal(err)
	}
	f.Close()
	time.Sleep(10 * time.Millisecond)
}

func TestIngestPiSessions(t *testing.T) {
	fake, srvURL, done := startFake(t)
	defer done()
	homes := t.TempDir()
	home := filepath.Join(homes, "emo")
	sess := ".pi/agent/sessions/" + fakePiSlug + "/"
	mainRel := sess + "2026-12-18T10-00-00-000Z_" + fakePiSession + ".jsonl"
	runRel := sess + "2026-12-18T10-00-00-000Z_" + fakePiSession + "/" + fakePiRun + "/run-0/session.jsonl"
	artRel := sess + "subagent-artifacts/" + fakePiRun + "_worker_0_transcript.jsonl"
	header := `{"type":"session","version":3,"id":"` + fakePiSession + `","timestamp":"2026-12-18T10:00:00.000Z","cwd":"/home/emo/code/demo"}` + "\n"
	reply := `{"type":"message","id":"e1","parentId":null,"timestamp":"2026-12-18T10:00:01.000Z","message":{"role":"user","content":"hello"}}` + "\n"
	writeFixture(t, home, map[string]string{
		mainRel: header + reply,
		runRel:  `{"type":"session","version":3,"id":"r1","parentSession":"x","timestamp":"2026-12-18T10:01:00.000Z","cwd":"/home/emo/code/demo"}` + "\n",
		artRel:  `{"version":1,"recordType":"run","runId":"` + fakePiRun + `"}` + "\n",
		sess + "subagent-artifacts/" + fakePiRun + "_worker_0_meta.json": `{"runId":"r"}`,
		".pi/agent/settings.json":     `{"defaultModel":"m"}`,
		".pi/agent/fabric.json":       `{"configVersion":1}`,
		".pi/agent/auth.json":         `{"k":"fake"}`,
		".pi/agent/mcp-auth.json":     `{}`,
		".pi/agent/models.json":       `{}`,
		".pi/agent/models-store.json": `{}`,
		".pi/agent/mcp.json":          `{"servers":{}}`,
		".pi/agent/web-search.json":   `{"exaApiKey":"fake"}`,
		".pi/agent/npm/x.json":        `{}`,
	})
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: srvURL, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	st, err := runIngest(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if st.PiLines != 3 || st.HomeLines != 1 || st.Lines != 0 || st.CodexLines != 0 {
		t.Fatalf("stats: pi_lines=%d home_lines=%d lines=%d codex_lines=%d", st.PiLines, st.HomeLines, st.Lines, st.CodexLines)
	}
	if n := len(fake.rows("lines_in")); n != 0 {
		t.Fatalf("nothing from .pi may go to claude.lines_in, got %d rows", n)
	}
	byPath := map[string][]map[string]any{}
	for _, r := range fake.rows("pi_lines") {
		byPath[r["path"].(string)] = append(byPath[r["path"].(string)], r)
		if r["os_user"] != "emo" || r["project"] != fakePiSlug || r["session_id"] != fakePiSession || r["generation"] == "" || r["mtime"] == "" {
			t.Errorf("pi row columns wrong: %v", r)
		}
	}
	if m := byPath[mainRel]; len(m) != 2 || m[0]["agent_id"] != "" || m[1]["byte_offset"].(float64) != float64(len(header)) || m[1]["raw"] != strings.TrimSuffix(reply, "\n") {
		t.Fatalf("main file rows: %v", m)
	}
	if r := byPath[runRel]; len(r) != 1 || r[0]["agent_id"] != fakePiRun+"/run-0" {
		t.Fatalf("run file rows: %v", r)
	}
	hl := fake.rows("home_lines")
	if len(hl) != 1 || hl[0]["path"] != artRel {
		t.Fatalf("artifact transcript should go to home_lines: %v", hl)
	}
	stored := map[string]bool{}
	for _, r := range fake.rows("home_files") {
		stored[r["path"].(string)] = true
	}
	if !stored[".pi/agent/settings.json"] || !stored[".pi/agent/fabric.json"] || !stored[sess+"subagent-artifacts/"+fakePiRun+"_worker_0_meta.json"] {
		t.Errorf("whole Pi files missing: %v", stored)
	}
	for _, ins := range fake.inserts {
		for _, r := range ins.Rows {
			p, _ := r["path"].(string)
			switch strings.TrimPrefix(p, home+"/") {
			case ".pi/agent/auth.json", ".pi/agent/mcp-auth.json", ".pi/agent/models.json", ".pi/agent/models-store.json", ".pi/agent/mcp.json", ".pi/agent/web-search.json", ".pi/agent/npm/x.json":
				t.Errorf("%s must never be sent (%s)", p, ins.Query)
			}
		}
	}

	// An append sends only the new line, under the same generation.
	gen := byPath[mainRel][0]["generation"]
	before := len(fake.inserts)
	more := `{"type":"message","id":"e2","parentId":"e1","timestamp":"2026-12-18T10:00:02.000Z","message":{"role":"assistant","content":[{"type":"text","text":"hi"}],"usage":{"input":1,"output":1,"cost":{"total":0.01}}}}` + "\n"
	appendTo(t, filepath.Join(home, mainRel), more)
	st, err = runIngest(cfg)
	if err != nil {
		t.Fatal(err)
	}
	newRows := fake.rowsSince("pi_lines", before)
	if len(newRows) != 1 || newRows[0]["generation"] != gen || newRows[0]["byte_offset"].(float64) != float64(len(header)+len(reply)) || st.PiLines != 1 {
		t.Fatalf("append: %v (gen %v, pi_lines %d)", newRows, gen, st.PiLines)
	}
	for _, ins := range fake.inserts[before:] {
		if !strings.Contains(ins.Token, "#"+gen.(string)+":") {
			t.Errorf("dedup token %q does not name the generation", ins.Token)
		}
	}
}

func TestIngestCodexRollouts(t *testing.T) {
	fake, srvURL, done := startFake(t)
	defer done()
	homes := t.TempDir()
	home := filepath.Join(homes, "emo")
	rollRel := ".codex/sessions/2026/12/19/rollout-2026-12-19T19-30-05-" + fakeCodexThread + ".jsonl"
	l1 := `{"timestamp":"2026-12-19T19:30:05.000Z","type":"session_meta","payload":{"session_id":"` + fakeCodexThread + `","cwd":"/home/emo/code/demo"}}` + "\n"
	writeFixture(t, home, map[string]string{
		rollRel:                      l1,
		".codex/history.jsonl":       `{"session_id":"s","text":"hi"}` + "\n",
		".codex/session_index.jsonl": `{"id":"s"}` + "\n",
	})
	cfg := ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: srvURL, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	st, err := runIngest(cfg)
	if err != nil {
		t.Fatal(err)
	}
	if st.CodexLines != 1 || st.HomeLines != 2 || st.PiLines != 0 {
		t.Fatalf("stats: codex_lines=%d home_lines=%d pi_lines=%d", st.CodexLines, st.HomeLines, st.PiLines)
	}
	cl := fake.rows("codex_lines")
	if len(cl) != 1 || cl[0]["session_id"] != fakeCodexThread || cl[0]["path"] != rollRel || cl[0]["os_user"] != "emo" || cl[0]["generation"] == "" || cl[0]["byte_offset"].(float64) != 0 {
		t.Fatalf("codex rows: %v", cl)
	}
	if _, has := cl[0]["project"]; has {
		t.Errorf("codex_lines has no project column: %v", cl[0])
	}
	for _, r := range fake.rows("home_lines") {
		if r["path"] == rollRel {
			t.Fatalf("a rollout must not go to home_lines any more")
		}
	}
}

// The old binary stored a rollout in home_lines with a state entry holding
// its generation and offset. The backfill copies those rows into
// codex_lines; the new binary must carry on under the same generation.
func TestIngestCodexContinuesTheOldBinarysGeneration(t *testing.T) {
	fake, srvURL, done := startFake(t)
	defer done()
	homes := t.TempDir()
	home := filepath.Join(homes, "emo")
	rollRel := ".codex/archived_sessions/rollout-2026-12-19T19-30-05-" + fakeCodexThread + ".jsonl"
	l1 := `{"timestamp":"2026-12-19T19:30:05.000Z","type":"session_meta","payload":{}}` + "\n"
	l2 := `{"timestamp":"2026-12-19T19:30:06.000Z","type":"event_msg","payload":{"type":"task_started"}}` + "\n"
	writeFixture(t, home, map[string]string{rollRel: l1})
	abs := filepath.Join(home, rollRel)
	fi, err := os.Stat(abs)
	if err != nil {
		t.Fatal(err)
	}
	statePath := filepath.Join(t.TempDir(), "state.json")
	old := &ingestState{Files: map[string]*fileState{abs: {Inode: fi.Sys().(*syscall.Stat_t).Ino, Size: fi.Size(),
		MtimeNs: fi.ModTime().UnixNano(), Offset: int64(len(l1)), Gen: "123-456"}}}
	if err := saveState(statePath, old); err != nil {
		t.Fatal(err)
	}
	appendTo(t, abs, l2)
	cfg := ingestConfig{HomesRoot: homes, StatePath: statePath, DB: dbConn{URL: srvURL, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	st, err := runIngest(cfg)
	if err != nil {
		t.Fatal(err)
	}
	cl := fake.rows("codex_lines")
	if len(cl) != 1 || cl[0]["generation"] != "123-456" || cl[0]["byte_offset"].(float64) != float64(len(l1)) || st.CodexLines != 1 {
		t.Fatalf("want one row, generation 123-456 at offset %d; got %v", len(l1), cl)
	}
	if n := len(fake.rows("home_lines")); n != 0 {
		t.Fatalf("home_lines got %d rows", n)
	}
}
