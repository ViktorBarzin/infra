package main

import (
	"os"
	"path/filepath"
	"testing"
)

// A worktree from `homelab work start` lacked the infra repo's kubeconfig
// `config`: it is gitignored and lives only in the main checkout, so every
// `homelab tf plan` in a worktree failed with "'config_path' refers to an
// invalid path: ../../config" until the agent linked it by hand (seen five
// times by 2026-12-05). The repo lists such files in .worktree-links, and work
// start links each one that the main checkout has.

// linksFixture is a clone with a remote whose master lists `config` and
// `missing` in .worktree-links and ignores both; the clone holds `config` only.
func linksFixture(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	remote := filepath.Join(root, "remote.git")
	gitIn(t, root, "init", "-q", "--bare", "-b", "master", remote)
	clone := filepath.Join(root, "clone")
	gitIn(t, root, "init", "-q", "-b", "master", clone)
	gitIn(t, clone, "config", "user.email", "t@example.invalid")
	gitIn(t, clone, "config", "user.name", "t")
	files := map[string]string{
		".gitignore":      "config\nmissing\n",
		".worktree-links": "# local files every worktree needs\nconfig\n\nmissing\n",
	}
	for name, body := range files {
		if err := os.WriteFile(filepath.Join(clone, name), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	gitIn(t, clone, "add", ".gitignore", ".worktree-links")
	gitIn(t, clone, "commit", "-q", "-m", "base")
	gitIn(t, clone, "remote", "add", "origin", remote)
	gitIn(t, clone, "push", "-q", "origin", "master")
	if err := os.WriteFile(filepath.Join(clone, "config"), []byte("kubeconfig\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return clone
}

func TestWorkStartLinksTheListedLocalFiles(t *testing.T) {
	clone := linksFixture(t)
	t.Setenv("USER", "tester")
	t.Chdir(clone)
	if err := workStart([]string{"topic"}); err != nil {
		t.Fatal(err)
	}
	wt := filepath.Join(clone, ".worktrees", "topic")

	if got := readFile(t, filepath.Join(wt, "config")); got != "kubeconfig\n" {
		t.Fatalf("worktree config = %q, want the main checkout's file", got)
	}
	target, err := os.Readlink(filepath.Join(wt, "config"))
	if err != nil || target != filepath.Join(clone, "config") {
		t.Fatalf("worktree config should link to %s, got %q (%v)", filepath.Join(clone, "config"), target, err)
	}
	if _, err := os.Lstat(filepath.Join(wt, "missing")); !os.IsNotExist(err) {
		t.Fatalf("a listed file the main checkout lacks must not be linked: %v", err)
	}
	if st := gitIn(t, wt, "status", "--porcelain"); st != "" {
		t.Fatalf("git status in the new worktree is not clean:\n%s", st)
	}
}

func TestWorkCleanRemovesAWorktreeThatHoldsTheLinks(t *testing.T) {
	clone := linksFixture(t)
	t.Setenv("USER", "tester")
	t.Chdir(clone)
	if err := workStart([]string{"topic"}); err != nil {
		t.Fatal(err)
	}
	if _, err := captureStdout(t, func() error { return workClean([]string{"topic"}) }); err != nil {
		t.Fatalf("workClean: %v", err)
	}
	if _, err := os.Stat(filepath.Join(clone, ".worktrees", "topic")); !os.IsNotExist(err) {
		t.Fatalf("worktree still there: %v", err)
	}
	if got := readFile(t, filepath.Join(clone, "config")); got != "kubeconfig\n" {
		t.Fatalf("the main checkout's config changed: %q", got)
	}
}
