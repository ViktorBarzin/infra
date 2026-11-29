package main

import (
	"reflect"
	"strings"
	"testing"
)

// The TV app builds on GitHub's runners while the router lets it, and on the
// devvm otherwise (tv ADR 2026-11-29-tv-builds-on-github-first).

func TestReleaseTVBuildsOnGitHubAtMastersTip(t *testing.T) {
	place, why := tvBuildPlace(releaseOpts{App: "tv", TV: true}, "abc", "abc")
	if place != buildOnGitHub {
		t.Errorf("tip of master: place = %v (%s), want GitHub", place, why)
	}
}

func TestReleaseTVBuildsOnTheDevvmForAnOlderCommit(t *testing.T) {
	// GitHub's workflow_dispatch builds a branch's tip, never a given commit.
	place, why := tvBuildPlace(releaseOpts{App: "tv", TV: true, SHA: "old"}, "old", "tip")
	if place != buildOnDevvm || !strings.Contains(why, "--sha") {
		t.Errorf("older commit: place = %v (%s), want the devvm, naming --sha", place, why)
	}
}

func TestReleaseTVBuildsOnTheDevvmWhenAskedLocal(t *testing.T) {
	place, why := tvBuildPlace(releaseOpts{App: "tv", TV: true, Local: true}, "abc", "abc")
	if place != buildOnDevvm || !strings.Contains(why, "--local") {
		t.Errorf("--local: place = %v (%s), want the devvm, naming --local", place, why)
	}
}

func TestReleaseTVAsksTheRouterForGitHubOnly(t *testing.T) {
	got := tvRouteVars(tvRelease())
	want := map[string]string{
		"PIPELINE":       "ci-route",
		"ROUTE_REPO":     "tv",
		"ROUTE_WORKFLOW": "android.yml",
		"ROUTE_REF":      "master",
		"ROUTE_FORCE":    "hosted-only",
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("tvRouteVars = %v, want %v", got, want)
	}
}

func TestReleaseParseArgsLocal(t *testing.T) {
	o, err := parseReleaseArgs([]string{"tv", "--tv", "--local"})
	if err != nil || !o.Local || !o.TV {
		t.Errorf("parseReleaseArgs --local = %+v %v", o, err)
	}
}
