package main

import (
	"bytes"
	"net/http"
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

// The TV build asks ci-route for GitHub's runners only; GitHub took the job
// when the route started a run or found one building master's tip, and the
// devvm builds it on any other answer.
func TestReleaseTVAsksTheRouterForGitHubOnly(t *testing.T) {
	cases := []struct {
		result string
		github bool
	}{
		{"hosted", true},
		{"already-building", true},
		{"not-routed", false},
		{"failed", false},
	}
	for _, c := range cases {
		t.Run(c.result, func(t *testing.T) {
			api := serveCIRouteAPI(t, http.StatusOK,
				`{"id": 4, "workflow": "android.yml", "state": "done", "result": "`+c.result+`", "detail": "minutes at the gate", "run": null}`)
			var out bytes.Buffer
			r := &releaseRun{spec: tvRelease(), out: &out}
			if got := r.routeTVToGitHub(); got != c.github {
				t.Fatalf("%s: GitHub took the job = %v, want %v\n%s", c.result, got, c.github, out.String())
			}
			ask, auth := api.only(t)
			want := map[string]string{"repo": "ViktorBarzin/tv", "workflow": "android.yml", "ref": "master", "force": "hosted-only"}
			if !reflect.DeepEqual(ask, want) || auth != "Bearer route-token" {
				t.Errorf("asked %v with %q, want %v with the API token", ask, auth, want)
			}
			if !strings.Contains(out.String(), c.result) {
				t.Errorf("the log names the result %s: %q", c.result, out.String())
			}
		})
	}
}

func TestReleaseTVBuildsOnTheDevvmWhenTheRouterIsUnreachable(t *testing.T) {
	t.Setenv("HOMELAB_CI_ROUTE_URL", "http://127.0.0.1:1")
	t.Setenv("HOMELAB_CI_ROUTE_TOKEN", "route-token")
	var out bytes.Buffer
	r := &releaseRun{spec: tvRelease(), out: &out}
	if r.routeTVToGitHub() {
		t.Fatalf("an unreachable ci-route must leave the build to the devvm:\n%s", out.String())
	}
}

func TestReleaseParseArgsLocal(t *testing.T) {
	o, err := parseReleaseArgs([]string{"tv", "--tv", "--local"})
	if err != nil || !o.Local || !o.TV {
		t.Errorf("parseReleaseArgs --local = %+v %v", o, err)
	}
}
