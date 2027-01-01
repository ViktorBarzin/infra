package main

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

func deployCommands() []Command {
	return []Command{
		{Path: []string{"deploy"}, Tier: TierWrite,
			Summary: "build an app's landed TV app here and put it live as its CI would: deploy tv [--tv] [--sha SHA] [--check]", Run: deployRelease},
		{Path: []string{"deploy", "wait"}, Tier: TierRead,
			Summary: "wait for <ns>/<deploy> to roll out the current (or --sha) image: deploy wait <ns>/<deploy> [--sha SHA] [--timeout 10m]", Run: deployWait},
	}
}

// deployWait closes the "did the NEW code land" gap: rollout status alone returns
// success on the OLD ReplicaSet, so we first wait for the deployment image to
// reference the expected sha, THEN block on rollout status.
func deployWait(args []string) error {
	target, _ := firstPositional(args)
	if target == "" || !strings.Contains(target, "/") {
		return fmt.Errorf("usage: homelab deploy wait <ns>/<deploy> [--sha SHA] [--timeout 10m]")
	}
	parts := strings.SplitN(target, "/", 2)
	ns, deploy := parts[0], parts[1]

	sha := flagValue(args, "--sha")
	if sha == "" {
		sha = short(currentHEAD())
	}
	timeout := 10 * time.Minute
	if t := flagValue(args, "--timeout"); t != "" {
		d, err := time.ParseDuration(t)
		if err != nil {
			return fmt.Errorf("bad --timeout %q: %v", t, err)
		}
		timeout = d
	}
	return waitDeployImageOf(ns, deploy, sha, timeout, remoteTagCommit)
}

// remoteTagCommit returns the commit a tag is on in the current repo's
// remotes, or "" when none has it. It asks the remotes, not the local tags:
// the build tags the release on Forgejo after the push being waited for.
func remoteTagCommit(tag string) string {
	remotes, err := exec.Command("git", "remote").Output()
	if err != nil {
		return ""
	}
	for _, r := range strings.Fields(string(remotes)) {
		out, err := exec.Command("git", "ls-remote", "--tags", r, "refs/tags/"+tag, "refs/tags/"+tag+"^{}").Output()
		if err != nil {
			continue
		}
		// An annotated tag lists the tag object, then ^{} with its commit;
		// the last line is the commit either way.
		lines := strings.Fields(strings.TrimSpace(string(out)))
		if len(lines) >= 2 {
			return lines[len(lines)-2]
		}
	}
	return ""
}

// waitDeployImage waits up to timeout for ns/deploy's image to reference sha
// (when sha is set), then for its rollout to finish.
func waitDeployImage(ns, deploy, sha string, timeout time.Duration) error {
	return waitDeployImageOf(ns, deploy, sha, timeout, nil)
}

// waitDeployImageOf is waitDeployImage with the version check of
// judgeImageRead: tagCommit resolves a git tag to its commit.
func waitDeployImageOf(ns, deploy, sha string, timeout time.Duration, tagCommit func(tag string) string) error {
	deadline := time.Now().Add(timeout)

	if sha != "" {
		fmt.Fprintf(os.Stderr, "homelab: waiting for %s/%s image to match %s...\n", ns, deploy, sha)
		matched := false
		for time.Now().Before(deadline) {
			img, err := kubectlCapture(ns, "get", "deploy", deploy, "-o", "jsonpath={.spec.template.spec.containers[*].image}")
			ok, gone := judgeImageRead(img, err, sha, tagCommit)
			if gone != nil {
				return fmt.Errorf("%s/%s: %w", ns, deploy, gone)
			}
			if ok {
				matched = true
				break
			}
			time.Sleep(10 * time.Second)
		}
		if !matched {
			return fmt.Errorf("timed out: %s/%s image never matched %q", ns, deploy, sha)
		}
	}
	rollout := time.Until(deadline)
	if rollout < 3*time.Minute {
		rollout = 3 * time.Minute
	}
	fmt.Fprintf(os.Stderr, "homelab: rollout status %s/%s...\n", ns, deploy)
	return kubectlStream(ns, "rollout", "status", "deploy/"+deploy, fmt.Sprintf("--timeout=%ds", int(rollout.Seconds())))
}
