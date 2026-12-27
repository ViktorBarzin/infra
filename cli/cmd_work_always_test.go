package main

import (
	"os"
	"path/filepath"
	"testing"
)

// A repo's .land-always checks run on every land, before and beside the
// lander's own --verify-cmd, and --no-verify does not skip them. infra's
// "Lint state secrets" check ran only on GitHub after the push, and its
// failures piled up for two weeks (2026-12-13..27) because nothing stopped
// a land on it.
func TestLandAlwaysChecksBlockTheLand(t *testing.T) {
	dir := t.TempDir()
	write := func(body string) {
		if err := os.WriteFile(filepath.Join(dir, landAlwaysFile), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	cases := []struct {
		name, file string
		wantErr    bool
	}{
		{"no file passes", "", false},
		{"comments and blank lines only pass", "# nothing yet\n\n", false},
		{"passing checks pass", "# lint\ntrue\ntest -d .\n", false},
		{"a failing check stops the land", "true\nexit 3\n", true},
		{"a check runs in the repo root", "test -f " + landAlwaysFile + "\n", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			os.Remove(filepath.Join(dir, landAlwaysFile))
			if c.file != "" {
				write(c.file)
			}
			err := runLandAlways(dir)
			if (err != nil) != c.wantErr {
				t.Fatalf("runLandAlways = %v, want error %v", err, c.wantErr)
			}
		})
	}
}
