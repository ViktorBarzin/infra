package main

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
	"k8s.io/apimachinery/pkg/runtime"
)

// US5.1, status.state: the state ConfigMap holds the phase, the Cold start
// time, the budget, each namespace's group and release and Ready times, and
// the queue; the same state is exported as metrics.
func TestStateConfigMapAndMetrics_US5_1(t *testing.T) {
	apiStart := t0.Add(-time.Minute)
	e := newEnv(t, joinObjs(baseObjects(apiStart),
		heldApps("a-uf", groupUserFacing, "c-nth", groupNiceToHave, "d-nth", groupNiceToHave))...)
	e.coldStart()

	d := e.stateData()
	for _, k := range []string{"phase", "coldStartKey", "coldStartAt", "kind", "holdAt", "holdUntil", "infraReadyAt",
		"releaseStartedAt", "groupReleaseStartedAt", "budget", "namespaces", "queue", "rehearsal", "updatedAt"} {
		if _, ok := d[k]; !ok {
			t.Errorf("state key %s missing", k)
		}
	}
	if d["phase"] != phaseReleasing || d["coldStartAt"] != apiStart.Format(time.RFC3339) || d["budget"] != "1" {
		t.Errorf("state = %v", d)
	}
	if d["holdUntil"] != apiStart.Add(90*time.Minute).Format(time.RFC3339) {
		t.Errorf("holdUntil = %s", d["holdUntil"])
	}
	var nss map[string]map[string]any
	if err := json.Unmarshal([]byte(d["namespaces"]), &nss); err != nil {
		t.Fatal(err)
	}
	if nss["a-uf"]["group"] != groupUserFacing || nss["a-uf"]["releasedAt"] != t0.Format(time.RFC3339) || nss["a-uf"]["readyAt"] != "" || nss["a-uf"]["deadline"] != false {
		t.Errorf("namespaces[a-uf] = %v", nss["a-uf"])
	}
	if d["queue"] != `[["c-nth"],["d-nth"]]` {
		t.Errorf("queue = %s", d["queue"])
	}
	if !strings.Contains(d["groupReleaseStartedAt"], `"2-user-facing":"`+t0.Format(time.RFC3339)+`"`) {
		t.Errorf("groupReleaseStartedAt = %s", d["groupReleaseStartedAt"])
	}

	m := e.c.metrics
	if testutil.ToFloat64(m.phase.WithLabelValues(phaseReleasing)) != 1 || testutil.ToFloat64(m.phase.WithLabelValues(phaseIdle)) != 0 {
		t.Error("cold_start_phase wrong")
	}
	if testutil.ToFloat64(m.budget) != 1 || testutil.ToFloat64(m.released.WithLabelValues(groupUserFacing)) != 1 ||
		testutil.ToFloat64(m.released.WithLabelValues(groupNiceToHave)) != 0 || testutil.ToFloat64(m.ready.WithLabelValues(groupUserFacing)) != 0 {
		t.Error("budget or released/ready gauges wrong")
	}
	if got := testutil.ToFloat64(m.inFlight); got != 1 {
		t.Errorf("cold_start_in_flight = %v, want 1 (a-uf released, not Ready)", got)
	}
}

// pace.budget: a namespace is in flight from its release until it is Ready,
// for at most 30 min.
func TestInFlight(t *testing.T) {
	now := t0.Add(time.Hour)
	s := newState()
	s.Namespaces = map[string]*NSState{
		"starting":   {ReleasedAt: stampOf(now.Add(-10 * time.Minute))},
		"almost-out": {ReleasedAt: stampOf(now.Add(-30*time.Minute + time.Second))},
		"aged-out":   {ReleasedAt: stampOf(now.Add(-30 * time.Minute))},
		"ready":      {ReleasedAt: stampOf(now.Add(-time.Minute)), ReadyAt: stampOf(now)},
		"held":       {},
	}
	if got := s.inFlight(now); got != 2 {
		t.Fatalf("inFlight = %d, want 2 (starting, almost-out)", got)
	}
}

// status.state and detect.once: the state round-trips through the
// ConfigMap, so a restarted controller resumes the Release where it was.
func TestStateRoundTripResumesRelease(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("a-uf", groupUserFacing, "c-nth", groupNiceToHave), []runtime.Object{})...)
	e.coldStart()
	before := e.c.state.data()
	e.restart()
	if after := e.c.state.data(); !mapsEqual(before, after) {
		t.Fatalf("state changed across a restart:\n%v\n%v", before, after)
	}
	e.operator(true)
	e.advance(10 * time.Second)
	if !e.released("c-nth") {
		t.Fatal("Release did not resume")
	}
}

func mapsEqual(a, b map[string]string) bool {
	if len(a) != len(b) {
		return false
	}
	for k, v := range a {
		if b[k] != v {
			return false
		}
	}
	return true
}
