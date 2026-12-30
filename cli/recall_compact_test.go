package main

import (
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"unicode/utf8"
)

// recallBody is a recall answer with n memories, each 1,000 runes long.
func recallBody(n int) []byte {
	var ms []map[string]interface{}
	for i := 1; i <= n; i++ {
		ms = append(ms, map[string]interface{}{
			"id": i, "category": "facts", "tags": fmt.Sprintf("tag%d", i), "importance": 0.8,
			"content": fmt.Sprintf("memory %d ", i) + strings.Repeat("я", 1000),
		})
	}
	b, _ := json.Marshal(map[string]interface{}{"memories": ms})
	return b
}

// The default recall view is compact: at most 5 hits, each cut to about 300
// characters, and a closing line that names --limit, --full and memory get.
func TestRecallCompactByDefault(t *testing.T) {
	got := renderRecall(recallBody(29), recallView{})
	if n := strings.Count(got, "\n#"); n+1 != 5 || !strings.HasPrefix(got, "#1 ") {
		t.Fatalf("want 5 hits, got:\n%s", got)
	}
	if strings.Contains(got, "#6 ") {
		t.Fatalf("hit 6 shown in the compact view:\n%s", got)
	}
	if utf8.RuneCountInString(got) > 5*(300+80)+300 {
		t.Fatalf("compact view too long: %d runes", utf8.RuneCountInString(got))
	}
	if !utf8.ValidString(got) {
		t.Fatal("invalid UTF-8")
	}
	for _, want := range []string{"#1 [facts] (0.80) memory 1 ", "tags: tag1", "…", "5 of 29", "--limit", "--full", "homelab memory get <id>"} {
		if !strings.Contains(got, want) {
			t.Errorf("compact view missing %q:\n%s", want, got)
		}
	}
}

// --limit N shows N compact hits; --full restores today's full content.
func TestRecallLimitAndFull(t *testing.T) {
	got := renderRecall(recallBody(8), recallView{limit: 8})
	if !strings.Contains(got, "#8 ") || !strings.Contains(got, "8 of 8") {
		t.Fatalf("--limit 8 should show all 8:\n%s", got)
	}
	full := renderRecall(recallBody(29), recallView{full: true})
	if full != renderMemories(recallBody(29), false) {
		t.Fatal("--full must print the full-content view unchanged")
	}
}

// A short memory is shown whole, with no ellipsis.
func TestRecallCompactKeepsShortMemoriesWhole(t *testing.T) {
	raw := []byte(`{"memories":[{"id":3,"category":"facts","content":"short one","importance":0.5}]}`)
	got := renderRecall(raw, recallView{})
	if !strings.Contains(got, "#3 [facts] (0.50) short one\n") || strings.Contains(got, "…") {
		t.Fatalf("short memory changed:\n%s", got)
	}
	if renderRecall([]byte(`{"memories":[]}`), recallView{}) != "(no memories)\n" {
		t.Fatal("empty answer changed")
	}
}

// The CLI sends the requested --limit to the server, and --full is a flag,
// not part of the query.
func TestRecallFlagsReachTheRequest(t *testing.T) {
	rec := &memAPIRecorder{}
	newMemTestServer(t, rec)
	if err := memoryRecall([]string{"nfs", "--full", "--limit", "7"}); err != nil {
		t.Fatalf("memoryRecall: %v", err)
	}
	body := rec.reqs[0].body
	if !strings.Contains(body, `"context":"nfs"`) || !strings.Contains(body, `"limit":7`) {
		t.Fatalf("unexpected request: %s", body)
	}
}
