package main

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"
)

// The fixtures are Woodpecker's answers for infra's two registrations on
// 2026-12-27 (trimmed to the fields the CLI reads). Repo 82 holds five push
// pipelines Woodpecker still calls "running" hours after the devvm disk
// incident; repo 1 holds a running drift-detection cron, which applies
// nothing.
func loadInfraPipelines(t *testing.T) map[int][]wpPipeline {
	t.Helper()
	out := map[int][]wpPipeline{}
	for repo, f := range map[int]string{82: "infra-pipelines-repo82.json", 1: "infra-pipelines-repo1.json"} {
		raw, err := os.ReadFile("testdata/woodpecker/" + f)
		if err != nil {
			t.Fatal(err)
		}
		var ps []wpPipeline
		if err := json.Unmarshal(raw, &ps); err != nil {
			t.Fatal(err)
		}
		out[repo] = ps
	}
	return out
}

func findPipeline(t *testing.T, ps []wpPipeline, n int) wpPipeline {
	t.Helper()
	for _, p := range ps {
		if p.Number == n {
			return p
		}
	}
	t.Fatalf("no pipeline %d in the fixture", n)
	return wpPipeline{}
}

func TestLiveInfraAppliesFromRecordedPipelines(t *testing.T) {
	byRepo := loadInfraPipelines(t)
	push := findPipeline(t, byRepo[82], 6382)
	recorded := time.Unix(1798397805, 0) // when the fixture was taken

	// Master is the stuck push's commit, but the push is older than the
	// pipeline timeout: a stale "running", not an apply in progress.
	if live := liveInfraApplies(byRepo, push.Commit, recorded); len(live) != 0 {
		t.Fatalf("a 2.7 h old running pipeline counted as live: %+v", live)
	}
	// The same pipeline a minute after it started is live.
	live := liveInfraApplies(byRepo, push.Commit, time.Unix(push.Created+60, 0))
	if len(live) != 1 || live[0].Number != 6382 || live[0].Repo != 82 {
		t.Fatalf("live = %+v, want push #6382 on repo 82", live)
	}
	// A running drift-detection cron on master's commit is no apply.
	drift := findPipeline(t, byRepo[1], 8825)
	if live := liveInfraApplies(byRepo, drift.Commit, time.Unix(drift.Created+60, 0)); len(live) != 0 {
		t.Fatalf("drift-detection counted as an apply: %+v", live)
	}
	// Another commit's pipeline does not count.
	if live := liveInfraApplies(byRepo, "1c9f9101c43d4c8958e7db73f5aae093d23076e3", time.Unix(push.Created+60, 0)); len(live) != 0 {
		t.Fatalf("a pipeline of another commit counted: %+v", live)
	}
}

func TestIsInfraApplyRun(t *testing.T) {
	cases := []struct {
		repo int
		p    wpPipeline
		want bool
	}{
		{82, wpPipeline{Event: "push", Branch: "master"}, true},
		{1, wpPipeline{Event: "push", Branch: "master"}, false}, // the mirror's push is filtered out
		{1, wpPipeline{Event: "cron", Cron: "ci-scheduled", Branch: "master"}, true},
		{1, wpPipeline{Event: "cron", Cron: "drift-detection", Branch: "master"}, false},
		{1, wpPipeline{Event: "manual", Branch: "master", Variables: map[string]string{"PIPELINE": "ci-run"}}, true},
		{1, wpPipeline{Event: "manual", Branch: "master", Variables: map[string]string{"PIPELINE": "gha-runner"}}, false},
		{82, wpPipeline{Event: "manual", Branch: "master"}, true},
		{82, wpPipeline{Event: "push", Branch: "wizard/x"}, false},
	}
	for _, c := range cases {
		if got := isInfraApplyRun(c.repo, c.p); got != c.want {
			t.Errorf("isInfraApplyRun(%d, %+v) = %v, want %v", c.repo, c.p, got, c.want)
		}
	}
}

func TestTfApplyRaceRefusal(t *testing.T) {
	master := "6ecfd8a20a5290e73831bcaf7a69cf1356a825be"
	live := []ciApplyRun{{Repo: 82, wpPipeline: wpPipeline{Number: 6371, Status: "running", Event: "push", Commit: master}}}
	msg := tfApplyRaceRefusal("rbac", master, live, []string{"k8s-node-tuning", "rbac"})
	for _, want := range []string{"refusing", "#6371", "homelab ci watch 6ecfd8a2"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal %q lacks %q", msg, want)
		}
	}
	if msg := tfApplyRaceRefusal("vault", master, live, []string{"rbac"}); msg != "" {
		t.Errorf("a stack CI is not applying was refused: %s", msg)
	}
	if msg := tfApplyRaceRefusal("rbac", master, nil, []string{"rbac"}); msg != "" {
		t.Errorf("refused with no live pipeline: %s", msg)
	}
}
