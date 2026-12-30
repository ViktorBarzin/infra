package main

import (
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
	"k8s.io/apimachinery/pkg/runtime"
)

func releasedSet(e *env) []string {
	var out []string
	for _, ns := range []string{"a-uf", "b-uf", "c-nth", "immich", "immich-memories", "tv", "servarr", "aaa", "x", "y", "z"} {
		if e.released(ns) {
			out = append(out, ns)
		}
	}
	return out
}

// US2.1, release.infra-gate: nothing is released until every Deployment
// and StatefulSet in the critical group is Ready.
func TestNothingReleasedBeforeCriticalReady_US2_1(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), []runtime.Object{
		namespace("authentik", groupCritical), deploy("authentik", "server", 1, 0),
	}, heldApps("echo", groupNiceToHave))...)
	e.coldStart()
	for range 20 {
		e.advance(time.Minute)
	}
	if e.released("echo") || e.c.state.Phase != phaseHolding {
		t.Fatalf("released before the critical group was Ready: phase %s", e.c.state.Phase)
	}
	e.setReady("authentik", "server", 1)
	e.advance(10 * time.Second)
	if !e.released("echo") || e.c.state.InfraReadyAt.IsZero() {
		t.Fatal("not released once the critical group was Ready")
	}
}

// US2.1, release.infra-gate: or 30 min after the Hold.
func TestReleaseStarts30MinAfterHold_US2_1(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), []runtime.Object{
		namespace("authentik", groupCritical), deploy("authentik", "server", 1, 0),
	}, heldApps("echo", groupNiceToHave))...)
	e.coldStart()
	e.advance(29*time.Minute + 50*time.Second)
	if e.released("echo") {
		t.Fatal("released before 30 min")
	}
	e.advance(10 * time.Second)
	if !e.released("echo") || !e.c.state.InfraReadyAt.IsZero() {
		t.Fatal("not released at 30 min, or the critical group counted Ready")
	}
}

// US2.2, release.groups: user-facing first; nice-to-have starts once every
// user-facing namespace is released, without waiting for them to be Ready,
// and uses the free slots.
func TestUserFacingThenNiceToHave_US2_2(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("c-nth", groupNiceToHave, "a-uf", groupUserFacing, "b-uf", groupUserFacing))...)
	e.coldStart()
	if got := releasedSet(e); !reflect.DeepEqual(got, []string{"a-uf"}) {
		t.Fatalf("tick 1 released %v", got)
	}
	e.c.state.Budget = 3
	e.advance(10 * time.Second)
	if got := releasedSet(e); !reflect.DeepEqual(got, []string{"a-uf", "b-uf", "c-nth"}) {
		t.Fatalf("tick 2 released %v; the user-facing ones are not Ready and must not block", got)
	}
	if e.c.state.Namespaces["a-uf"].ReadyAt.IsZero() == false {
		t.Fatal("a-uf counted Ready before the operator restored it")
	}
}

// US2.9, pace.budget: with as many namespaces in flight as the budget,
// nothing more is released until one is Ready.
func TestInFlightCapsConcurrentStarts_US2_9(t *testing.T) {
	var apps []string
	for i := range 6 {
		apps = append(apps, fmt.Sprintf("app%d", i), groupNiceToHave)
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...))...)
	e.coldStart()
	e.c.state.Budget = 2
	e.advance(10 * time.Second)
	if got := releasedCount(e); got != 2 {
		t.Fatalf("released %d at budget 2, want 2", got)
	}
	for range 4 {
		e.advance(10 * time.Second)
	}
	if got := releasedCount(e); got != 2 {
		t.Fatalf("released %d with 2 in flight at budget 2, want 2", got)
	}
	e.operator(true)
	e.advance(10 * time.Second)
	if got := releasedCount(e); got != 4 {
		t.Fatalf("released %d once the 2 in flight were Ready, want 4", got)
	}
}

// pace.budget: a namespace that becomes Ready frees its slot in the same tick.
func TestReadyFreesSlotSameTick(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("a-uf", groupUserFacing, "b-uf", groupUserFacing))...)
	e.coldStart()
	e.operator(true)
	e.advance(10 * time.Second)
	if !e.released("b-uf") {
		t.Fatal("b-uf waited a tick after a-uf became Ready")
	}
}

// US2.6, pace.budget: with every slot taken by namespaces that never become
// Ready, the Release still lets one namespace go every minute.
func TestCapFullStillReleasesOneAMinute_US2_6(t *testing.T) {
	var apps []string
	for i := range 8 {
		apps = append(apps, fmt.Sprintf("app%d", i), groupNiceToHave)
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...))...)
	e.coldStart()
	e.c.state.Budget = 2
	e.advance(10 * time.Second)
	before := releasedCount(e)
	for range 18 { // 3 min
		e.advance(10 * time.Second)
	}
	if got := releasedCount(e) - before; got != 3 {
		t.Fatalf("released %d in 3 min with the cap full, want 3", got)
	}
}

func releasedCount(e *env) int {
	n := 0
	for _, st := range e.c.state.Namespaces {
		if !st.ReleasedAt.IsZero() {
			n++
		}
	}
	return n
}

// US2.3, release.order: more transitive dependents first, then by name.
func TestOrderByDependentsThenName_US2_3(t *testing.T) {
	g := &Graph{Edges: []Edge{
		{Src: "app1", Dst: "db"}, {Src: "app2", Dst: "db"}, {Src: "app1", Dst: "cache"}, {Src: "cache", Dst: "db"},
	}}
	targets := map[string]string{"app1": groupNiceToHave, "app2": groupNiceToHave, "db": groupNiceToHave, "cache": groupNiceToHave}
	var got [][]string
	for _, u := range planRelease(targets, indexGraph(g)) {
		got = append(got, u.members)
	}
	want := [][]string{{"db"}, {"cache"}, {"app1"}, {"app2"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("order = %v, want %v", got, want)
	}
}

// US2.4, release.deps: immich-memories waits while immich is released but
// not Ready, and goes once immich is Ready.
func TestWaitsForDependencyReady_US2_4(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("immich", groupUserFacing, "immich-memories", groupNiceToHave),
		[]runtime.Object{graphCopy("immich-memories", "immich")})...)
	e.coldStart()
	if got := releasedSet(e); !reflect.DeepEqual(got, []string{"immich"}) {
		t.Fatalf("tick 1 released %v", got)
	}
	for range 6 {
		e.advance(10 * time.Second)
	}
	if e.released("immich-memories") {
		t.Fatal("released while immich was not Ready")
	}
	e.operator(true)
	e.advance(10 * time.Second)
	st := e.c.state.Namespaces["immich-memories"]
	if st.ReleasedAt.IsZero() || st.Deadline {
		t.Fatalf("immich-memories after immich Ready: %+v", st)
	}
}

// US2.8, release.deps and alert.deadline: dependencies still not Ready 30
// min after the group's release began: released anyway, flagged, and
// cold_start_deadline_release_timestamp_seconds names it.
func TestDeadlineRelease_US2_8(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("immich", groupUserFacing, "immich-memories", groupNiceToHave),
		[]runtime.Object{graphCopy("immich-memories", "immich")})...)
	e.coldStart()
	e.advance(10 * time.Second) // the nice-to-have group starts here
	started := e.c.state.GroupReleaseStartedAt[groupNiceToHave]
	if started.IsZero() {
		t.Fatal("nice-to-have group did not start")
	}
	e.clock = started.Add(29 * time.Minute)
	e.tick()
	if e.released("immich-memories") {
		t.Fatal("released before the deadline")
	}
	e.advance(time.Minute)
	st := e.c.state.Namespaces["immich-memories"]
	if st.ReleasedAt.IsZero() || !st.Deadline {
		t.Fatalf("not released on the deadline: %+v", st)
	}
	got := testutil.ToFloat64(e.c.metrics.deadlineRelease.WithLabelValues("immich-memories"))
	if got != float64(e.clock.Unix()) {
		t.Fatalf("deadline metric = %v, want %d", got, e.clock.Unix())
	}
}

// US2.5, release.cycles: two namespaces that depend on each other go
// together, even on a budget of 1.
func TestCycleReleasedTogether_US2_5(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("x", groupNiceToHave, "y", groupNiceToHave, "aaa", groupNiceToHave),
		[]runtime.Object{graphCopy("x", "y", "y", "x", "aaa", "x")})...)
	e.coldStart()
	if got := releasedSet(e); !reflect.DeepEqual(got, []string{"x", "y"}) {
		t.Fatalf("tick 1 released %v, want the cycle x,y together", got)
	}
	if !reflect.DeepEqual(e.c.state.Queue, [][]string{{"aaa"}}) {
		t.Fatalf("queue = %v", e.c.state.Queue)
	}
}

// release.pull-forward: a nice-to-have namespace a user-facing one depends
// on releases with the user-facing group (tv needs servarr).
func TestPullForward(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("tv", groupUserFacing, "servarr", groupNiceToHave, "aaa", groupNiceToHave),
		[]runtime.Object{graphCopy("tv", "servarr")})...)
	e.coldStart()
	if got := releasedSet(e); !reflect.DeepEqual(got, []string{"servarr"}) {
		t.Fatalf("tick 1 released %v, want servarr pulled into the user-facing group", got)
	}
	e.operator(true)
	e.advance(10 * time.Second)
	if got := releasedSet(e); !reflect.DeepEqual(got, []string{"tv", "servarr"}) {
		t.Fatalf("tick 2 released %v", got)
	}
	if e.c.state.Namespaces["servarr"].Group != groupNiceToHave {
		t.Fatal("state must keep servarr's own group")
	}
}

// release.remove: releasing removes the Hold annotation only; the
// workloads stay as the Hold left them until GoKubeDownscaler restores them.
func TestReleaseRemovesAnnotationOnly(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), []runtime.Object{
		namespace("echo", groupNiceToHave), deploy("echo", "echo", 2, 2),
	})...)
	e.coldStart()
	if !e.released("echo") || e.holdOf("echo") != "" {
		t.Fatal("echo not released")
	}
	d := e.deployment("echo", "echo")
	if *d.Spec.Replicas != 0 || d.Annotations[annOriginalReplicas] != "2" {
		t.Fatalf("controller restored the workload itself: replicas %d record %q", *d.Spec.Replicas, d.Annotations[annOriginalReplicas])
	}
}

// graph.missing: with no copy, order by group then name and wait for
// nothing; cold_start_graph_age_seconds is absent so ColdStartGraphStale fires.
func TestNoGraphCopyOrdersByGroupThenName(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("z", groupNiceToHave, "y", groupUserFacing, "x", groupNiceToHave))...)
	e.coldStart()
	want := [][]string{{"x"}, {"z"}}
	if !reflect.DeepEqual(e.c.state.Queue, want) || !e.released("y") {
		t.Fatalf("queue = %v, released y = %v", e.c.state.Queue, e.released("y"))
	}
	if n := testutil.CollectAndCount(graphAge{e.c.metrics}); n != 0 {
		t.Fatalf("graph age exported %d series with no copy", n)
	}
}

// The Release ends when every target is released and Ready; the phase goes
// back to idle with the timings kept (status.state).
func TestReleaseFinishes(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("a-uf", groupUserFacing, "c-nth", groupNiceToHave))...)
	e.coldStart()
	for range 4 {
		e.operator(true)
		e.advance(10 * time.Second)
	}
	if e.c.state.Phase != phaseIdle {
		t.Fatalf("phase = %s", e.c.state.Phase)
	}
	for _, ns := range []string{"a-uf", "c-nth"} {
		st := e.c.state.Namespaces[ns]
		if st.ReleasedAt.IsZero() || st.ReadyAt.IsZero() {
			t.Errorf("%s timings missing: %+v", ns, st)
		}
	}
	if got := e.stateData()["phase"]; got != phaseIdle {
		t.Fatalf("saved phase = %s", got)
	}
}

// Past the Hold's end the operator has restored everything; the controller
// clears the remaining expired annotations at once.
func TestExpiredHoldClearsTheRest(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("immich", groupUserFacing, "immich-memories", groupNiceToHave, "aaa", groupNiceToHave),
		[]runtime.Object{graphCopy("immich-memories", "immich")})...)
	e.coldStart()
	e.c.state.Budget = 0
	e.clock = e.c.state.HoldUntil.Time
	e.tick()
	for _, ns := range []string{"immich", "immich-memories", "aaa"} {
		if e.holdOf(ns) != "" {
			t.Errorf("%s still carries the expired Hold", ns)
		}
	}
}

// alert.deadline, rehearsal.trigger: a namespace released because the Hold
// passed its end counts as a deadline release, and a Rehearsal with one
// records a result other than plain "released".
func TestExpiryReleaseIsADeadlineRelease(t *testing.T) {
	e := newEnv(t, rehearsalCluster()...)
	e.start()
	e.createTrigger("")
	e.tick()
	e.c.state.Budget = 0
	e.clock = e.c.state.HoldUntil.Time
	e.tick()
	var late []string
	for ns, st := range e.c.state.Namespaces {
		if st.Deadline {
			late = append(late, ns)
			if got := testutil.ToFloat64(e.c.metrics.deadlineRelease.WithLabelValues(ns)); got != float64(e.clock.Unix()) {
				t.Errorf("%s deadline metric = %v", ns, got)
			}
		}
	}
	if len(late) == 0 {
		t.Fatal("no release at the Hold's end counted as a deadline release")
	}
	for range 3 {
		e.operator(true)
		e.advance(10 * time.Second)
	}
	r := e.c.state.Rehearsal
	if e.c.state.Phase != phaseIdle || r == nil || r.EndedAt.IsZero() {
		t.Fatalf("Rehearsal did not end: %+v", e.c.state)
	}
	if r.Result == resultReleased || !strings.Contains(r.Result, "deadline") {
		t.Fatalf("result = %q, want one naming the deadline releases", r.Result)
	}
}
