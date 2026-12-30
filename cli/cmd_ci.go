package main

import (
	"fmt"
	"os"
	"strings"
	"time"
)

func ciCommands() []Command {
	return []Command{
		{Path: []string{"ci", "status"}, Tier: TierRead,
			Summary: "pipeline status for HEAD/a commit; in infra, whether the last good apply contains it: ci status [commit] [--repo <owner/name>]", Run: ciStatus},
		{Path: []string{"ci", "watch"}, Tier: TierRead,
			Summary: "poll the pipeline to terminal, waiting as long as the build takes; in infra, until the commit is applied; non-zero on failure: ci watch [commit] [--repo <owner/name>] [--timeout 45m] [--appear-grace 10m]", Run: ciWatch},
		{Path: []string{"ci", "run"}, Tier: TierWrite,
			Summary: "start an infra Run now (applies master, as the hourly Scheduled run does): ci run [infra] [--wait]", Run: ciRun},
	}
}

func short(s string) string {
	if len(s) > 8 {
		return s[:8]
	}
	return s
}

func firstLine(s string) string { return strings.SplitN(s, "\n", 2)[0] }

// currentHEAD returns the full HEAD sha of the cwd repo (empty if not a repo).
func currentHEAD() string {
	cwd, _ := os.Getwd()
	root, err := gitRepoRoot(cwd)
	if err != nil {
		return ""
	}
	sha, _ := gitOutput(root, "rev-parse", "HEAD")
	return sha
}

func ciStatus(args []string) error {
	commit := ciPositionalCommit(args)
	if targetsInfra(flagValue(args, "--repo")) {
		return infraCIStatus(commit)
	}
	c, err := newWPClient()
	if err != nil {
		return err
	}
	id, err := c.repoID(flagValue(args, "--repo"))
	if err != nil {
		return err
	}
	p, err := c.findPipeline(id, commit)
	if err != nil {
		return err
	}
	fmt.Printf("#%d %s event=%s %s %s\n", p.Number, p.Status, p.Event, short(p.Commit), firstLine(p.Message))
	return nil
}

func ciWatch(args []string) error {
	commit := ciPositionalCommit(args)
	if targetsInfra(flagValue(args, "--repo")) {
		policy, err := parseCIWaitFlags(args)
		if err != nil {
			return err
		}
		return infraCIWatch(commit, "", policy.runTimeout)
	}
	if commit == "" {
		commit = currentHEAD()
	}
	// With --repo naming another repo, "latest pipeline there" is the obvious
	// intent and needs no local commit.
	if commit == "" && flagValue(args, "--repo") == "" {
		return fmt.Errorf("no commit given and not in a git repo (pass a commit, or --repo <owner/name> to watch another repo's latest)")
	}
	policy, err := parseCIWaitFlags(args)
	if err != nil {
		return err
	}
	// A repo that ci-route builds has no Woodpecker pipeline per push: follow
	// ci-route's record of the commit and its GitHub runs instead.
	if commit != "" {
		if repo, rerr := forgejoRepoName(flagValue(args, "--repo")); rerr == nil {
			if handled, werr := ciRouteWatch(repo, commit, policy); handled {
				return werr
			}
		}
	}
	c, err := newWPClient()
	if err != nil {
		return err
	}
	id, err := c.repoID(flagValue(args, "--repo"))
	if err != nil {
		return err
	}
	// A build takes as long as it takes. The old fixed 20m deadline reported a
	// still-running (and a nonexistent) pipeline as "CI did not go green", which
	// is a claim about the build that we had not earned.
	start := time.Now()
	seen := false
	last := ""
	for {
		p, err := c.findPipeline(id, commit)
		if err != nil {
			if last != "waiting" {
				fmt.Fprintf(os.Stderr, "homelab: waiting for pipeline (%s)...\n", short(commit))
				last = "waiting"
			}
		} else {
			seen = true
			if p.Status != last {
				fmt.Fprintf(os.Stderr, "homelab: #%d %s\n", p.Number, p.Status)
				last = p.Status
			}
			if isTerminalStatus(p.Status) {
				fmt.Printf("#%d %s %s\n", p.Number, p.Status, short(commit))
				if isFailureStatus(p.Status) {
					return fmt.Errorf("pipeline #%d %s (woodpecker repo, see UI/DB for the failing step)", p.Number, p.Status)
				}
				return nil
			}
		}
		switch policy.decide(seen, time.Since(start)) {
		case ciGiveUpNoPipeline:
			return fmt.Errorf("%w (waited %s for %s; this repo may build elsewhere — some repos build on GitHub Actions and only deploy through Woodpecker, on an event that carries a different commit)",
				errNoCIPipeline, policy.appearGrace, short(commit))
		case ciGiveUpTimeout:
			return fmt.Errorf("%w: gave up after the requested --timeout %s; pipeline for %s was still running, not failing", errCIStillRunning, policy.runTimeout, short(commit))
		}
		time.Sleep(15 * time.Second)
	}
}

// ciPositionalCommit reads the commit argument while skipping flag VALUES.
// firstPositional alone would read `ci status --repo infra` as commit "infra",
// which then matches no pipeline and reports a confusing empty result.
func ciPositionalCommit(args []string) string {
	valueFlags := map[string]bool{"--repo": true}
	for i := 0; i < len(args); i++ {
		a := args[i]
		if valueFlags[a] {
			i++ // skip its value
			continue
		}
		if strings.HasPrefix(a, "-") {
			continue
		}
		return a
	}
	return ""
}
