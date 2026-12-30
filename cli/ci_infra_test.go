package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"regexp"
	"strconv"
	"strings"
	"testing"
	"time"
)

func TestCommitStacksMapsFilesToStacks(t *testing.T) {
	got := commitStacks([]string{
		"stacks/tv/main.tf", "stacks/tv/typescript.tf", "stacks/authentik/x.tf",
		"stacks/README.md", "modules/kubernetes/ingress_factory/main.tf", "docs/a.md",
	})
	if want := []string{"authentik", "tv"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("commitStacks = %v, want %v", got, want)
	}
}

func TestJudgeInfraCommit(t *testing.T) {
	cases := []struct {
		name      string
		contained bool
		stacks    []string
		pending   []string
		want      infraVerdict
		failing   []string
	}{
		{"not in the last good apply yet", false, []string{"tv"}, nil, infraWaiting, nil},
		{"not in it, even with its stack pending", false, []string{"tv"}, []string{"tv"}, infraWaiting, nil},
		{"applied", true, []string{"tv"}, []string{"dbaas"}, infraApplied, nil},
		{"docs-only commit is applied once contained", true, nil, []string{"dbaas"}, infraApplied, nil},
		{"its stack failed and stays pending", true, []string{"tv", "dbaas"}, []string{"dbaas", "x"}, infraFailed, []string{"dbaas"}},
	}
	for _, c := range cases {
		v, failing := judgeInfraCommit(c.contained, c.stacks, c.pending)
		if v != c.want || !reflect.DeepEqual(failing, c.failing) {
			t.Errorf("%s: got %v %v, want %v %v", c.name, v, failing, c.want, c.failing)
		}
	}
}

func TestNextScheduledRun(t *testing.T) {
	at := func(h, m, s int) time.Time { return time.Date(2026, 12, 27, h, m, s, 0, time.UTC) }
	for _, c := range []struct{ now, want time.Time }{
		{at(14, 0, 0), at(15, 0, 0)},
		{at(13, 59, 59), at(14, 0, 0)},
		{at(14, 7, 0), at(15, 0, 0)},
		{at(23, 30, 0), time.Date(2026, 12, 28, 0, 0, 0, 0, time.UTC)},
	} {
		if got := nextScheduledRun(c.now); !got.Equal(c.want) {
			t.Errorf("nextScheduledRun(%s) = %s, want %s", c.now.Format("15:04:05"), got.Format("Jan 2 15:04"), c.want.Format("Jan 2 15:04"))
		}
	}
}

// The minute the CLI prints must be the minute the cron ci-scheduled fires,
// which stacks/woodpecker/main.tf sets.
func TestScheduleMinuteMatchesTheCron(t *testing.T) {
	tf, err := os.ReadFile("../stacks/woodpecker/main.tf")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`name = "ci-scheduled", schedule = "(\d+) \* \* \* \*"`).FindSubmatch(tf)
	if m == nil {
		t.Fatal(`stacks/woodpecker/main.tf has no hourly cron "ci-scheduled"`)
	}
	if got, _ := strconv.Atoi(string(m[1])); got != infraScheduleMinute {
		t.Errorf("cron ci-scheduled fires at minute %d, infraScheduleMinute is %d", got, infraScheduleMinute)
	}
}

func TestIsInfraRepo(t *testing.T) {
	for _, c := range []struct {
		owner, name string
		want        bool
	}{
		{"viktor", "infra", true},
		{"ViktorBarzin", "infra", true},
		{"viktor", "tv", false},
		{"someone", "infra", false},
	} {
		if got := isInfraRepo(c.owner, c.name); got != c.want {
			t.Errorf("isInfraRepo(%s/%s) = %v", c.owner, c.name, got)
		}
	}
}

func TestCIRunRefusesAppRepos(t *testing.T) {
	err := ciRun([]string{"viktor/tv"})
	if err == nil || !strings.Contains(err.Error(), "only infra has a Run now") {
		t.Fatalf("ciRun(viktor/tv) = %v, want a refusal", err)
	}
}

// scratchRepo makes a throwaway repository and returns a git runner for it.
func scratchRepo(t *testing.T) (string, func(args ...string) string) {
	t.Helper()
	dir := t.TempDir()
	run := func(args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(), "GIT_AUTHOR_NAME=t", "GIT_AUTHOR_EMAIL=t@t", "GIT_COMMITTER_NAME=t", "GIT_COMMITTER_EMAIL=t@t")
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v: %v %s", args, err, out)
		}
		return strings.TrimSpace(string(out))
	}
	run("init", "-q", "-b", "master")
	return dir, run
}

func commitFile(t *testing.T, dir string, run func(...string) string, path, msg string) string {
	t.Helper()
	full := filepath.Join(dir, path)
	if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(full, []byte(msg), 0o644); err != nil {
		t.Fatal(err)
	}
	run("add", path)
	run("commit", "-q", "-m", msg)
	return run("rev-parse", "HEAD")
}

// A merge answers for both sides since their fork point, and a commit is in
// the last good apply only when the marker's commit contains it.
func TestInfraGitBaseFilesAndContains(t *testing.T) {
	dir, run := scratchRepo(t)
	root := commitFile(t, dir, run, "README.md", "root")
	run("checkout", "-q", "-b", "side")
	side := commitFile(t, dir, run, "stacks/tv/main.tf", "side")
	run("checkout", "-q", "master")
	main := commitFile(t, dir, run, "stacks/dbaas/main.tf", "main")
	run("merge", "-q", "--no-edit", "side")
	merge := run("rev-parse", "HEAD")
	g := &infraGit{dir: dir}

	if b, err := g.commitBase(main); err != nil || b != root {
		t.Fatalf("commitBase(plain) = %s %v, want its parent %s", b, err, root)
	}
	b, err := g.commitBase(merge)
	if err != nil || b != root {
		t.Fatalf("commitBase(merge) = %s %v, want the fork point %s", b, err, root)
	}
	files, err := g.files(b, merge)
	if err != nil {
		t.Fatal(err)
	}
	if got, want := commitStacks(files), []string{"dbaas", "tv"}; !reflect.DeepEqual(got, want) {
		t.Fatalf("stacks of the merge = %v, want %v", got, want)
	}
	for _, c := range []struct {
		marker, commit string
		want           bool
	}{
		{merge, side, true}, {merge, merge, true}, {main, side, false}, {side, merge, false},
	} {
		got, err := g.contains(c.marker, c.commit)
		if err != nil || got != c.want {
			t.Errorf("contains(%s, %s) = %v %v, want %v", short(c.marker), short(c.commit), got, err, c.want)
		}
	}
}

// landBase is the master a land pushed onto: the master fetched before the
// push, or a newer one a retry merged in.
func TestLandBase(t *testing.T) {
	dir, run := scratchRepo(t)
	commitFile(t, dir, run, "README.md", "root")
	run("checkout", "-q", "-b", "work")
	commitFile(t, dir, run, "stacks/tv/main.tf", "work")
	run("checkout", "-q", "master")
	before := commitFile(t, dir, run, "stacks/a/main.tf", "master before the push")

	run("checkout", "-q", "work")
	run("merge", "-q", "--no-edit", "master")
	if got := landBase(dir, before, run("rev-parse", "HEAD")); got != before {
		t.Fatalf("landBase after one merge = %s, want %s", short(got), short(before))
	}

	run("checkout", "-q", "master")
	retry := commitFile(t, dir, run, "stacks/b/main.tf", "master moved during the push")
	run("checkout", "-q", "work")
	run("merge", "-q", "--no-edit", "master")
	if got := landBase(dir, before, run("rev-parse", "HEAD")); got != retry {
		t.Fatalf("landBase after a retry merge = %s, want %s", short(got), short(retry))
	}

	run("checkout", "-q", "-b", "fast", "master")
	tip := commitFile(t, dir, run, "stacks/c/main.tf", "no merge needed")
	if got := landBase(dir, retry, tip); got != retry {
		t.Fatalf("landBase without a merge = %s, want %s", short(got), short(retry))
	}
}

// `ci run` is a write verb: an argument it does not know must never start a
// pipeline. On 2026-12-27 `homelab ci run --help` started Run now #8864.
func TestCIRunStartsNothingOnHelpOrUnknownArgs(t *testing.T) {
	// A token Woodpecker refuses and an address nothing answers on, so a
	// regression fails here instead of reaching the real Woodpecker.
	t.Setenv("WOODPECKER_TOKEN", "not-a-token")
	t.Setenv("HOMELAB_WP_IP", "127.0.0.1")
	for _, args := range [][]string{{"--help"}, {"-h"}, {"infra", "--help"}} {
		if err := ciRun(args); err != nil {
			t.Errorf("ciRun(%v) = %v, want usage and nil", args, err)
		}
	}
	for _, args := range [][]string{{"--dry-run"}, {"--wiat"}, {"infra", "tv"}} {
		err := ciRun(args)
		if err == nil || !strings.Contains(err.Error(), "usage: homelab ci run") {
			t.Errorf("ciRun(%v) = %v, want a usage error", args, err)
		}
	}
}

// A commit the clone has answers without a fetch; a commit it lacks, or a
// name a fetch can move, fetches master first. A watch whose marker moves
// past the clone finds the new marker by the same path.
func TestInfraGitNeedFetchesOnlyWhenTheAnswerCanChange(t *testing.T) {
	remote, rrun := scratchRepo(t)
	first := commitFile(t, remote, rrun, "stacks/a/main.tf", "first")
	dir := t.TempDir()
	if out, err := exec.Command("git", "clone", "-q", remote, dir).CombinedOutput(); err != nil {
		t.Fatalf("clone: %v %s", err, out)
	}
	newer := commitFile(t, remote, rrun, "stacks/b/main.tf", "pushed after the clone")
	g := &infraGit{dir: dir, remote: "origin", lazy: true}

	// Remote unreachable: a fetch now fails, so a success proves no fetch ran.
	if out, err := exec.Command("git", "-C", dir, "remote", "set-url", "origin", filepath.Join(t.TempDir(), "gone")).CombinedOutput(); err != nil {
		t.Fatalf("set-url: %v %s", err, out)
	}
	for _, rev := range []string{"HEAD", first, first[:12]} {
		if got, err := g.need(rev); err != nil || got != first {
			t.Errorf("need(%s) = %s %v, want %s without a fetch", rev, got, err, short(first))
		}
	}
	for _, rev := range []string{newer, "origin/master", "master"} {
		if _, err := g.need(rev); err == nil || !strings.Contains(err.Error(), "git fetch") {
			t.Errorf("need(%s) = %v, want a fetch attempt", rev, err)
		}
	}

	// Remote back: the missing commit and the moving name come from the fetch.
	exec.Command("git", "-C", dir, "remote", "set-url", "origin", remote).Run()
	if got, err := g.need(newer); err != nil || got != newer {
		t.Errorf("need(newer) = %s %v, want %s", got, err, short(newer))
	}
	if got, err := g.need("origin/master"); err != nil || got != newer {
		t.Errorf("need(origin/master) = %s %v, want the fetched tip %s", got, err, short(newer))
	}
}
