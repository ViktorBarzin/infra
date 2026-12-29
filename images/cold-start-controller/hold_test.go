package main

import (
	"strings"
	"testing"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	k8stesting "k8s.io/client-go/testing"
)

func nopLog(string, ...any) {}

// hold.apply: the namespace annotation goes on before any workload in it
// is scaled, and each record is in GoKubeDownscaler 1.4.4's format: the
// replica count for Deployments and StatefulSets, the previous suspend flag
// ("false") for CronJobs.
func TestHoldAnnotatesFirstThenScalesWithRecords(t *testing.T) {
	e := newEnv(t,
		namespace("forgejo", groupNiceToHave),
		deploy("forgejo", "web", 3, 3),
		statefulset("forgejo", "db", nil, 1),
		cronjob("forgejo", "backup", nil),
		cronjob("forgejo", "paused", ptr(true)),
	)
	until := t0.Add(90 * time.Minute)
	if err := applyHold(e.ctx, e.kube, []string{"forgejo"}, until, nopLog); err != nil {
		t.Fatal(err)
	}

	var order []string
	for _, a := range e.kube.Actions() {
		if p, ok := a.(k8stesting.PatchAction); ok {
			order = append(order, a.GetResource().Resource+"/"+p.GetName())
		}
	}
	if len(order) != 4 || order[0] != "namespaces/forgejo" {
		t.Fatalf("patch order = %v, want the namespace first and three workload patches", order)
	}
	if got := e.holdOf("forgejo"); got != "until 2026-12-29T11:30:00Z" {
		t.Errorf("hold = %q", got)
	}
	if d := e.deployment("forgejo", "web"); *d.Spec.Replicas != 0 || d.Annotations[annOriginalReplicas] != "3" {
		t.Errorf("deployment: replicas %d record %q", *d.Spec.Replicas, d.Annotations[annOriginalReplicas])
	}
	s, _ := e.kube.AppsV1().StatefulSets("forgejo").Get(e.ctx, "db", metav1.GetOptions{})
	if *s.Spec.Replicas != 0 || s.Annotations[annOriginalReplicas] != "1" {
		t.Errorf("statefulset with default replicas: replicas %d record %q", *s.Spec.Replicas, s.Annotations[annOriginalReplicas])
	}
	cj, _ := e.kube.BatchV1().CronJobs("forgejo").Get(e.ctx, "backup", metav1.GetOptions{})
	if !*cj.Spec.Suspend || cj.Annotations[annOriginalReplicas] != "false" {
		t.Errorf("cronjob: suspend %v record %q", *cj.Spec.Suspend, cj.Annotations[annOriginalReplicas])
	}
	paused, _ := e.kube.BatchV1().CronJobs("forgejo").Get(e.ctx, "paused", metav1.GetOptions{})
	if _, rec := paused.Annotations[annOriginalReplicas]; rec {
		t.Error("an already suspended CronJob got a record")
	}
}

// US1.5, hold.apply: a Deployment already at 0 with no record (a
// Sablier-parked app) stays at 0 with no record, so the Release leaves it
// parked.
func TestSablierParkedAppStaysParked_US1_5(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0), []runtime.Object{
		namespace("whoami", groupNiceToHave), deploy("whoami", "whoami", 0, 0),
	})...)
	e.start()
	e.createTrigger("whoami")
	e.tick()
	d := e.deployment("whoami", "whoami")
	if _, rec := d.Annotations[annOriginalReplicas]; rec || *d.Spec.Replicas != 0 {
		t.Fatalf("parked app touched: replicas %d annotations %v", *d.Spec.Replicas, d.Annotations)
	}
	for range 3 {
		e.operator(true)
		e.advance(10 * time.Second)
	}
	if !e.released("whoami") {
		t.Fatal("not released")
	}
	if d := e.deployment("whoami", "whoami"); *d.Spec.Replicas != 0 {
		t.Fatalf("parked app woke up: replicas %d", *d.Spec.Replicas)
	}
}

// hold.targets, hold.cloud: only namespaces labelled 2-user-facing or
// 3-nice-to-have are held; critical, unlabelled, Cloud and unknown-label
// namespaces never.
func TestHoldTargetsOnlyGroups2And3(t *testing.T) {
	e := newEnv(t, joinObjs(coldStartCluster(t0.Add(-time.Minute)), []runtime.Object{
		namespace("odd", "4-whatever"),
		// A Cloud namespace carries 3-nice-to-have (infra#374): the
		// operator excludes ^p-, so nothing would ever restore it.
		namespace("p-salsa", groupNiceToHave), deploy("p-salsa", "web", 1, 1),
	})...)
	e.vms.vms = youngVMs(time.Minute)
	e.start()
	e.tick()
	for _, ns := range []string{"vault", "authentik", "kube-system", "p-guest", "p-salsa", "odd", ctrlNS} {
		if e.holdOf(ns) != "" {
			t.Errorf("%s held", ns)
		}
	}
	if d := e.deployment("p-salsa", "web"); *d.Spec.Replicas != 1 || d.Annotations[annOriginalReplicas] != "" {
		t.Errorf("Cloud workload scaled: replicas %d annotations %v", *d.Spec.Replicas, d.Annotations)
	}
	if e.holdOf("echo") == "" || e.holdOf("immich") == "" {
		t.Error("a group 2 or 3 namespace is not held")
	}
}

// US3.1, hold.expiry: the Hold's end is 90 min after the Cold start in the
// form GoKubeDownscaler 1.4.4 parses ("until" and an RFC 3339 time), so the
// operator restores every held namespace by itself with the controller
// stopped.
func TestHoldEndsByItselfAfter90Min_US3_1(t *testing.T) {
	coldStart := time.Date(2026, 12, 29, 12, 0, 0, 0, time.UTC)
	v := holdValue(coldStart.Add(holdDuration))
	// parseDirectionalTimeSpan, internal/pkg/values/timespan.go in
	// GoKubeDownscaler v1.4.4: the lowercased value picks the mode, the
	// rest of the original value is the time.
	trimmed := strings.TrimSpace(v)
	if !strings.HasPrefix(strings.ToLower(trimmed), "until") {
		t.Fatalf("%q is not an until span", v)
	}
	rest := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(trimmed[len("until"):]), "-"))
	end, err := time.Parse(time.RFC3339, rest)
	if err != nil {
		t.Fatalf("operator cannot parse %q: %v", v, err)
	}
	if !end.Equal(coldStart.Add(90 * time.Minute)) {
		t.Fatalf("end = %v, want Cold start + 90 min", end)
	}
	if v != "until 2026-12-29T13:30:00Z" {
		t.Fatalf("value = %q", v)
	}
}

// hold.expiry: a Hold whose namespace annotation keeps failing never gets
// a HoldAt. Once its end passes, the controller stops trying, scales
// nothing more, and goes to the Release, which clears what it did set.
func TestHoldThatNeverCompletesEndsAtExpiry(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), []runtime.Object{
		namespace("authentik", groupCritical), deploy("authentik", "server", 1, 0),
	}, heldApps("a-uf", groupUserFacing, "c-nth", groupNiceToHave))...)
	e.kube.PrependReactor("patch", "namespaces", func(a k8stesting.Action) (bool, runtime.Object, error) {
		p := a.(k8stesting.PatchAction)
		if p.GetName() == "c-nth" && strings.Contains(string(p.GetPatch()), "until") {
			return true, nil, errTest("etcdserver: request timed out")
		}
		return false, nil, nil
	})
	e.coldStart()
	if e.c.state.Phase != phaseHolding || !e.c.state.HoldAt.IsZero() {
		t.Fatalf("setup: phase %s holdAt %v", e.c.state.Phase, e.c.state.HoldAt)
	}
	e.clock = e.c.state.HoldUntil.Time
	e.operator(false) // the operator restores a-uf once its Hold expires
	before := len(e.kube.Actions())
	e.tick()
	e.advance(10 * time.Second)
	for _, a := range e.kube.Actions()[before:] {
		if p, ok := a.(k8stesting.PatchAction); ok && a.GetResource().Resource != "namespaces" {
			t.Errorf("patched %s %s/%s after the Hold's end", a.GetResource().Resource, a.GetNamespace(), p.GetName())
		}
	}
	if e.c.state.HoldAt.IsZero() || e.c.state.Phase == phaseHolding {
		t.Fatalf("still holding past the Hold's end: phase %s holdAt %v", e.c.state.Phase, e.c.state.HoldAt)
	}
	if !e.released("a-uf") || !e.released("c-nth") || e.holdOf("a-uf") != "" {
		t.Fatal("the expired Hold was not cleared")
	}
}
