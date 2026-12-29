package main

import (
	"errors"
	"reflect"
	"strings"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
	k8stesting "k8s.io/client-go/testing"
)

func rehearsalCluster(extra ...runtime.Object) []runtime.Object {
	return joinObjs(baseObjects(t0.Add(-30*24*time.Hour)),
		heldApps("immich", groupUserFacing, "echo", groupNiceToHave, "forgejo", groupNiceToHave), extra)
}

// US4.1, rehearsal.trigger: the trigger with no namespaces holds and
// releases every target as for a Cold start, with every VM left running,
// then deletes the trigger and records the result and timings.
func TestRehearsalHoldsAndReleasesEverything_US4_1(t *testing.T) {
	e := newEnv(t, rehearsalCluster()...)
	e.start()
	e.createTrigger("")
	e.tick()
	if e.c.state.Kind != kindRehearsal || !strings.HasPrefix(e.c.state.ColdStartKey, "rehearsal-") {
		t.Fatalf("state = %+v", e.c.state)
	}
	if d := e.deployment("forgejo", "app"); *d.Spec.Replicas != 0 {
		t.Fatal("forgejo not held")
	}
	if !e.triggerExists() {
		t.Fatal("trigger deleted before the Rehearsal ended")
	}
	for range 10 {
		e.operator(true)
		e.advance(10 * time.Second)
	}
	if e.triggerExists() {
		t.Fatal("trigger left after the Rehearsal")
	}
	r := e.c.state.Rehearsal
	if r == nil || r.Result != resultReleased || r.EndedAt.IsZero() || !reflect.DeepEqual(r.Namespaces, []string{"echo", "forgejo", "immich"}) {
		t.Fatalf("rehearsal record = %+v", r)
	}
	for _, ns := range []string{"immich", "echo", "forgejo"} {
		if e.c.state.Namespaces[ns].ReadyAt.IsZero() {
			t.Errorf("%s has no Ready time", ns)
		}
		if d := e.deployment(ns, "app"); *d.Spec.Replicas != 1 {
			t.Errorf("%s not back to its count", ns)
		}
	}
	if e.c.state.Phase != phaseIdle || !strings.Contains(e.stateData()["rehearsal"], `"result":"released"`) {
		t.Fatalf("saved state = %v", e.stateData())
	}
	// The Rehearsal does not start again.
	e.advance(10 * time.Second)
	if e.holdOf("echo") != "" {
		t.Fatal("a second Rehearsal ran")
	}
}

// US4.2: `rehearse --namespace echo` holds and releases echo only.
func TestRehearsalOfOneNamespace_US4_2(t *testing.T) {
	e := newEnv(t, joinObjs(rehearsalCluster(), []runtime.Object{
		namespace("authentik", groupCritical), deploy("authentik", "server", 1, 0),
	})...)
	e.start()
	e.createTrigger("echo")
	e.tick()
	if e.holdOf("echo") == "" {
		t.Fatal("echo not held")
	}
	if e.holdOf("immich") != "" || e.holdOf("forgejo") != "" {
		t.Fatal("held more than echo")
	}
	if len(e.c.state.Namespaces) != 1 {
		t.Fatalf("targets = %v", e.c.state.Namespaces)
	}
}

// US4.3, rehearsal.window: a maintenance window is open (a Deployment
// labelled island-twin=true): refused, trigger deleted, reason recorded.
func TestRehearsalRefusedDuringMaintenanceWindow_US4_3(t *testing.T) {
	twin := deploy("vaultwarden", "vaultwarden-twin", 1, 1)
	twin.Labels = map[string]string{labelIslandTwin: "true"}
	e := newEnv(t, rehearsalCluster(namespace("vaultwarden", groupUserFacing), twin)...)
	e.start()
	e.createTrigger("echo")
	e.tick()
	if e.holdOf("echo") != "" {
		t.Fatal("held during a maintenance window")
	}
	if e.triggerExists() {
		t.Fatal("trigger not deleted")
	}
	r := e.c.state.Rehearsal
	if r == nil || !strings.HasPrefix(r.Result, "refused: a maintenance window is open") || !strings.Contains(r.Result, "vaultwarden/vaultwarden-twin") {
		t.Fatalf("record = %+v", r)
	}
	if !strings.Contains(e.stateData()["rehearsal"], "refused") {
		t.Fatal("refusal not saved")
	}
}

// rehearsal.trigger: a critical namespace is never held, so asking for one
// is refused.
func TestRehearsalRefusesCriticalNamespace(t *testing.T) {
	e := newEnv(t, rehearsalCluster()...)
	e.start()
	e.createTrigger("echo,vault")
	e.tick()
	if e.holdOf("echo") != "" || e.holdOf("vault") != "" || e.triggerExists() {
		t.Fatal("refusal did not hold back or delete the trigger")
	}
	if r := e.c.state.Rehearsal; r == nil || !strings.Contains(r.Result, "vault") {
		t.Fatalf("record = %+v", r)
	}
}

func TestParseNamespaces(t *testing.T) {
	got := parseNamespaces(" echo\nimmich, echo ,,\r\nforgejo ")
	if !reflect.DeepEqual(got, []string{"echo", "forgejo", "immich"}) {
		t.Fatalf("got %v", got)
	}
	if parseNamespaces("  \n") != nil {
		t.Fatal("blank is not every target")
	}
}

// A Cold start during a Rehearsal supersedes it: the trigger goes, so no
// Rehearsal runs after the Cold start's Release.
func TestColdStartSupersedesRehearsal(t *testing.T) {
	e := newEnv(t, joinObjs(rehearsalCluster(), []runtime.Object{
		namespace("authentik", groupCritical), deploy("authentik", "server", 1, 0),
	})...)
	e.start()
	e.createTrigger("echo")
	e.tick()
	// The host restarts 5 min into the Rehearsal: a new controller, VMs up
	// a minute, a fresh API server.
	e.clock = e.clock.Add(5 * time.Minute)
	e.kube.Tracker().Update(podGVR, apiPod(e.clock.Add(-time.Minute)), apiServerNamespace)
	e.vms.vms = youngVMs(time.Minute)
	e.restart()
	e.tick()
	if e.c.state.Kind != kindColdStart || e.holdOf("immich") == "" {
		t.Fatalf("no Cold start Hold: %+v", e.c.state)
	}
	if e.triggerExists() || e.c.state.Rehearsal == nil || !strings.Contains(e.c.state.Rehearsal.Result, "superseded") {
		t.Fatalf("rehearsal not ended: %+v", e.c.state.Rehearsal)
	}
}

// A trigger delete that fails at the end of a Rehearsal leaves the trigger
// behind. The controller must not start a second Rehearsal from it; it
// deletes it again on the next tick.
func TestRehearsalTriggerDeleteFailureDoesNotRunAgain(t *testing.T) {
	e := newEnv(t, rehearsalCluster()...)
	e.start()
	e.createTrigger("echo")
	e.tick()
	failed := false
	e.kube.PrependReactor("delete", "configmaps", func(a k8stesting.Action) (bool, runtime.Object, error) {
		if a.(k8stesting.DeleteAction).GetName() == cmRehearsal && !failed {
			failed = true
			return true, nil, errors.New("etcdserver: request timed out")
		}
		return false, nil, nil
	})
	for range 10 {
		e.operator(true)
		e.advance(10 * time.Second)
		if e.c.state.Rehearsal != nil && !e.c.state.Rehearsal.EndedAt.IsZero() {
			break
		}
	}
	if !failed || !e.triggerExists() || e.c.state.Phase != phaseIdle || e.c.state.Rehearsal.Result != resultReleased {
		t.Fatalf("setup: failed=%v trigger=%v state=%+v", failed, e.triggerExists(), e.c.state)
	}
	e.advance(10 * time.Second)
	if e.holdOf("echo") != "" || e.c.state.Phase != phaseIdle {
		t.Fatal("a second Rehearsal ran from the leftover trigger")
	}
	if e.triggerExists() {
		t.Fatal("leftover trigger not deleted on retry")
	}
	// A new trigger after that still starts a Rehearsal.
	e.createTrigger("echo")
	e.tick()
	if r := e.c.state.Rehearsal; e.c.state.Phase == phaseIdle || r == nil || !r.EndedAt.IsZero() {
		t.Fatalf("a new trigger did not start a Rehearsal: state=%+v", e.c.state)
	}
}
