package main

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// landAlwaysFile lists checks a repo runs on every land, one shell command per
// line (blank lines and # comments skipped). They run before the verify
// command, whatever --verify-cmd or --no-verify say, and on each retry merge.
// Unlike .land-verify they add to the lander's own checks instead of replacing
// them: infra's lands each verify their own change, and its state-secrets lint
// must run on all of them (it ran only after the push, and failed unnoticed
// from 2026-12-13 to 12-27).
const landAlwaysFile = ".land-always"

// runLandAlways runs the repo's .land-always checks in the repo root and stops
// at the first that fails. No file means no checks.
func runLandAlways(repoRoot string) error {
	b, err := os.ReadFile(filepath.Join(repoRoot, landAlwaysFile))
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("reading %s: %w", landAlwaysFile, err)
	}
	for _, line := range strings.Split(string(b), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		fmt.Fprintf(os.Stderr, "homelab: verify (%s): %s\n", landAlwaysFile, line)
		if err := runStreamingIn(repoRoot, "sh", "-c", line); err != nil {
			return fmt.Errorf("%s check `%s` failed: %w", landAlwaysFile, line, err)
		}
	}
	return nil
}
