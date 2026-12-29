package main

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// countingKV counts the writes, so a test can tell a skipped user from one
// whose capture changed nothing.
type countingKV struct {
	fakeKV
	puts map[string]int
}

func (c countingKV) put(p string, d map[string]string) error {
	c.puts[p]++
	return c.fakeKV.put(p, d)
}

func TestAutoCaptureOnlyCapturesSettledHomesWithNewEntries(t *testing.T) {
	kv := countingKV{fakeKV{}, map[string]int{}}
	root, state := t.TempDir(), t.TempDir()
	home := func(user, marker string, filled bool) string {
		h := filepath.Join(root, user)
		os.MkdirAll(filepath.Join(h, ".claude"), 0o700)
		os.MkdirAll(filepath.Join(h, ".codex"), 0o700)
		os.WriteFile(filepath.Join(h, ".claude.json"), []byte(liveClaudeJSON), 0o600)
		os.WriteFile(filepath.Join(h, ".codex/config.toml"), []byte(liveCodexTOML), 0o600)
		if marker != "" {
			os.MkdirAll(filepath.Join(state, "restored"), 0o700)
			os.WriteFile(filepath.Join(state, "restored", user), []byte(marker+" 2026-12-29T00:00:00Z\n"), 0o600)
		}
		if filled {
			os.MkdirAll(filepath.Join(state, "mcp-filled"), 0o700)
			os.WriteFile(filepath.Join(state, "mcp-filled", user), []byte("2026-12-29T00:00:00Z\n"), 0o600)
		}
		return h
	}
	live := home("live", "already ingesting", false)       // the live box: capture
	home("unfilled", "restored", false)                    // rebuilt, fill not run yet: its files lack secrets
	filled := home("filled", "restored", true)             // rebuilt and filled: capture
	home("waiting", "", false)                             // restore not done: leave alone
	settled := home("settled", "already ingesting", false) // nothing new: no write
	if _, err := captureAndRecord(kv.fakeKV, "settled", settled, directWriter{}); err != nil {
		t.Fatal(err)
	}

	var log bytes.Buffer
	n, err := autoCaptureMCP(kv, root, state, func(string, string) (homeWriter, error) { return directWriter{}, nil }, &log)
	if err != nil {
		t.Fatal(err)
	}
	if n != 2 {
		t.Fatalf("captured %d users, want 2\n%s", n, &log)
	}
	for user, want := range map[string]int{"live": 1, "filled": 1, "unfilled": 0, "waiting": 0, "settled": 0} {
		if got := kv.puts[mcpSecretsPath(user)]; got != want {
			t.Errorf("%s: %d Vault writes, want %d", user, got, want)
		}
	}
	for _, h := range []string{live, filled} {
		if got, _ := uncapturedMCPEntries(h); len(got) != 0 {
			t.Errorf("%s still uncaptured after the run: %v", h, got)
		}
	}
	if strings.Contains(log.String(), "fake-paperless-key") {
		t.Fatalf("a value reached the log: %s", &log)
	}
}
