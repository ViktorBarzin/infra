package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// `homelab work clean` printed "removed worktree ... and branch ..." even when
// `git branch -d` had just refused to delete an unmerged branch, so the last
// line claimed the opposite of what happened. These run the verb against a
// real repository and check the summary against what git has afterwards.

func workCleanRepo(t *testing.T, topic string, unlanded bool) (repo, branch string) {
	t.Helper()
	repo = gitRepo(t)
	run := func(dir string, args ...string) {
		t.Helper()
		if out, err := exec.Command("git", append([]string{"-C", dir}, args...)...).CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
	}
	run(repo, "commit", "-q", "--allow-empty", "-m", "base")
	t.Setenv("USER", "tester")
	branch = "tester/" + topic
	wt := filepath.Join(repo, ".worktrees", topic)
	run(repo, "worktree", "add", "-q", "-b", branch, wt)
	if unlanded {
		run(wt, "commit", "-q", "--allow-empty", "-m", "not landed")
	}
	return repo, branch
}

func runWorkClean(t *testing.T, repo, topic string) string {
	t.Helper()
	old, _ := os.Getwd()
	if err := os.Chdir(repo); err != nil {
		t.Fatal(err)
	}
	defer os.Chdir(old)
	out, err := captureStdout(t, func() error { return workClean([]string{topic}) })
	if err != nil {
		t.Fatalf("workClean: %v", err)
	}
	return out
}

func branchExists(repo, branch string) bool {
	return exec.Command("git", "-C", repo, "rev-parse", "--verify", "-q", "refs/heads/"+branch).Run() == nil
}

func TestWorkCleanReportsBothRemovedWhenTheBranchIsMerged(t *testing.T) {
	repo, branch := workCleanRepo(t, "done", false)
	out := runWorkClean(t, repo, "done")
	if branchExists(repo, branch) {
		t.Fatalf("branch %s should be gone", branch)
	}
	if !strings.Contains(out, "removed worktree .worktrees/done and branch "+branch) {
		t.Fatalf("summary = %q", out)
	}
}

func TestWorkCleanDoesNotClaimItRemovedAnUnmergedBranch(t *testing.T) {
	repo, branch := workCleanRepo(t, "wip", true)
	out := runWorkClean(t, repo, "wip")
	if !branchExists(repo, branch) {
		t.Fatalf("branch %s should still exist (git branch -d refuses unmerged work)", branch)
	}
	if strings.Contains(out, "and branch") {
		t.Fatalf("summary claims the branch was removed: %q", out)
	}
	if !strings.Contains(out, "removed worktree .worktrees/wip") || !strings.Contains(out, "kept branch "+branch) {
		t.Fatalf("summary = %q", out)
	}
}

// On 2026-12-29 a `bun` dev server ran for 4 hours on the devvm with its cwd
// in a worktree that `work clean` had already removed. These start real
// processes inside a worktree and check that clean stops them first.

func startIn(t *testing.T, dir string, script string) *exec.Cmd {
	t.Helper()
	cmd := exec.Command("bash", "-c", script)
	cmd.Dir = dir
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	go cmd.Wait()
	t.Cleanup(func() { cmd.Process.Kill() })
	return cmd
}

func running(pid int) bool {
	// A stopped child the test has not reaped yet is a zombie with no cwd.
	_, err := os.Readlink(filepath.Join("/proc", strconv.Itoa(pid), "cwd"))
	return err == nil
}

func TestWorkCleanStopsProcessesRunningInTheWorktree(t *testing.T) {
	repo, _ := workCleanRepo(t, "srv", false)
	wt := filepath.Join(repo, ".worktrees", "srv")
	if err := os.MkdirAll(filepath.Join(wt, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	plain := startIn(t, wt, "exec sleep 300")
	nested := startIn(t, filepath.Join(wt, "sub"), "exec sleep 300")
	// Ignores SIGTERM, so only the SIGKILL after the grace period stops it.
	stubborn := startIn(t, wt, "trap '' TERM; while :; do sleep 1; done")
	outside := startIn(t, repo, "exec sleep 300")
	time.Sleep(200 * time.Millisecond)

	old := workCleanGrace
	workCleanGrace = 500 * time.Millisecond
	defer func() { workCleanGrace = old }()
	out := runWorkClean(t, repo, "srv")

	for name, c := range map[string]*exec.Cmd{"plain": plain, "nested": nested, "stubborn": stubborn} {
		if running(c.Process.Pid) {
			t.Errorf("%s process %d still runs in the removed worktree", name, c.Process.Pid)
		}
		if !strings.Contains(out, fmt.Sprintf("pid %d", c.Process.Pid)) {
			t.Errorf("output does not name %s process %d: %q", name, c.Process.Pid, out)
		}
	}
	if !running(outside.Process.Pid) {
		t.Errorf("a process outside the worktree was stopped")
	}
	if _, err := os.Stat(wt); !os.IsNotExist(err) {
		t.Errorf("worktree still exists: %v", err)
	}
}

func TestWorkCleanFindsAProcessWhoseCwdWasAlreadyDeleted(t *testing.T) {
	repo, _ := workCleanRepo(t, "gone", false)
	wt := filepath.Join(repo, ".worktrees", "gone")
	dir := filepath.Join(wt, "tmp-build")
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	c := startIn(t, dir, "exec sleep 300")
	time.Sleep(200 * time.Millisecond)
	if err := os.RemoveAll(dir); err != nil {
		t.Fatal(err)
	}
	out := runWorkClean(t, repo, "gone")
	if running(c.Process.Pid) {
		t.Errorf("process %d with a deleted cwd inside the worktree still runs", c.Process.Pid)
	}
	if !strings.Contains(out, fmt.Sprintf("pid %d", c.Process.Pid)) {
		t.Errorf("output does not name process %d: %q", c.Process.Pid, out)
	}
}
