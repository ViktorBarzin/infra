package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"regexp"
	"sort"
	"strings"
	"time"
)

// Infra applies in an hourly Scheduled run, or a Run now on request (ADR-0064,
// docs/architecture/ci-cd.md "Scheduled runs and Run now"). A push to infra
// master is applied by whichever run comes next, so "did my commit apply?" is
// answered from the last good apply, ConfigMap woodpecker/infra-last-applied
// (scripts/ci-apply-marker), not from a pipeline of the commit's own.

// infraRunRepo is the Woodpecker repo that runs the Scheduled runs and takes a
// Run now: the GitHub registration of infra, where the admin token in
// secret/ci/global can start pipelines (it cannot on repo 82).
const infraRunRepo = 1

// infraRunNowVars marks a manual pipeline as a Run now of default.yml; every
// other manual workflow in infra wants its own PIPELINE value.
var infraRunNowVars = map[string]string{"PIPELINE": "ci-run"}

// infraScheduleMinute is the minute past each hour of the cron ci-scheduled
// (local.woodpecker_crons in stacks/woodpecker/main.tf).
const infraScheduleMinute = 0

// infraWatchTimeout bounds `ci watch` on infra when no --timeout is given: two
// Scheduled runs and their applies.
const infraWatchTimeout = 150 * time.Minute

// applyMarker is the ConfigMap's data.
type applyMarker struct {
	SHA      string `json:"sha"`
	Pending  string `json:"pending"`
	Pipeline string `json:"pipeline"`
	Updated  string `json:"updated"`
}

func (m applyMarker) pendingStacks() []string { return strings.Fields(m.Pending) }

// readApplyMarker reads the marker with the caller's kubectl. `get --raw`
// skips API discovery, which kubectl retries 5 times, so --request-timeout
// bounds the whole read: an unreachable API server costs 20 s, not 150 s.
func readApplyMarker() (applyMarker, error) {
	out, err := exec.Command("kubectl", "--request-timeout=20s", "get", "--raw",
		"/api/v1/namespaces/woodpecker/configmaps/infra-last-applied").Output()
	if err != nil {
		return applyMarker{}, fmt.Errorf("reading ConfigMap woodpecker/infra-last-applied: %w (kubectl needs read on the woodpecker namespace)", err)
	}
	var cm struct {
		Data applyMarker `json:"data"`
	}
	if err := json.Unmarshal(out, &cm); err != nil {
		return applyMarker{}, fmt.Errorf("ConfigMap woodpecker/infra-last-applied: %w", err)
	}
	m := cm.Data
	if m.SHA == "" {
		return applyMarker{}, errors.New("ConfigMap woodpecker/infra-last-applied has no sha yet")
	}
	return m, nil
}

// infraVerdict is what a commit's apply looks like from the marker.
type infraVerdict int

const (
	infraWaiting infraVerdict = iota // the last good apply does not contain it yet
	infraApplied                     // contained, and none of its stacks is pending
	infraFailed                      // contained, but a stack it changed failed and stays pending
)

// commitStacks maps a commit's changed files to the stacks they live in.
func commitStacks(files []string) []string {
	seen := map[string]bool{}
	var out []string
	for _, f := range files {
		parts := strings.SplitN(f, "/", 3)
		if len(parts) < 3 || parts[0] != "stacks" || seen[parts[1]] {
			continue
		}
		seen[parts[1]] = true
		out = append(out, parts[1])
	}
	sort.Strings(out)
	return out
}

// judgeInfraCommit decides from the facts: whether the marker's commit
// contains this one, the stacks the commit changed, and the pending list.
// It returns the commit's stacks that are pending when it failed.
func judgeInfraCommit(contained bool, stacks, pending []string) (infraVerdict, []string) {
	if !contained {
		return infraWaiting, nil
	}
	p := map[string]bool{}
	for _, s := range pending {
		p[s] = true
	}
	var failing []string
	for _, s := range stacks {
		if p[s] {
			failing = append(failing, s)
		}
	}
	if len(failing) > 0 {
		return infraFailed, failing
	}
	return infraApplied, nil
}

// nextScheduledRun is when the next Scheduled run starts after now.
func nextScheduledRun(now time.Time) time.Time {
	now = now.UTC()
	t := time.Date(now.Year(), now.Month(), now.Day(), now.Hour(), infraScheduleMinute, 0, 0, time.UTC)
	if !t.After(now) {
		t = t.Add(time.Hour)
	}
	return t
}

// isInfraRepo reports whether owner/name is infra under either registration.
func isInfraRepo(owner, name string) bool {
	return name == "infra" && (strings.EqualFold(owner, defaultRepoOwner) || strings.EqualFold(owner, githubMirrorOwner))
}

// targetsInfra reports whether a ci verb aimed by --repo (or the cwd remote)
// means infra.
func targetsInfra(repoFlag string) bool {
	var owner, name string
	var err error
	if repoFlag != "" {
		owner, name, err = parseRepoFlag(repoFlag)
	} else {
		owner, name, err = repoOwnerName()
	}
	return err == nil && isInfraRepo(owner, name)
}

// infraGit answers the git questions in a local infra clone: the cwd one when
// it is infra, else a blob-less clone fetched for the purpose.
//
// A lazy infraGit (`ci status`, `ci watch`) fetches infra master from the
// remote only when an answer needs a commit the clone does not have, or a ref
// the fetch could move: a commit's ancestry and files never change, so a
// commit already in the clone answers the same with or without the fetch,
// which was 50-60% of a `ci status`. Every other caller (a Run now, the tf
// apply race check) opens it eagerly: fetched once, as before.
type infraGit struct {
	dir, remote string
	lazy        bool
}

// openInfraGit opens infra's history fetched up to date.
func openInfraGit() (*infraGit, func(), error) { return openInfraGitMode(false) }

func openInfraGitMode(lazy bool) (*infraGit, func(), error) {
	cwd, _ := os.Getwd()
	if root, err := gitRepoRoot(cwd); err == nil {
		if o, n, err := repoOwnerName(); err == nil && isInfraRepo(o, n) {
			g := &infraGit{dir: root, remote: preferRemote(remotesOrEmpty(root)), lazy: lazy}
			if !lazy {
				if err := g.fetch(); err != nil {
					return nil, nil, err
				}
			}
			return g, func() {}, nil
		}
	}
	dir, err := os.MkdirTemp("", "homelab-infra-")
	if err != nil {
		return nil, nil, err
	}
	cleanup := func() { os.RemoveAll(dir) }
	clone := exec.Command("git", "clone", "-q", "--bare", "--filter=blob:none", "--single-branch", "--branch", "master",
		"https://forgejo.viktorbarzin.me/viktor/infra.git", dir)
	clone.Env = gitRemoteEnv("")
	if err := clone.Run(); err != nil {
		cleanup()
		return nil, nil, fmt.Errorf("cloning infra to read its history: %w", err)
	}
	return &infraGit{dir: dir, remote: "origin", lazy: lazy}, cleanup, nil
}

// fetch brings infra master from the remote; FETCH_HEAD is its tip.
func (g *infraGit) fetch() error {
	cmd := exec.Command("git", "-C", g.dir, "fetch", "-q", g.remote, "master")
	cmd.Env = gitRemoteEnv(g.dir)
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("git fetch %s master in %s: %w", g.remote, g.dir, err)
	}
	return nil
}

func (g *infraGit) resolve(rev string) (string, error) {
	return gitOutput(g.dir, "rev-parse", "--verify", rev+"^{commit}")
}

// fixedRev is a rev no fetch can move: HEAD, or a commit id. Any other name
// (master, forgejo/master, a tag, HEAD~1 of a moving ref) may mean another
// commit after a fetch.
var fixedRev = regexp.MustCompile(`^(HEAD|[0-9a-fA-F]{4,64})$`)

// need resolves rev to a commit. An eager infraGit was fetched on open and
// only resolves. A lazy one fetches master first when rev is a name a fetch
// could move, or when the clone lacks the commit; a watch calls it on each
// poll, so a marker that moved past the clone is fetched then.
func (g *infraGit) need(rev string) (string, error) {
	if !g.lazy {
		return g.resolve(rev)
	}
	if fixedRev.MatchString(rev) {
		if full, err := g.resolve(rev); err == nil {
			return full, nil
		}
	}
	if err := g.fetch(); err != nil {
		return "", err
	}
	return g.resolve(rev)
}

func (g *infraGit) contains(marker, commit string) (bool, error) {
	err := exec.Command("git", "-C", g.dir, "merge-base", "--is-ancestor", commit, marker).Run()
	if err == nil {
		return true, nil
	}
	var ee *exec.ExitError
	if errors.As(err, &ee) && ee.ExitCode() == 1 {
		return false, nil
	}
	return false, fmt.Errorf("git merge-base %s %s: %w", short(commit), short(marker), err)
}

// commitBase is what a commit is judged against: its parent, or for a merge
// the fork point of its parents, so a merge answers for both sides.
func (g *infraGit) commitBase(commit string) (string, error) {
	parents, err := gitOutput(g.dir, "rev-list", "--parents", "-n", "1", commit)
	if err != nil {
		return "", err
	}
	p := strings.Fields(parents)[1:]
	switch len(p) {
	case 0:
		return "", fmt.Errorf("%s is a root commit", short(commit))
	case 1:
		return p[0], nil
	}
	return gitOutput(g.dir, append([]string{"merge-base", "--octopus"}, p...)...)
}

func (g *infraGit) files(base, commit string) ([]string, error) {
	out, err := gitOutput(g.dir, "diff", "--no-renames", "--name-only", base, commit)
	if err != nil {
		return nil, err
	}
	return strings.Fields(out), nil
}

// infraCommitStatus is one answer about a commit: the verdict and the line
// that explains it. The commit's stacks are those changed between base and it.
func infraCommitStatus(g *infraGit, base, commit string) (infraVerdict, string, error) {
	m, err := readApplyMarker()
	if err != nil {
		return 0, "", err
	}
	if _, err := g.need(m.SHA); err != nil {
		return 0, "", fmt.Errorf("the last good apply %s is not in infra master's history: %w", short(m.SHA), err)
	}
	contained, err := g.contains(m.SHA, commit)
	if err != nil {
		return 0, "", err
	}
	files, err := g.files(base, commit)
	if err != nil {
		return 0, "", err
	}
	v, failing := judgeInfraCommit(contained, commitStacks(files), m.pendingStacks())
	last := fmt.Sprintf("last good apply %s by pipeline #%s at %s", short(m.SHA), m.Pipeline, m.Updated)
	switch v {
	case infraApplied:
		return v, fmt.Sprintf("infra %s: applied (%s)", short(commit), last), nil
	case infraFailed:
		return v, fmt.Sprintf("infra %s: %s failed to apply and stays pending; every Scheduled run applies it again (%s)",
			short(commit), strings.Join(failing, ", "), last), nil
	}
	return v, fmt.Sprintf("infra %s: not applied yet; the next Scheduled run starts at %s UTC, `homelab ci run` starts one now (%s)",
		short(commit), nextScheduledRun(time.Now()).Format("15:04"), last), nil
}

// infraTarget opens infra's history, lazily or fetched (see infraGit), and
// resolves the commit to judge and its base. An empty base means the commit's
// own (commitBase).
func infraTarget(commit, base string, lazy bool) (*infraGit, func(), string, string, error) {
	g, cleanup, err := openInfraGitMode(lazy)
	if err != nil {
		return nil, nil, "", "", err
	}
	fail := func(err error) (*infraGit, func(), string, string, error) {
		cleanup()
		return nil, nil, "", "", err
	}
	if commit == "" {
		commit = "HEAD"
	}
	full, err := g.need(commit)
	if err != nil {
		return fail(fmt.Errorf("commit %s is not in infra master's history: %w", commit, err))
	}
	if base == "" {
		base, err = g.commitBase(full)
	} else {
		base, err = g.need(base)
	}
	if err != nil {
		return fail(err)
	}
	return g, cleanup, full, base, nil
}

func infraCIStatus(commit string) error {
	g, cleanup, full, base, err := infraTarget(commit, "", true)
	if err != nil {
		return err
	}
	defer cleanup()
	_, line, err := infraCommitStatus(g, base, full)
	if err != nil {
		return err
	}
	fmt.Println(line)
	return nil
}

// infraCIWatch polls the marker until the commit is applied (nil) or one of
// its stacks failed (an error), or the timeout passes.
func infraCIWatch(commit, base string, timeout time.Duration) error {
	g, cleanup, full, base, err := infraTarget(commit, base, true)
	if err != nil {
		return err
	}
	defer cleanup()
	if timeout <= 0 {
		timeout = infraWatchTimeout
	}
	deadline := time.Now().Add(timeout)
	last := ""
	for {
		v, line, err := infraCommitStatus(g, base, full)
		if err != nil {
			return err
		}
		if line != last {
			fmt.Fprintln(os.Stderr, "homelab: "+line)
			last = line
		}
		switch v {
		case infraApplied:
			fmt.Println(line)
			return nil
		case infraFailed:
			return errors.New(line)
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("gave up after %s: infra %s is still not applied", timeout, short(full))
		}
		time.Sleep(30 * time.Second)
	}
}

// infraRunNowWait bounds a Run now: up to an hour waiting for the apply lock
// (RAILS_APPLY_LOCK_WAIT in default.yml) plus the apply itself.
const infraRunNowWait = 2 * time.Hour

// infraRunNowAndJudge starts a Run now, waits for it, then judges the commit
// against the marker it left. A red run can still have applied this commit's
// stacks (another stack failed), and a run that found the lock busy or a
// Maintenance window open leaves the commit waiting, so the verdict comes from
// the marker, not from the run's colour. A run that gave way to a newer Run
// now leaves the commit waiting too: then the newer run is followed.
func infraRunNowAndJudge(c *wpClient, commit, base string, out io.Writer) error {
	n, err := startInfraRunNow(c, out)
	if err != nil {
		return err
	}
	fmt.Fprintf(out, "homelab: Run now started: infra pipeline #%d %s\n", n, infraRunURL(n))
	g, cleanup, full, base, err := infraTarget(commit, base, false)
	if err != nil {
		return err
	}
	defer cleanup()
	var v infraVerdict
	var line string
	judge := func() (bool, error) {
		var err error
		v, line, err = infraCommitStatus(g, base, full)
		return v != infraWaiting, err
	}
	n, p, err := followRunNow(c, n, infraRunNowWait, out, judge)
	if err != nil {
		return err
	}
	if _, err := judge(); err != nil {
		return err
	}
	switch v {
	case infraApplied:
		fmt.Fprintf(out, "homelab: Run now #%d %s; %s\n", n, p.Status, line)
		return nil
	case infraFailed:
		return fmt.Errorf("Run now #%d %s; %s", n, p.Status, line)
	}
	return fmt.Errorf("Run now #%d %s (failed steps: %s) and %s", n, p.Status, strings.Join(p.failedSteps(), ", "), line)
}

// isRunNow is a manual pipeline that runs default.yml: PIPELINE empty or
// ci-run (the `when` evaluate there, and scripts/ci-run superseded).
func isRunNow(p wpPipeline) bool {
	pl := p.Variables["PIPELINE"]
	return p.Event == "manual" && p.Branch == "master" && (pl == "" || pl == "ci-run")
}

// newerRunNow is the newest pending or running Run now created after
// `created`, 0 when there is none.
func newerRunNow(ps []wpPipeline, created int64) int {
	newest := 0
	for _, p := range ps {
		if isRunNow(p) && !isTerminalStatus(p.Status) && p.Created > created && p.Number > newest {
			newest = p.Number
		}
	}
	return newest
}

// liveRunNows are the pending or running Run nows other than `except`,
// newest first.
func liveRunNows(ps []wpPipeline, except int) []int {
	var out []int
	for _, p := range ps {
		if isRunNow(p) && !isTerminalStatus(p.Status) && p.Number != except {
			out = append(out, p.Number)
		}
	}
	sort.Sort(sort.Reverse(sort.IntSlice(out)))
	return out
}

// followRunNow waits for Run now n to end. A Run now still waiting for the
// apply lock gives way to a newer one (scripts/ci-run superseded, infra#368),
// which applies everything n would have, so when settled is nil or says the
// work is not done yet and a newer Run now is live, that one is waited for
// instead. Returns the run it ended on.
func followRunNow(c *wpClient, n int, timeout time.Duration, out io.Writer, settled func() (bool, error)) (int, wpPipelineDetail, error) {
	deadline := time.Now().Add(timeout)
	for {
		p, err := c.waitPipeline(infraRunRepo, n, time.Until(deadline), out)
		if err != nil {
			return n, p, err
		}
		if settled != nil {
			done, err := settled()
			if err != nil || done {
				return n, p, err
			}
		}
		ps, err := c.recentPipelines(infraRunRepo, 50)
		if err != nil {
			return n, p, err
		}
		m := newerRunNow(ps, p.Created)
		if m == 0 {
			return n, p, nil
		}
		fmt.Fprintf(out, "homelab: Run now #%d started after #%d and applies a newer master; #%d gave way to it if it was still waiting for the apply lock; following #%d %s\n", m, n, n, m, infraRunURL(m))
		n = m
	}
}

// startInfraRunNow starts a Run now and returns its pipeline number. It names
// the Run nows already live: any of them still waiting for the apply lock
// stops within a poll and leaves the apply to the new one (scripts/ci-run
// superseded), so Run nows started close together hold one agent slot, not
// one each (infra#368).
func startInfraRunNow(c *wpClient, out io.Writer) (int, error) {
	n, err := c.startManualPipeline(infraRunRepo, infraRunNowVars)
	if err != nil {
		return 0, fmt.Errorf("starting a Run now: %w", err)
	}
	ps, err := c.recentPipelines(infraRunRepo, 50)
	if err != nil {
		fmt.Fprintf(out, "homelab: could not list the other Run nows: %v\n", err)
		return n, nil
	}
	live := liveRunNows(ps, n)
	if len(live) == 0 {
		fmt.Fprintln(out, "homelab: no other Run now is pending or running")
		return n, nil
	}
	nums := make([]string, len(live))
	for i, m := range live {
		nums[i] = fmt.Sprintf("#%d", m)
	}
	fmt.Fprintf(out, "homelab: earlier Run nows still live: %s; any still waiting for the apply lock stops and leaves the apply to #%d, one holding it finishes its apply\n", strings.Join(nums, ", "), n)
	return n, nil
}

func infraRunURL(n int) string {
	return fmt.Sprintf("https://%s/repos/%d/pipeline/%d", wpHost, infraRunRepo, n)
}

const ciRunUsage = "usage: homelab ci run [infra] [--wait]"

// ciRun is `homelab ci run [repo] [--wait]`. It starts a pipeline, so it
// takes only the arguments it knows: -h/--help prints the usage, and any
// other flag or a second repo is refused before any API call.
func ciRun(args []string) error {
	repo, wait := "", false
	for _, a := range args {
		switch {
		case a == "-h" || a == "--help":
			fmt.Println(ciRunUsage)
			return nil
		case a == "--wait":
			wait = true
		case strings.HasPrefix(a, "-") || repo != "":
			return fmt.Errorf("%s (unexpected %q)", ciRunUsage, a)
		default:
			repo = a
		}
	}
	if repo == "" {
		repo = "infra"
	}
	if o, n, err := parseRepoFlag(repo); err != nil || !isInfraRepo(o, n) {
		return fmt.Errorf("only infra has a Run now (ADR-0064); app repos build on every push, so push to run one")
	}
	c, err := newWPClient()
	if err != nil {
		return err
	}
	n, err := startInfraRunNow(c, os.Stdout)
	if err != nil {
		return err
	}
	fmt.Printf("Run now started: infra pipeline #%d %s\n", n, infraRunURL(n))
	if !wait {
		return nil
	}
	n, p, err := followRunNow(c, n, infraRunNowWait, os.Stderr, nil)
	if err != nil {
		return err
	}
	fmt.Printf("#%d %s\n", n, p.Status)
	if isFailureStatus(p.Status) {
		return fmt.Errorf("Run now #%d %s; failed steps: %s", n, p.Status, strings.Join(p.failedSteps(), ", "))
	}
	return nil
}
