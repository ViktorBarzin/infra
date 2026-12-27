package main

import (
	"os"
	"path/filepath"
	"testing"
)

// movesFixture is one home with a Claude Code session in project -home-emo-code
// (transcript, tool result, subagent metadata, a workflow file) and a Codex
// rollout, ingested once.
type movesFixture struct {
	fake    *fakeClickHouse
	cfg     ingestConfig
	home    string
	oldProj string
	newProj string
	rollout string
	archive string
}

const movesSession = "5e55"

func newMovesFixture(t *testing.T) *movesFixture {
	t.Helper()
	fake, url, done := startFake(t)
	t.Cleanup(done)
	homes := t.TempDir()
	home := filepath.Join(homes, "emo")
	m := &movesFixture{fake: fake, home: home,
		oldProj: filepath.Join(home, ".claude/projects/-home-emo-code"),
		newProj: filepath.Join(home, ".claude/projects/-home-emo-code--worktrees-x"),
		rollout: filepath.Join(home, ".codex/sessions/2026/12/19/rollout-2026-12-19T19-30-05-"+fakeCodexThread+".jsonl"),
		archive: filepath.Join(home, ".codex/archived_sessions/rollout-2026-12-19T19-30-05-"+fakeCodexThread+".jsonl"),
	}
	files := map[string]string{
		filepath.Join(m.oldProj, movesSession+".jsonl"):                           `{"type":"user","timestamp":"2026-10-01T10:00:00Z"}` + "\n",
		filepath.Join(m.oldProj, movesSession, "tool-results", "bx.txt"):          "big output",
		filepath.Join(m.oldProj, movesSession, "subagents", "agent-a1.meta.json"): `{"agentType":"Explore"}`,
		filepath.Join(m.oldProj, movesSession, "workflows", "wf.json"):            `{"wf":1}`,
		m.rollout: `{"type":"session_meta","payload":{"id":"` + fakeCodexThread + `"}}` + "\n",
	}
	for p, body := range files {
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	for _, d := range []string{m.newProj, filepath.Dir(m.archive)} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	m.cfg = ingestConfig{HomesRoot: homes, StatePath: filepath.Join(t.TempDir(), "state.json"),
		DB: dbConn{URL: url, User: "ingest", Password: "pw"}, Budget: 1 << 20}
	m.ingest(t)
	return m
}

func (m *movesFixture) ingest(t *testing.T) {
	t.Helper()
	if _, err := runIngest(m.cfg); err != nil {
		t.Fatal(err)
	}
}

func (m *movesFixture) counts() map[string]int {
	out := map[string]int{}
	for _, tb := range []string{"lines_in", "files", "home_files", "codex_lines"} {
		out[tb] = len(m.fake.rows(tb))
	}
	return out
}

// move renames the session to the worktree project and archives the rollout,
// as Claude Code and Codex do.
func (m *movesFixture) move(t *testing.T) {
	t.Helper()
	for _, mv := range [][2]string{
		{filepath.Join(m.oldProj, movesSession+".jsonl"), filepath.Join(m.newProj, movesSession+".jsonl")},
		{filepath.Join(m.oldProj, movesSession), filepath.Join(m.newProj, movesSession)},
		{m.rollout, m.archive},
	} {
		if err := os.Rename(mv[0], mv[1]); err != nil {
			t.Fatal(err)
		}
	}
}

func appendLine(t *testing.T, p, line string) {
	t.Helper()
	f, err := os.OpenFile(p, os.O_APPEND|os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	if _, err := f.WriteString(line + "\n"); err != nil {
		t.Fatal(err)
	}
}

// Side files, other session files and Codex rollouts that moved are not sent
// again: a session entering a worktree or an archived Codex rollout adds no
// rows, and a line appended after the move is sent alone, under the new path.
func TestIngestDoesNotResendMovedSideFilesOrRollouts(t *testing.T) {
	m := newMovesFixture(t)
	before := m.counts()
	if before["files"] != 2 || before["home_files"] == 0 || before["codex_lines"] != 1 {
		t.Fatalf("fixture not ingested as expected: %v", before)
	}
	m.move(t)
	m.ingest(t)
	if after := m.counts(); after["files"] != before["files"] || after["home_files"] != before["home_files"] || after["codex_lines"] != before["codex_lines"] || after["lines_in"] != before["lines_in"] {
		t.Fatalf("moved files were sent again: before %v, after %v", before, after)
	}

	appendLine(t, m.archive, `{"type":"event_msg"}`)
	m.ingest(t)
	cl := m.fake.rows("codex_lines")
	if len(cl) != 2 {
		t.Fatalf("want the one appended rollout line, got %d rows", len(cl))
	}
	last := cl[1]
	if last["path"] != ".codex/archived_sessions/rollout-2026-12-19T19-30-05-"+fakeCodexThread+".jsonl" || last["generation"] != cl[0]["generation"] || last["byte_offset"].(float64) == 0 {
		t.Fatalf("appended line: %v (first %v)", last, cl[0])
	}
}

// After the moves, restore writes each file once: the session's files under
// the project its transcript is in now, the rollout in archived_sessions.
func TestRestoreWritesMovedFilesOnceAtTheirNewPath(t *testing.T) {
	m := newMovesFixture(t)
	m.move(t)
	appendLine(t, filepath.Join(m.newProj, movesSession+".jsonl"), `{"type":"assistant","timestamp":"2026-10-01T10:01:00Z"}`)
	appendLine(t, m.archive, `{"type":"event_msg"}`)
	m.ingest(t)

	dest := t.TempDir()
	if _, err := runRestore(newMemSource(m.fake), "emo", "", &dirSink{root: dest}, 100); err != nil {
		t.Fatal(err)
	}
	rel := func(p string) string { r, _ := filepath.Rel(m.home, p); return r }
	for _, p := range []string{
		filepath.Join(m.newProj, movesSession+".jsonl"),
		filepath.Join(m.newProj, movesSession, "tool-results", "bx.txt"),
		filepath.Join(m.newProj, movesSession, "subagents", "agent-a1.meta.json"),
		filepath.Join(m.newProj, movesSession, "workflows", "wf.json"),
		m.archive,
	} {
		want, _ := os.ReadFile(p)
		got, err := os.ReadFile(filepath.Join(dest, rel(p)))
		if err != nil || string(got) != string(want) {
			t.Errorf("%s: got %q (%v), want %q", rel(p), got, err, want)
		}
	}
	for _, gone := range []string{rel(m.oldProj), rel(m.rollout)} {
		if _, err := os.Stat(filepath.Join(dest, gone)); err == nil {
			t.Errorf("%s must not be restored: the files moved away from it", gone)
		}
	}
}

// Every workflow run of a session has its own journal.jsonl, all with
// agent_id "journal" and the same first line. Restore writes each one whole,
// at its own path.
func TestRestoreKeepsEachWorkflowJournal(t *testing.T) {
	m := newMovesFixture(t)
	runs := map[string]string{
		"wf_a": `{"type":"launched"}` + "\n" + `{"type":"started","label":"a"}` + "\n",
		"wf_b": `{"type":"launched"}` + "\n" + `{"type":"started","label":"b"}` + "\n",
	}
	for run, body := range runs {
		p := filepath.Join(m.oldProj, movesSession, "subagents", "workflows", run, "journal.jsonl")
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	m.ingest(t)
	dest := t.TempDir()
	if _, err := runRestore(newMemSource(m.fake), "emo", "", &dirSink{root: dest}, 100); err != nil {
		t.Fatal(err)
	}
	for run, body := range runs {
		rel := filepath.Join(".claude/projects/-home-emo-code", movesSession, "subagents", "workflows", run, "journal.jsonl")
		if got, err := os.ReadFile(filepath.Join(dest, rel)); err != nil || string(got) != body {
			t.Errorf("%s: got %q (%v), want %q", rel, got, err, body)
		}
	}
}
