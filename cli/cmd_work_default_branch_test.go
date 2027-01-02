package main

import (
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// `homelab work start` and `land` used <remote>/master for every repo, so in a
// repo whose default branch is main (priority-pass, Anca's Book Plotter) start
// failed with "invalid reference: origin/master". They now use the remote's
// default branch.

// mainRig is a landRig whose remote's default branch is main.
func mainRig(t *testing.T) landRig {
	t.Helper()
	r := newLandRigOn(t, "main")
	t.Setenv("USER", "tester")
	return r
}

func TestWorkStartBranchesOffTheRemoteDefaultBranch(t *testing.T) {
	r := mainRig(t)
	gitT(t, r.mine, "checkout", "-q", "main")
	t.Chdir(r.mine)
	out, err := captureStdout(t, func() error { return workStart([]string{"t1"}) })
	if err != nil {
		t.Fatalf("workStart: %v\n%s", err, out)
	}
	wt := filepath.Join(r.mine, ".worktrees", "t1")
	if got, want := gitT(t, wt, "rev-parse", "HEAD"), r.remoteTip(t, "main"); got != want {
		t.Fatalf("worktree HEAD %s, want origin/main %s", got, want)
	}
	if up := gitT(t, wt, "rev-parse", "--abbrev-ref", "@{upstream}"); up != "origin/main" {
		t.Fatalf("upstream %q, want origin/main", up)
	}
	if !strings.Contains(out, "off origin/main") {
		t.Fatalf("output does not name origin/main:\n%s", out)
	}
}

// A clone of an empty repository has no refs/remotes/origin/HEAD; the default
// branch is then asked of the remote and recorded.
func TestDefaultBranchAsksTheRemoteWhenOriginHEADIsUnset(t *testing.T) {
	r := mainRig(t)
	exec.Command("git", "-C", r.mine, "remote", "set-head", "origin", "-d").Run()
	got, err := defaultBranch(r.mine, "origin")
	if err != nil || got != "main" {
		t.Fatalf("defaultBranch = %q, %v; want main", got, err)
	}
	if ref := gitT(t, r.mine, "symbolic-ref", "--short", "refs/remotes/origin/HEAD"); ref != "origin/main" {
		t.Fatalf("origin/HEAD = %q, want origin/main", ref)
	}
}

func TestDefaultBranchIsAnErrorWhenTheRemoteHasNone(t *testing.T) {
	root := t.TempDir()
	bare := filepath.Join(root, "empty.git")
	gitT(t, root, "init", "-q", "--bare", bare)
	clone := filepath.Join(root, "clone")
	gitT(t, root, "clone", "-q", bare, clone)
	if got, err := defaultBranch(clone, "origin"); err == nil {
		t.Fatalf("defaultBranch = %q, want an error for a remote with no branches", got)
	}
}

func TestWorkLandPushesToTheRemoteDefaultBranch(t *testing.T) {
	r := mainRig(t)
	r.theirsLandsOn(t, "main", "theirs.txt", "theirs\n")
	mine := r.mineCommits(t, "mine.txt", "mine\n")
	res, _, code := landJSON(t, r.mine, nil, "--verify-cmd", "true")
	if res.Outcome != "landed" || code != 0 {
		t.Fatalf("want landed/exit 0, got %+v exit %d", res, code)
	}
	if res.SHA != r.remoteTip(t, "main") {
		t.Fatalf("sha %s is not the new main %s", res.SHA, r.remoteTip(t, "main"))
	}
	if exec.Command("git", "-C", r.remote, "merge-base", "--is-ancestor", mine, "main").Run() != nil {
		t.Fatal("my commit is not on main")
	}
	if exec.Command("git", "-C", r.remote, "rev-parse", "--verify", "-q", "refs/heads/master").Run() == nil {
		t.Fatal("land created a master branch on the remote")
	}
}

func TestWorkLandRefusesToLandTheDefaultBranchItself(t *testing.T) {
	r := newLandRigOn(t, "trunk")
	gitT(t, r.mine, "checkout", "-q", "trunk")
	res, _, code := landJSON(t, r.mine, nil, "--verify-cmd", "true")
	if res.Landed || code == 0 || !strings.Contains(res.Message, "already on trunk") {
		t.Fatalf("want a refusal naming trunk, got %+v exit %d", res, code)
	}
}
