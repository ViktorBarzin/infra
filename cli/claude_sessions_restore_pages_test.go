package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// manyAgentsSource is a session with a long main transcript and many short
// subagent transcripts, the shape that made a restore slow: every query
// against claude.lines reads the whole session, however few rows it returns.
func manyAgentsSource(agents int) (*memSource, map[string]string) {
	const proj = "/home/emo/.claude/projects/-home-emo-code/"
	m := &memSource{}
	want := map[string]string{}
	add := func(agent, file string, n int) {
		var b strings.Builder
		for i := 0; i < n; i++ {
			raw := fmt.Sprintf(`{"type":"user","n":%d,"agent":%q}`, i, agent)
			m.lines = append(m.lines, map[string]any{"os_user": "emo", "session_id": "5e55", "agent_id": agent,
				"file": proj + file, "byte_offset": float64(b.Len()), "raw": raw})
			b.WriteString(raw + "\n")
		}
		want[".claude/projects/-home-emo-code/"+file] = b.String()
	}
	add("", "5e55.jsonl", 40)
	for i := 0; i < agents; i++ {
		a := fmt.Sprintf("agent-a%02d", i)
		add(a, "5e55/subagents/"+a+".jsonl", 3)
	}
	return m, want
}

type countingSource struct {
	*memSource
	lineQueries int
}

func (c *countingSource) transcriptLines(user string, files []storedRef, from, to uint64, limit int) ([]storedLine, error) {
	c.lineQueries++
	return c.memSource.transcriptLines(user, files, from, to, limit)
}

func TestRestoreReadsManySmallTranscriptsInFewQueries(t *testing.T) {
	m, want := manyAgentsSource(30)
	src := &countingSource{memSource: m}
	dest := t.TempDir()
	if _, err := runRestore(src, "emo", "5e55", &dirSink{root: dest}, 500); err != nil {
		t.Fatal(err)
	}
	for rel, content := range want {
		got, err := os.ReadFile(filepath.Join(dest, rel))
		if err != nil || string(got) != content {
			t.Fatalf("%s: got %q, %v", rel, got, err)
		}
	}
	// 31 files in one session, a few KB in all: one query, not one or two
	// per file.
	if src.lineQueries > 2 {
		t.Errorf("%d transcript queries for 31 small files of one session", src.lineQueries)
	}
}

// smallLinePages shrinks linePage for one test, so a small fixture spans
// several pages.
func smallLinePages(t *testing.T, rows int, bytes uint64) {
	old := linePage
	linePage.rows, linePage.bytes = rows, bytes
	t.Cleanup(func() { linePage = old })
}

// cuttingSource drops the last row of every result that spans several
// files, as the reader's silent result cap would.
type cuttingSource struct{ *memSource }

func (c cuttingSource) transcriptLines(user string, files []storedRef, from, to uint64, limit int) ([]storedLine, error) {
	rows, err := c.memSource.transcriptLines(user, files, from, to, limit)
	if len(files) > 1 && len(rows) > 0 {
		rows = rows[:len(rows)-1]
	}
	return rows, err
}

func TestRestorePagesLargeTranscriptsAndRereadsCutOnes(t *testing.T) {
	smallLinePages(t, 7, 200) // the main file is ~1.4 KB: several byte windows
	m, want := manyAgentsSource(6)
	// A gap wider than a page: the store lost lines of the main file.
	var kept []map[string]any
	for _, r := range m.lines {
		if o := r["byte_offset"].(float64); r["agent_id"] != "" || o < 300 || o > 900 {
			kept = append(kept, r)
		}
	}
	m.lines = kept
	dest := t.TempDir()
	st, err := runRestore(cuttingSource{m}, "emo", "5e55", &dirSink{root: dest}, 500)
	if err != nil {
		t.Fatal(err)
	}
	for rel, content := range want {
		got, err := os.ReadFile(filepath.Join(dest, rel))
		if err != nil {
			t.Fatal(err)
		}
		if strings.HasSuffix(rel, "5e55.jsonl") {
			if len(st.Gapped) != 1 || !strings.HasSuffix(content, string(got[len(got)-200:])) || !strings.HasPrefix(content, string(got[:300])) {
				t.Errorf("main file with a gap: %d bytes, gapped %v", len(got), st.Gapped)
			}
			continue
		}
		if string(got) != content {
			t.Errorf("%s: got %q", rel, got)
		}
	}
}

// droppingSource loses one stored line of one file on every read, as a
// paging bug or a cut result would.
type droppingSource struct {
	*memSource
	agent string
}

func (d droppingSource) transcriptLines(user string, files []storedRef, from, to uint64, limit int) ([]storedLine, error) {
	rows, err := d.memSource.transcriptLines(user, files, from, to, limit)
	for i, r := range rows {
		if r.Agent == d.agent && r.Offset > 0 {
			return append(rows[:i:i], rows[i+1:]...), err
		}
	}
	return rows, err
}

func TestRestoreFailsOnALostLineNamingTheFile(t *testing.T) {
	for name, pages := range map[string][2]uint64{"shared query": {500, 64 << 20}, "own pages": {7, 200}} {
		t.Run(name, func(t *testing.T) {
			smallLinePages(t, int(pages[0]), pages[1])
			m, _ := manyAgentsSource(4)
			_, err := runRestore(droppingSource{m, "agent-a02"}, "emo", "5e55", &dirSink{root: t.TempDir()}, 500)
			if err == nil || !strings.Contains(err.Error(), "agent-a02.jsonl") {
				t.Fatalf("a lost line must stop the restore and name the file, got %v", err)
			}
		})
	}
}
