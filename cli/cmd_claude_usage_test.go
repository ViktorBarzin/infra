package main

import (
	"encoding/json"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// writeTranscript lays down a Claude transcript in the on-disk layout the real
// ones use: ~/.claude/projects/<slug>/<session-uuid>.jsonl, one JSON object
// per line.
func writeTranscript(t *testing.T, home, project, session string, lines []map[string]interface{}) {
	t.Helper()
	dir := filepath.Join(home, ".claude", "projects", project)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	var b strings.Builder
	for _, l := range lines {
		enc, err := json.Marshal(l)
		if err != nil {
			t.Fatal(err)
		}
		b.Write(enc)
		b.WriteByte('\n')
	}
	if err := os.WriteFile(filepath.Join(dir, session+".jsonl"), []byte(b.String()), 0o644); err != nil {
		t.Fatal(err)
	}
}

func assistant(ts string, model string, in, out, cacheRead int, tools ...string) map[string]interface{} {
	content := []interface{}{}
	for _, name := range tools {
		content = append(content, map[string]interface{}{"type": "tool_use", "name": name})
	}
	return map[string]interface{}{
		"type": "assistant", "timestamp": ts,
		"message": map[string]interface{}{
			"model": model, "content": content,
			"usage": map[string]interface{}{
				"input_tokens": in, "output_tokens": out,
				"cache_read_input_tokens": cacheRead, "cache_creation_input_tokens": 0,
			},
		},
	}
}

func userTurn(ts string) map[string]interface{} {
	return map[string]interface{}{"type": "user", "timestamp": ts,
		"message": map[string]interface{}{"role": "user", "content": "do a thing"}}
}

func TestScanReportsPerUserTotals(t *testing.T) {
	home := t.TempDir()
	writeTranscript(t, home, "-home-x-code", "s1", []map[string]interface{}{
		userTurn("2026-08-15T10:00:00Z"),
		assistant("2026-08-15T10:00:05Z", "claude-opus-5", 10, 20, 100, "Bash", "Read"),
		assistant("2026-08-15T10:00:09Z", "claude-opus-5", 5, 7, 50, "Bash"),
	})

	got, err := scanTranscripts([]userRoot{{User: "emo", Home: home, Claude: true}}, time.Time{})
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	u := got.Users["emo"][harnessClaude]
	if u == nil {
		t.Fatal("no stats for emo")
	}
	if u.Sessions != 1 {
		t.Errorf("sessions = %d, want 1", u.Sessions)
	}
	if u.InputTokens != 15 || u.OutputTokens != 27 || u.CacheReadTokens != 150 {
		t.Errorf("tokens = in %d out %d cacheRead %d", u.InputTokens, u.OutputTokens, u.CacheReadTokens)
	}
	if u.Turns != 1 {
		t.Errorf("turns = %d, want 1 (one user message)", u.Turns)
	}
	if u.Tools["Bash"] != 2 || u.Tools["Read"] != 1 {
		t.Errorf("tools = %v, want Bash 2 / Read 1", u.Tools)
	}
	if u.Models["claude-opus-5"] != 2 {
		t.Errorf("models = %v", u.Models)
	}
}

// The comparison between users is the point, so one user's data must never be
// folded into another's.
func TestScanKeepsUsersSeparate(t *testing.T) {
	h1, h2 := t.TempDir(), t.TempDir()
	writeTranscript(t, h1, "p", "a", []map[string]interface{}{
		userTurn("2026-08-15T10:00:00Z"),
		assistant("2026-08-15T10:00:01Z", "claude-opus-5", 100, 10, 0, "Bash"),
	})
	writeTranscript(t, h2, "p", "b", []map[string]interface{}{
		userTurn("2026-08-15T11:00:00Z"),
		assistant("2026-08-15T11:00:01Z", "claude-opus-5", 1, 1, 0, "Edit"),
	})

	got, err := scanTranscripts([]userRoot{{User: "wizard", Home: h1, Claude: true}, {User: "emo", Home: h2, Claude: true}}, time.Time{})
	if err != nil {
		t.Fatal(err)
	}
	if got.Users["wizard"][harnessClaude].InputTokens != 100 || got.Users["emo"][harnessClaude].InputTokens != 1 {
		t.Errorf("totals bled between users: %+v", got.Users)
	}
	if got.Users["wizard"][harnessClaude].Tools["Edit"] != 0 {
		t.Error("emo's tool call was counted against wizard")
	}
}

func TestScanHonoursSinceCutoff(t *testing.T) {
	home := t.TempDir()
	writeTranscript(t, home, "p", "old", []map[string]interface{}{
		userTurn("2026-01-01T10:00:00Z"),
		assistant("2026-01-01T10:00:01Z", "claude-opus-5", 999, 999, 0, "Bash"),
	})
	writeTranscript(t, home, "p", "new", []map[string]interface{}{
		userTurn("2026-08-15T10:00:00Z"),
		assistant("2026-08-15T10:00:01Z", "claude-opus-5", 5, 5, 0, "Read"),
	})

	cutoff := time.Date(2026, 8, 1, 0, 0, 0, 0, time.UTC)
	got, err := scanTranscripts([]userRoot{{User: "emo", Home: home, Claude: true}}, cutoff)
	if err != nil {
		t.Fatal(err)
	}
	u := got.Users["emo"][harnessClaude]
	if u.InputTokens != 5 {
		t.Errorf("cutoff not applied: input tokens = %d, want 5", u.InputTokens)
	}
	if u.Tools["Bash"] != 0 {
		t.Error("a pre-cutoff tool call was counted")
	}
}

// 1.2 GB of transcripts across 1359 files includes plenty that are truncated,
// half-written, or not what we expect. One bad line must never abort the run.
func TestScanSurvivesMalformedInput(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, ".claude", "projects", "p")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	body := strings.Join([]string{
		`{"type":"user","timestamp":"2026-08-15T10:00:00Z"}`,
		`{"type":"assistant","timestamp":"2026-08-15T10:00:01Z","message":{"model":"m","usage":{"input_tokens":3}}}`,
		`not json at all`,
		`{"type":"assistant"`,
		``,
		`{"type":"assistant","timestamp":"nonsense","message":{"usage":{"output_tokens":4}}}`,
	}, "\n")
	if err := os.WriteFile(filepath.Join(dir, "s.jsonl"), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}

	got, err := scanTranscripts([]userRoot{{User: "emo", Home: home, Claude: true}}, time.Time{})
	if err != nil {
		t.Fatalf("a malformed line aborted the scan: %v", err)
	}
	if got.Users["emo"][harnessClaude].InputTokens != 3 {
		t.Errorf("good lines were not counted: %+v", got.Users["emo"][harnessClaude])
	}
	if got.Skipped == 0 {
		t.Error("malformed lines should be counted as skipped, not hidden")
	}
}

func TestScanIgnoresAnUnreadableHome(t *testing.T) {
	got, err := scanTranscripts([]userRoot{{User: "ghost", Home: "/nonexistent/nowhere", Claude: true, Pi: true}}, time.Time{})
	if err != nil {
		t.Fatalf("a missing home should not fail the run: %v", err)
	}
	if len(got.Users) != 0 {
		t.Errorf("expected no users, got %+v", got.Users)
	}
}

func TestRenderReportNamesEveryUserAndIsReadable(t *testing.T) {
	rep := &usageReport{Users: map[string]map[harness]*userStats{
		"wizard": {harnessClaude: {Sessions: 3, Turns: 9, InputTokens: 10, OutputTokens: 20,
			CacheReadTokens: 500, Tools: map[string]int{"Bash": 5}, Models: map[string]int{"claude-opus-5": 3}}},
		"emo": {harnessClaude: {Sessions: 1, Turns: 2, InputTokens: 1, OutputTokens: 2,
			Tools: map[string]int{"Read": 1}, Models: map[string]int{"claude-opus-5": 1}}},
	}}
	out := renderReport(rep)
	for _, want := range []string{"wizard", "emo", "Bash", "claude-opus-5", "Sessions"} {
		if !strings.Contains(out, want) {
			t.Errorf("report is missing %q:\n%s", want, out)
		}
	}
}

// Cache-read share is the efficiency number worth surfacing: it says how much
// context was reused rather than re-sent.
func TestCacheReadShare(t *testing.T) {
	u := &userStats{InputTokens: 100, CacheReadTokens: 900}
	if got := u.cacheReadShare(); got < 0.89 || got > 0.91 {
		t.Errorf("cacheReadShare = %v, want ~0.9", got)
	}
	empty := &userStats{}
	if got := empty.cacheReadShare(); got != 0 {
		t.Errorf("cacheReadShare on empty = %v, want 0 rather than NaN", got)
	}
}

// A --since window should not cost a full read of the corpus. A transcript's
// mtime is its last append, so a file older than the cutoff cannot contain a
// record inside the window and must be skipped unopened -- without this, a
// one-day query costs the same as a ninety-day one (measured: 35s over 1.2 GB),
// which reads as a hang.
func TestScanSkipsFilesOlderThanCutoff(t *testing.T) {
	home := t.TempDir()
	writeTranscript(t, home, "p", "stale", []map[string]interface{}{
		userTurn("2026-01-01T10:00:00Z"),
		assistant("2026-01-01T10:00:01Z", "claude-opus-5", 500, 500, 0, "Bash"),
	})
	writeTranscript(t, home, "p", "fresh", []map[string]interface{}{
		userTurn("2026-08-15T10:00:00Z"),
		assistant("2026-08-15T10:00:01Z", "claude-opus-5", 7, 7, 0, "Read"),
	})

	old := time.Date(2026, 1, 2, 0, 0, 0, 0, time.UTC)
	stale := filepath.Join(home, ".claude", "projects", "p", "stale.jsonl")
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}

	cutoff := time.Date(2026, 8, 1, 0, 0, 0, 0, time.UTC)
	got, err := scanTranscripts([]userRoot{{User: "emo", Home: home, Claude: true}}, cutoff)
	if err != nil {
		t.Fatal(err)
	}
	if got.Files[harnessClaude] != 1 {
		t.Errorf("opened %d files, want 1 — the stale one should be skipped by mtime", got.Files[harnessClaude])
	}
	if got.Users["emo"][harnessClaude].InputTokens != 7 {
		t.Errorf("wrong totals after skipping: %+v", got.Users["emo"][harnessClaude])
	}
}

// ---- Pi ----
//
// The fixtures below are typed copies of the on-disk Pi v3 session format
// (docs/session-format.md in the pi-coding-agent package). Every uuid, path and
// text in them is invented.

type piFixtureCost struct {
	Total float64 `json:"total"`
}

type piFixtureUsage struct {
	Input      int           `json:"input"`
	Output     int           `json:"output"`
	CacheRead  int           `json:"cacheRead"`
	CacheWrite int           `json:"cacheWrite"`
	Cost       piFixtureCost `json:"cost"`
}

type piFixtureBlock struct {
	Type string `json:"type"`
	Text string `json:"text,omitempty"`
	ID   string `json:"id,omitempty"`
	Name string `json:"name,omitempty"`
}

type piFixtureMessage struct {
	Role     string           `json:"role"`
	Model    string           `json:"model,omitempty"`
	Content  []piFixtureBlock `json:"content"`
	Usage    *piFixtureUsage  `json:"usage,omitempty"`
	ToolName string           `json:"toolName,omitempty"`
}

type piFixtureLine struct {
	Type          string            `json:"type"`
	ID            string            `json:"id,omitempty"`
	Timestamp     string            `json:"timestamp"`
	Cwd           string            `json:"cwd,omitempty"`
	ParentSession string            `json:"parentSession,omitempty"`
	Kind          string            `json:"kind,omitempty"`
	Model         string            `json:"model,omitempty"`
	Usage         *piFixtureUsage   `json:"usage,omitempty"`
	Message       *piFixtureMessage `json:"message,omitempty"`
}

const (
	piSlug    = "--home-x-code--"
	piMain    = "2026-12-18T10-00-00-000Z_0000aaaa-1111-7000-8000-000000000001"
	piModel   = "test-model-a"
	piModelB  = "test-model-b"
	piRunID   = "0000bbbb-2222-4000-8000-000000000002"
	piForkFID = "2026-12-18T11-00-00-000Z_0000cccc-3333-7000-8000-000000000003"
)

func piUse(in, out, cacheRead, cacheWrite int, cost float64) *piFixtureUsage {
	return &piFixtureUsage{Input: in, Output: out, CacheRead: cacheRead, CacheWrite: cacheWrite,
		Cost: piFixtureCost{Total: cost}}
}

func piHeader(id, ts string) piFixtureLine {
	return piFixtureLine{Type: "session", ID: id, Timestamp: ts, Cwd: "/home/x/code"}
}

func piUser(id, ts string) piFixtureLine {
	return piFixtureLine{Type: "message", ID: id, Timestamp: ts,
		Message: &piFixtureMessage{Role: "user", Content: []piFixtureBlock{{Type: "text", Text: "do a thing"}}}}
}

func piAssistant(id, ts string, u *piFixtureUsage, tools ...string) piFixtureLine {
	content := []piFixtureBlock{{Type: "thinking"}, {Type: "text", Text: "ok"}}
	for i, name := range tools {
		content = append(content, piFixtureBlock{Type: "toolCall", ID: fmt.Sprintf("%s-call-%d", id, i), Name: name})
	}
	return piFixtureLine{Type: "message", ID: id, Timestamp: ts,
		Message: &piFixtureMessage{Role: "assistant", Model: piModel, Content: content, Usage: u}}
}

func piToolResult(id, ts string, u *piFixtureUsage) piFixtureLine {
	return piFixtureLine{Type: "message", ID: id, Timestamp: ts,
		Message: &piFixtureMessage{Role: "toolResult", ToolName: "subagent",
			Content: []piFixtureBlock{{Type: "text", Text: "child finished"}}, Usage: u}}
}

func piUsageEntry(id, ts, model string, u *piFixtureUsage) piFixtureLine {
	return piFixtureLine{Type: "usage", ID: id, Timestamp: ts, Kind: "cache_warm", Model: model, Usage: u}
}

func piCompaction(id, ts string, u *piFixtureUsage) piFixtureLine {
	return piFixtureLine{Type: "compaction", ID: id, Timestamp: ts, Usage: u}
}

func piBody(t *testing.T, lines []piFixtureLine) []byte {
	t.Helper()
	var b strings.Builder
	for _, l := range lines {
		enc, err := json.Marshal(l)
		if err != nil {
			t.Fatal(err)
		}
		b.Write(enc)
		b.WriteByte('\n')
	}
	return []byte(b.String())
}

// writePiFile writes lines to ~/.pi/agent/sessions/<rel> and returns the path.
func writePiFile(t *testing.T, home, rel string, lines []piFixtureLine) string {
	t.Helper()
	path := filepath.Join(home, ".pi", "agent", "sessions", filepath.FromSlash(rel))
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, piBody(t, lines), 0o644); err != nil {
		t.Fatal(err)
	}
	return path
}

func piMainRel(main string) string { return piSlug + "/" + main + ".jsonl" }
func piRunRel(main string) string {
	return piSlug + "/" + main + "/" + piRunID + "/run-0/session.jsonl"
}
func piForkRel(main string) string {
	return piSlug + "/" + main + "/forks/" + piRunID + "/" + piForkFID + ".jsonl"
}

func scanPiOnly(t *testing.T, home string, since time.Time) (*usageReport, *userStats) {
	t.Helper()
	rep, err := scanTranscripts([]userRoot{{User: "wizard", Home: home, Pi: true}}, since)
	if err != nil {
		t.Fatalf("scan: %v", err)
	}
	u := rep.Users["wizard"][harnessPi]
	if u == nil {
		t.Fatalf("no pi stats for wizard: %+v", rep.Users)
	}
	return rep, u
}

func approx(a, b float64) bool { return math.Abs(a-b) < 1e-9 }

func TestPiScanSumsRecordedCost(t *testing.T) {
	home := t.TempDir()
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00.000Z"),
		piUser("u1", "2026-12-18T10:00:01.000Z"),
		piAssistant("a1", "2026-12-18T10:00:05.123Z", piUse(3, 10, 100, 50, 0.25), "bash", "read"),
		piUser("u2", "2026-12-18T10:01:00.000Z"),
		piAssistant("a2", "2026-12-18T10:01:05.000Z", piUse(1, 5, 0, 0, 0.5), "bash"),
	})

	rep, u := scanPiOnly(t, home, time.Time{})
	if u.InputTokens != 4 || u.OutputTokens != 15 || u.CacheReadTokens != 100 || u.CacheWriteTokens != 50 {
		t.Errorf("tokens = in %d out %d cr %d cw %d", u.InputTokens, u.OutputTokens, u.CacheReadTokens, u.CacheWriteTokens)
	}
	if !approx(u.CostUSD, 0.75) {
		t.Errorf("cost = %v, want 0.75 (the sum of cost.total)", u.CostUSD)
	}
	if u.Sessions != 1 || u.Turns != 2 {
		t.Errorf("sessions %d turns %d, want 1 and 2", u.Sessions, u.Turns)
	}
	if u.ToolCalls != 3 || u.Tools["bash"] != 2 || u.Tools["read"] != 1 {
		t.Errorf("tools = %d %v", u.ToolCalls, u.Tools)
	}
	if u.Models[piModel] != 2 || u.Projects[piSlug] != 1 {
		t.Errorf("models %v projects %v", u.Models, u.Projects)
	}
	if rep.Files[harnessPi] != 1 {
		t.Errorf("pi files = %d, want 1", rep.Files[harnessPi])
	}
	if rep.Users["wizard"][harnessClaude] != nil {
		t.Error("a Pi-only home produced Claude stats")
	}
}

// Pi's docs count usage entries and the summary usage on compaction and
// branch_summary entries toward the session's tokens and cost.
func TestPiScanCountsUsageAndCompactionEntries(t *testing.T) {
	home := t.TempDir()
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 1, 0, 0, 0.1)),
		piUsageEntry("w1", "2026-12-18T10:05:00Z", piModelB, piUse(2, 1, 1000, 0, 0.02)),
		piCompaction("c1", "2026-12-18T10:06:00Z", piUse(0, 200, 0, 0, 0.3)),
		{Type: "branch_summary", ID: "b1", Timestamp: "2026-12-18T10:07:00Z", Usage: piUse(0, 10, 0, 0, 0.04)},
	})

	_, u := scanPiOnly(t, home, time.Time{})
	if !approx(u.CostUSD, 0.46) {
		t.Errorf("cost = %v, want 0.46", u.CostUSD)
	}
	if u.CacheReadTokens != 1000 || u.OutputTokens != 212 || u.InputTokens != 3 {
		t.Errorf("tokens = in %d out %d cr %d", u.InputTokens, u.OutputTokens, u.CacheReadTokens)
	}
	if u.Models[piModelB] != 1 {
		t.Errorf("a usage entry's model was not counted: %v", u.Models)
	}
}

// A toolResult can carry the child's usage (the subagent tool reports it). That
// spend is already in the child's run file, so counting it doubles the cost.
func TestPiScanIgnoresToolResultUsage(t *testing.T) {
	home := t.TempDir()
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 1, 0, 0, 0.1), "subagent"),
		piToolResult("t1", "2026-12-18T10:03:00Z", piUse(500, 500, 500, 500, 9)),
	})

	_, u := scanPiOnly(t, home, time.Time{})
	if !approx(u.CostUSD, 0.1) || u.InputTokens != 1 || u.CacheWriteTokens != 0 {
		t.Errorf("toolResult usage was counted: cost %v in %d cw %d", u.CostUSD, u.InputTokens, u.CacheWriteTokens)
	}
	if u.Turns != 1 {
		t.Errorf("turns = %d, want 1: a toolResult is not a turn", u.Turns)
	}
}

func TestPiScanFoldsRunsIntoTheParentUser(t *testing.T) {
	home := t.TempDir()
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 1, 0, 0, 0.1), "subagent"),
	})
	run := piHeader("rh", "2026-12-18T10:00:03Z")
	run.ParentSession = "/home/x/.pi/agent/sessions/" + piMainRel(piMain)
	writePiFile(t, home, piRunRel(piMain), []piFixtureLine{
		run,
		piUser("ru1", "2026-12-18T10:00:04Z"),
		piAssistant("ra1", "2026-12-18T10:00:09Z", piUse(10, 20, 30, 40, 0.2), "grep"),
	})

	rep, u := scanPiOnly(t, home, time.Time{})
	if !approx(u.CostUSD, 0.3) || u.InputTokens != 11 || u.CacheWriteTokens != 40 {
		t.Errorf("run not folded in: cost %v in %d cw %d", u.CostUSD, u.InputTokens, u.CacheWriteTokens)
	}
	if u.Sessions != 1 {
		t.Errorf("sessions = %d, want 1: a run is not a session", u.Sessions)
	}
	if u.Turns != 1 {
		t.Errorf("turns = %d, want 1: a run's task prompt is not a turn", u.Turns)
	}
	if u.Tools["grep"] != 1 || u.Tools["subagent"] != 1 {
		t.Errorf("tools = %v", u.Tools)
	}
	if rep.Files[harnessPi] != 2 {
		t.Errorf("pi files = %d, want 2", rep.Files[harnessPi])
	}
}

// An oracle fork copies its parent's lines byte for byte before adding its own,
// so only the fork's new lines may count.
func TestPiScanCountsAForksCopiedLinesOnce(t *testing.T) {
	home := t.TempDir()
	parent := []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 1, 0, 0, 0.1), "read"),
		piUser("u2", "2026-12-18T10:00:03Z"),
		piAssistant("a2", "2026-12-18T10:00:04Z", piUse(1, 1, 0, 0, 0.1)),
	}
	writePiFile(t, home, piMainRel(piMain), parent)
	fork := append(append([]piFixtureLine{}, parent...),
		piUser("fu1", "2026-12-18T11:00:01Z"),
		piAssistant("fa1", "2026-12-18T11:00:02Z", piUse(5, 5, 0, 0, 0.05), "bash"))
	writePiFile(t, home, piForkRel(piMain), fork)

	_, u := scanPiOnly(t, home, time.Time{})
	if !approx(u.CostUSD, 0.25) || u.InputTokens != 7 {
		t.Errorf("fork's copied lines counted twice: cost %v in %d", u.CostUSD, u.InputTokens)
	}
	if u.Sessions != 1 || u.Turns != 2 {
		t.Errorf("sessions %d turns %d, want 1 and 2", u.Sessions, u.Turns)
	}
	if u.Tools["read"] != 1 || u.Tools["bash"] != 1 {
		t.Errorf("tools = %v", u.Tools)
	}
}

func TestScanKeepsClaudeAndPiSeparate(t *testing.T) {
	home := t.TempDir()
	writeTranscript(t, home, "-home-x-code", "s1", []map[string]interface{}{
		userTurn("2026-12-18T10:00:00Z"),
		assistant("2026-12-18T10:00:05Z", "claude-opus-5", 100, 10, 0, "Bash"),
	})
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(7, 7, 0, 0, 0.5), "bash"),
	})

	rep, err := scanTranscripts([]userRoot{{User: "wizard", Home: home, Claude: true, Pi: true}}, time.Time{})
	if err != nil {
		t.Fatal(err)
	}
	c, p := rep.Users["wizard"][harnessClaude], rep.Users["wizard"][harnessPi]
	if c == nil || p == nil {
		t.Fatalf("missing a harness: %+v", rep.Users["wizard"])
	}
	if c.InputTokens != 100 || p.InputTokens != 7 {
		t.Errorf("totals bled between harnesses: claude %d pi %d", c.InputTokens, p.InputTokens)
	}
	if c.CostUSD != 0 {
		t.Errorf("claude cost = %v, want 0: claude-usage computes no Claude cost", c.CostUSD)
	}
	if c.Tools["bash"] != 0 || p.Tools["Bash"] != 0 {
		t.Error("tool calls crossed harnesses")
	}
	if rep.Files[harnessClaude] != 1 || rep.Files[harnessPi] != 1 {
		t.Errorf("files = %v", rep.Files)
	}
}

func TestDiscoverUsersFindsPiOnlyUsers(t *testing.T) {
	homes := t.TempDir()
	for _, dir := range []string{
		"pionly/.pi/agent/sessions",
		"claudeonly/.claude/projects",
		"both/.claude/projects", "both/.pi/agent/sessions",
		"neither/.config",
	} {
		if err := os.MkdirAll(filepath.Join(homes, filepath.FromSlash(dir)), 0o755); err != nil {
			t.Fatal(err)
		}
	}

	roots, unreadable := discoverUsersIn(homes, "all")
	got := map[string]userRoot{}
	for _, r := range roots {
		got[r.User] = r
	}
	if len(got) != 3 || len(unreadable) != 0 {
		t.Fatalf("roots = %+v unreadable = %v, want pionly, claudeonly, both", roots, unreadable)
	}
	if r := got["pionly"]; !r.Pi || r.Claude || r.Home != filepath.Join(homes, "pionly") {
		t.Errorf("pionly = %+v", r)
	}
	if r := got["claudeonly"]; r.Pi || !r.Claude {
		t.Errorf("claudeonly = %+v", r)
	}
	if r := got["both"]; !r.Pi || !r.Claude {
		t.Errorf("both = %+v", r)
	}

	if only, _ := discoverUsersIn(homes, "pionly"); len(only) != 1 || only[0].User != "pionly" {
		t.Errorf("filter pionly = %+v", only)
	}
}

func TestDiscoverUsersReportsAnUnreadablePiTree(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root reads every mode")
	}
	homes := t.TempDir()
	pi := filepath.Join(homes, "locked", ".pi")
	if err := os.MkdirAll(filepath.Join(pi, "agent", "sessions"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(pi, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.Chmod(pi, 0o755) })

	roots, unreadable := discoverUsersIn(homes, "all")
	if len(roots) != 0 || len(unreadable) != 1 || unreadable[0] != "locked" {
		t.Errorf("roots = %+v unreadable = %v, want locked reported unreadable", roots, unreadable)
	}
}

func TestPiScanHonoursSinceAndMtime(t *testing.T) {
	home := t.TempDir()
	cutoff := time.Date(2026, 12, 1, 0, 0, 0, 0, time.UTC)
	old := time.Date(2026, 11, 1, 0, 0, 0, 0, time.UTC)

	stale := writePiFile(t, home, piMainRel("2026-10-01T10-00-00-000Z_0000dddd-4444-7000-8000-000000000004"), []piFixtureLine{
		piHeader("oh", "2026-12-18T10:00:00Z"),
		piUser("ou", "2026-12-18T10:00:01Z"),
		piAssistant("oa", "2026-12-18T10:00:02Z", piUse(900, 0, 0, 0, 9)),
	})
	if err := os.Chtimes(stale, old, old); err != nil {
		t.Fatal(err)
	}
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-11-20T10:00:00Z"),
		piUser("u0", "2026-11-20T10:00:01Z"),
		piAssistant("a0", "2026-11-20T10:00:02Z", piUse(50, 0, 0, 0, 5)),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 0, 0, 0, 0.1)),
	})
	staleRun := writePiFile(t, home, piRunRel(piMain), []piFixtureLine{
		piHeader("rh", "2026-12-18T10:00:03Z"),
		piAssistant("ra", "2026-12-18T10:00:04Z", piUse(70, 0, 0, 0, 7)),
	})
	if err := os.Chtimes(staleRun, old, old); err != nil {
		t.Fatal(err)
	}

	rep, u := scanPiOnly(t, home, cutoff)
	if rep.Files[harnessPi] != 1 {
		t.Errorf("opened %d pi files, want 1: files older than the cutoff are skipped unopened", rep.Files[harnessPi])
	}
	if !approx(u.CostUSD, 0.1) || u.InputTokens != 1 {
		t.Errorf("cutoff not applied: cost %v in %d", u.CostUSD, u.InputTokens)
	}
	if u.Turns != 1 || u.Sessions != 1 {
		t.Errorf("turns %d sessions %d, want 1 and 1", u.Turns, u.Sessions)
	}
}

// subagent-artifacts holds pi-subagents' own records, which repeat the run's
// data in another format. They are not session lines.
func TestPiScanSkipsSubagentArtifacts(t *testing.T) {
	home := t.TempDir()
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 1, 0, 0, 0.1)),
	})
	writePiFile(t, home, piSlug+"/subagent-artifacts/"+piRunID+"_worker_transcript.jsonl", []piFixtureLine{
		piAssistant("x1", "2026-12-18T10:00:05Z", piUse(300, 300, 0, 0, 3), "bash"),
	})

	rep, u := scanPiOnly(t, home, time.Time{})
	if rep.Files[harnessPi] != 1 || !approx(u.CostUSD, 0.1) || u.Tools["bash"] != 0 {
		t.Errorf("subagent-artifacts were read: files %d cost %v tools %v", rep.Files[harnessPi], u.CostUSD, u.Tools)
	}
}

func TestRenderReportShowsOneBlockPerHarness(t *testing.T) {
	rep := &usageReport{
		Users: map[string]map[harness]*userStats{
			"wizard": {
				harnessPi: {Sessions: 2, Turns: 4, InputTokens: 5, CostUSD: 12.345,
					Tools: map[string]int{"bash": 1}, Models: map[string]int{piModel: 1}, Projects: map[string]int{}},
				harnessClaude: {Sessions: 3, Turns: 9, InputTokens: 10,
					Tools: map[string]int{"Bash": 5}, Models: map[string]int{"claude-opus-5": 3}, Projects: map[string]int{}},
			},
		},
		Files: map[harness]int{harnessClaude: 2, harnessPi: 3},
	}
	out := renderReport(rep)
	if !strings.HasPrefix(out, "Agent usage: claude 2, pi 3 files") {
		t.Errorf("header wrong:\n%s", out)
	}
	ci, pi := strings.Index(out, "wizard · claude\n"), strings.Index(out, "wizard · pi\n")
	if ci < 0 || pi < 0 || ci > pi {
		t.Errorf("want a claude block then a pi block:\n%s", out)
	}
	if !strings.Contains(out, "  Cost          $12.35 (recorded by Pi)\n") {
		t.Errorf("pi cost line missing:\n%s", out)
	}
	if strings.Count(out, "Cost ") != 1 {
		t.Errorf("only the pi block carries a cost line:\n%s", out)
	}
	if strings.Index(out[pi:], "Tokens") > strings.Index(out[pi:], "Cost") {
		t.Errorf("cost line should follow the tokens line:\n%s", out)
	}
}

func TestUsageJSONHasAHarnessLevel(t *testing.T) {
	home := t.TempDir()
	writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00Z"),
		piUser("u1", "2026-12-18T10:00:01Z"),
		piAssistant("a1", "2026-12-18T10:00:02Z", piUse(1, 1, 0, 0, 1.23)),
	})
	rep, _ := scanPiOnly(t, home, time.Time{})
	raw, err := json.Marshal(rep)
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Users map[string]map[string]struct{ CostUSD float64 }
		Files map[string]int
	}
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatal(err)
	}
	if !approx(got.Users["wizard"]["pi"].CostUSD, 1.23) || got.Files["pi"] != 1 {
		t.Errorf("json = %s", raw)
	}
}

// A line over the scanner's 16 MiB limit ends the scan of that file; the
// report counts it as skipped instead of dropping it without a word.
func TestPiScanCountsAnOversizedLineAsSkipped(t *testing.T) {
	home := t.TempDir()
	path := writePiFile(t, home, piMainRel(piMain), []piFixtureLine{
		piHeader("h1", "2026-12-18T10:00:00.000Z"),
		piAssistant("a1", "2026-12-18T10:00:05.000Z", piUse(1, 1, 0, 0, 0.25)),
	})
	fh, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0o644)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := fh.WriteString(`{"type":"message","x":"` + strings.Repeat("a", 17<<20) + "\"}\n"); err != nil {
		t.Fatal(err)
	}
	fh.Close()

	rep, u := scanPiOnly(t, home, time.Time{})
	if !approx(u.CostUSD, 0.25) {
		t.Errorf("cost = %v, want 0.25 from the lines before the long one", u.CostUSD)
	}
	if rep.Skipped != 1 {
		t.Errorf("skipped = %d, want 1 for the oversized line", rep.Skipped)
	}
}
