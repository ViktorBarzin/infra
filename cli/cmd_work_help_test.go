package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestWantsHelp(t *testing.T) {
	cases := []struct {
		args []string
		want bool
	}{
		{[]string{"--help"}, true},
		{[]string{"-h"}, true},
		{[]string{"-help"}, true},
		{[]string{"topic", "--help"}, true},
		{[]string{"--no-verify", "-h"}, true},
		{nil, false},
		{[]string{"topic"}, false},
		{[]string{"--verify-cmd", "--help"}, false}, // the value of --verify-cmd
		{[]string{"--", "--help"}, false},
		{[]string{"--helpful"}, false},
	}
	for _, c := range cases {
		if got := wantsHelp(c.args); got != c.want {
			t.Errorf("wantsHelp(%q) = %v, want %v", c.args, got, c.want)
		}
	}
}

// infra#232: `homelab work land --help` ran a real land (merge master in,
// verify, push HEAD:master). Each work verb must answer --help with usage,
// succeed, and leave the remote, the branch and the worktrees untouched.
func TestWorkVerbsHelpChangesNothing(t *testing.T) {
	r := newLandRig(t)
	r.theirsLands(t, "theirs.txt", "theirs\n") // master moved: a land would merge
	mine := r.mineCommits(t, "mine.txt", "mine\n")
	// Something a real land would auto-detect and run as its verify step.
	writeT(t, filepath.Join(r.mine, "Makefile"), "test:\n\ttouch ran-verify\n")
	gitT(t, r.mine, "add", "Makefile")
	gitT(t, r.mine, "commit", "-q", "-m", "mine: Makefile")
	mine = gitT(t, r.mine, "rev-parse", "HEAD")
	masterBefore := r.remoteMaster(t)
	worktreesBefore := gitT(t, r.mine, "worktree", "list")

	wd, _ := os.Getwd()
	if err := os.Chdir(r.mine); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chdir(wd) })

	verbs := map[string]func([]string) error{"start": workStart, "land": workLand, "clean": workClean}
	for name, run := range verbs {
		for _, args := range [][]string{{"--help"}, {"-h"}, {"topic", "--help"}} {
			if err := run(args); err != nil {
				t.Errorf("work %s %q: got error %v, want usage and nil", name, args, err)
			}
		}
	}

	if got := r.remoteMaster(t); got != masterBefore {
		t.Errorf("remote master moved: %s -> %s", masterBefore, got)
	}
	if got := gitT(t, r.mine, "rev-parse", "HEAD"); got != mine {
		t.Errorf("branch HEAD moved (merged?): %s -> %s", mine, got)
	}
	if got := gitT(t, r.mine, "worktree", "list"); got != worktreesBefore {
		t.Errorf("worktrees changed:\nbefore %s\nafter  %s", worktreesBefore, got)
	}
	if _, err := os.Stat(filepath.Join(r.mine, "ran-verify")); err == nil {
		t.Error("the verify step ran")
	}
}
