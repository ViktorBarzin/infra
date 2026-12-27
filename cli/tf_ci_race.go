package main

import (
	"fmt"
	"os"
	"strings"
	"time"
)

// A hand apply racing CI ([agent-friction] #5). On 2026-12-27 three manual
// `homelab tf apply rbac` runs, about 25 minutes, ran while pipeline #6371
// applied the same commit. tf apply now refuses when an infra apply pipeline
// is running or queued for master's commit and the stack is one CI has yet
// to apply on master.

// infraForgejoRepo is Woodpecker's Forgejo registration of infra: push
// pipelines and the "Run pipeline" button run there. infraRunRepo (1) takes
// the Scheduled runs and agents' Run now.
const infraForgejoRepo = 82

// isInfraApplyRun reports whether a pipeline on Woodpecker repo `repo` runs
// .woodpecker/default.yml, the apply, using that file's `when:` filter.
func isInfraApplyRun(repo int, p wpPipeline) bool {
	if p.Branch != "" && p.Branch != "master" {
		return false
	}
	pipeline := p.Variables["PIPELINE"]
	switch {
	case repo == infraForgejoRepo && p.Event == "push":
		return true
	case repo == infraRunRepo && p.Event == "cron":
		return p.Cron == "ci-scheduled"
	case (repo == infraRunRepo || repo == infraForgejoRepo) && p.Event == "manual":
		return pipeline == "" || pipeline == "ci-run"
	}
	return false
}

// ciApplyRun is a live infra apply pipeline.
type ciApplyRun struct {
	Repo int
	wpPipeline
}

func (r ciApplyRun) url() string {
	return fmt.Sprintf("https://%s/repos/%d/pipeline/%d", wpHost, r.Repo, r.Number)
}

// infraApplyMaxAge is the infra repo's pipeline timeout. Woodpecker can
// leave a pipeline "running" for good when its agent dies (five such on
// 2026-12-27 after the devvm disk incident), so an older one is not live.
const infraApplyMaxAge = 2 * time.Hour

// liveInfraApplies keeps the apply pipelines of master's commit that are
// running or queued and younger than the pipeline timeout.
func liveInfraApplies(byRepo map[int][]wpPipeline, master string, now time.Time) []ciApplyRun {
	var out []ciApplyRun
	for _, repo := range []int{infraForgejoRepo, infraRunRepo} {
		for _, p := range byRepo[repo] {
			if p.Commit == "" || !strings.HasPrefix(master, p.Commit) {
				continue
			}
			if now.Sub(time.Unix(p.Created, 0)) > infraApplyMaxAge {
				continue
			}
			if !isTerminalStatus(p.Status) && isInfraApplyRun(repo, p) {
				out = append(out, ciApplyRun{Repo: repo, wpPipeline: p})
			}
		}
	}
	return out
}

// tfApplyRaceRefusal is the refusal text when a live apply pipeline will
// apply stack, "" otherwise. unapplied is every stack CI has yet to apply on
// master: changed since the last good apply, plus the pending ones.
func tfApplyRaceRefusal(stack, master string, live []ciApplyRun, unapplied []string) string {
	if len(live) == 0 || !ndContains(unapplied, stack) {
		return ""
	}
	r := live[0]
	return fmt.Sprintf("refusing: CI is about to apply %q. Woodpecker pipeline #%d (%s, %s, commit %s) is %s, and %s on master %s is not applied yet.\n"+
		"Wait for it instead of racing it: homelab ci watch %s\n"+
		"Apply by hand only when CI will not run it (HOMELAB_TF_APPLY_IGNORE_CI=1 skips this check).",
		stack, r.Number, r.url(), r.Event, short(r.Commit), r.Status, stack, short(master), short(master))
}

// checkTfApplyRace asks Woodpecker and the apply marker whether CI is about
// to apply stack. A check that cannot run is reported and does not block:
// the apply it guards is the way out when CI itself is broken.
func checkTfApplyRace(stack string) error {
	if os.Getenv("HOMELAB_TF_APPLY_IGNORE_CI") == "1" {
		return nil
	}
	warn := func(err error) error {
		fmt.Fprintf(os.Stderr, "homelab: could not check whether CI is applying %s (%v); going ahead\n", stack, err)
		return nil
	}
	c, err := newWPClient()
	if err != nil {
		return warn(err)
	}
	byRepo := map[int][]wpPipeline{}
	for _, repo := range []int{infraForgejoRepo, infraRunRepo} {
		ps, err := c.recentPipelines(repo, 25)
		if err != nil {
			return warn(err)
		}
		byRepo[repo] = ps
	}
	if !anyLiveApply(byRepo) {
		return nil // nothing running: skip the git fetch
	}
	g, cleanup, err := openInfraGit()
	if err != nil {
		return warn(err)
	}
	defer cleanup()
	master, err := g.resolve("FETCH_HEAD")
	if err != nil {
		if master, err = g.resolve("master"); err != nil {
			return warn(err)
		}
	}
	live := liveInfraApplies(byRepo, master, time.Now())
	if len(live) == 0 {
		return nil
	}
	m, err := readApplyMarker()
	if err != nil {
		return warn(err)
	}
	files, err := g.files(m.SHA, master)
	if err != nil {
		return warn(err)
	}
	unapplied := append(commitStacks(files), m.pendingStacks()...)
	if msg := tfApplyRaceRefusal(stack, master, live, unapplied); msg != "" {
		return fmt.Errorf("%s", strings.TrimSpace(msg))
	}
	return nil
}

// anyLiveApply reports whether any apply pipeline is running or queued,
// whatever its commit.
func anyLiveApply(byRepo map[int][]wpPipeline) bool {
	for repo, ps := range byRepo {
		for _, p := range ps {
			if !isTerminalStatus(p.Status) && isInfraApplyRun(repo, p) {
				return true
			}
		}
	}
	return false
}
