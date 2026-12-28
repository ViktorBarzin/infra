package main

import (
	"fmt"
	"strconv"
	"time"
)

// The TV app builds on GitHub's hosted runners while the private minutes last,
// through the same router every other build uses (ci/route, "hosted-only"
// because the homelab runner has no Android SDK), and on the devvm otherwise.
// tv ADR 2026-11-29-tv-builds-on-github-first.

type buildPlace int

const (
	buildOnGitHub buildPlace = iota
	buildOnDevvm
)

func (p buildPlace) String() string {
	if p == buildOnGitHub {
		return "GitHub"
	}
	return "the devvm"
}

// tvBuildPlace says where the TV build should run first. GitHub's
// workflow_dispatch builds a branch's tip, so an earlier commit builds here.
func tvBuildPlace(o releaseOpts, target, masterTip string) (buildPlace, string) {
	switch {
	case o.Local:
		return buildOnDevvm, "--local"
	case target != masterTip:
		return buildOnDevvm, "--sha names a commit before master's tip, and GitHub builds only the tip"
	}
	return buildOnGitHub, "master's tip; the devvm builds it if GitHub does not take the job"
}

// routeTVToGitHub asks ci-route to start the TV workflow on GitHub's runners
// only, and reports whether GitHub took the job. Any other answer means it
// dispatched nothing: the minutes are at the gate (not-routed), GitHub
// refused the job, or the route itself broke. Each leaves the build to the
// devvm, and the devvm path refuses to push a code that appeared on ghcr
// meanwhile, so a build GitHub started anyway cannot be published twice.
func (r *releaseRun) routeTVToGitHub() bool {
	rt, err := ciRouteRequest(ciRouteAsk{Repo: "ViktorBarzin/" + r.spec.GitHubRepo, Workflow: r.spec.TVWorkflow,
		Ref: "master", Force: "hosted-only"})
	if err != nil {
		r.say("GitHub did not take the job (%v); building here", err)
		return false
	}
	r.say("asked ci-route for GitHub's runners: %s %s", r.spec.TVWorkflow, rt.outcome())
	return true
}

// awaitGitHubTV waits for the GitHub run to build, push and publish. The run
// builds master's tip when it starts, so a newer code than planned counts.
func (r *releaseRun) awaitGitHubTV(code int) error {
	r.say("GitHub is building the TV app; waiting for %s/api/app/latest to offer %d or newer (about 15 minutes)", r.spec.Site, code)
	deadline := time.Now().Add(45 * time.Minute)
	for {
		live, _, err := r.liveTVLatest()
		if err == nil && live >= code {
			m, ok, err := r.reg.manifest(r.spec.TVRepo, strconv.Itoa(live))
			if err != nil || !ok {
				return fmt.Errorf("televisions are offered %d but %s:%d is not readable on ghcr (err %v)", live, r.spec.TVRepo, live, err)
			}
			return r.confirmTV(live, m.layerDigest("app-release.apk"))
		}
		if time.Now().After(deadline) {
			return fmt.Errorf("GitHub did not publish %d within 45 minutes; see https://github.com/ViktorBarzin/%s/actions/workflows/%s, then run homelab deploy %s --tv --local to build it here",
				code, r.spec.GitHubRepo, r.spec.TVWorkflow, r.spec.App)
		}
		time.Sleep(30 * time.Second)
	}
}
