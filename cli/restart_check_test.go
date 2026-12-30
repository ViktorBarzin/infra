package main

import (
	"bytes"
	"context"
	"strings"
	"testing"
	"time"
)

func rsCheckOutput(t *testing.T, f *fakeRsCluster) (rsCheckReport, string) {
	t.Helper()
	rep, err := rsRunCheck(context.Background(), f)
	if err != nil {
		t.Fatalf("check: %v", err)
	}
	var out bytes.Buffer
	if err := rsRenderCheck(&out, rep); err != nil {
		t.Fatal(err)
	}
	return rep, out.String()
}

// US1-1, check.read-only: check prints each group with its namespaces and
// workload count, and changes nothing.
func TestRestartCheck_listsGroupsAndChangesNothing(t *testing.T) {
	f := newFakeRsCluster(t)
	f.app("mailserver", "2-user-facing", 2)
	f.cron("mailserver", "backup", false)
	f.app("immich", "2-user-facing", 4)
	f.app("echo", "3-nice-to-have", 1)
	f.app("forgejo", "3-nice-to-have", 3)

	rep, out := rsCheckOutput(t, f)
	if len(rep.Problems) != 0 {
		t.Fatalf("problems on a clean cluster: %v\n%s", rep.Problems, out)
	}
	for _, want := range []string{
		"1-critical: 8 namespaces, 8 workloads",
		"2-user-facing: 2 namespaces, 7 workloads",
		"immich 4, mailserver 3",
		"3-nice-to-have: 2 namespaces, 4 workloads",
		"echo 1, forgejo 3",
		"Operator: deploy/go-kube-downscaler in kube-downscaler: 1/1 Ready",
		"Controller: deploy/cold-start-controller in cold-start-controller: 1/1 Ready",
		"No problems: the controller can hold and release every app after a Cold start.",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("check output has no %q:\n%s", want, out)
		}
	}
	if len(f.writes) != 0 {
		t.Fatalf("check wrote: %v", f.writes)
	}
}

// US1-2, check.labels: a namespace with no label, or a value that is not
// one of the four groups, is named and fails the check.
func TestRestartCheck_unlabeledAndUnknownValueFail(t *testing.T) {
	f := newFakeRsCluster(t)
	f.app("forgejo", "", 1)
	f.app("echo", "5-whatever", 1)
	f.app("immich", "2-user-facing", 1)

	rep, out := rsCheckOutput(t, f)
	if len(rep.Problems) != 2 {
		t.Fatalf("want 2 problems, got %v\n%s", rep.Problems, out)
	}
	for _, want := range []string{
		"namespace forgejo: no restart-group label",
		`namespace echo: restart-group "5-whatever" is not one of 1-critical, 2-user-facing, 3-nice-to-have`,
		"Problems (2):",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("check output has no %q:\n%s", want, out)
		}
	}
	if err := restartCheckExit(rep); err == nil {
		t.Fatal("check exits zero with unlabeled namespaces")
	}
}

// US1-3, group.implicit: kube-system, kube-public, kube-node-lease,
// default and p-* count as group 1 with no label and do not fail check.
// An implicit namespace with an unknown value still fails.
func TestRestartCheck_implicitNamespacesCountAsGroup1(t *testing.T) {
	f := newFakeRsCluster(t)
	for _, ns := range []string{"kube-public", "kube-node-lease", "default", "p-salsa"} {
		f.ns(ns, "")
	}
	f.deploy("p-salsa", "web", 1)

	rep, out := rsCheckOutput(t, f)
	if len(rep.Problems) != 0 {
		t.Fatalf("implicit namespaces failed check: %v\n%s", rep.Problems, out)
	}
	for _, ns := range []string{"kube-system", "kube-public", "kube-node-lease", "default", "p-salsa"} {
		n, ok := rep.State.find(ns)
		if !ok || n.Group != rsCritical || !n.Implicit {
			t.Errorf("%s: group %v implicit %v, want 1-critical implicit", ns, n.Group, n.Implicit)
		}
		if !strings.Contains(out, ns+"*") {
			t.Errorf("check does not mark %s as implicit:\n%s", ns, out)
		}
	}

	f.ns("default", "bogus")
	rep, _ = rsCheckOutput(t, f)
	if len(rep.Problems) != 1 || !strings.Contains(rep.Problems[0], "namespace default") {
		t.Fatalf("default with an unknown value: problems %v", rep.Problems)
	}
}

// US1-4, check.operator: a missing or not Ready operator fails check.
func TestRestartCheck_operatorMissingOrNotReadyFails(t *testing.T) {
	f := newFakeRsCluster(t)
	op := f.w(rsDeployment, "kube-downscaler", "go-kube-downscaler")
	op.ready = 0
	op.stuckReady = true
	rep, out := rsCheckOutput(t, f)
	if len(rep.Problems) != 1 || !strings.Contains(out, "the operator is not Ready: deploy/go-kube-downscaler in kube-downscaler: 0/1 Ready") {
		t.Fatalf("not Ready operator: problems %v\n%s", rep.Problems, out)
	}
	if restartCheckExit(rep) == nil {
		t.Fatal("check exits zero with the operator not Ready")
	}

	delete(f.workloads, "Deployment/kube-downscaler/go-kube-downscaler")
	rep, out = rsCheckOutput(t, f)
	if len(rep.Problems) != 1 || !strings.Contains(out, "deploy/go-kube-downscaler in kube-downscaler does not exist") {
		t.Fatalf("missing operator: problems %v\n%s", rep.Problems, out)
	}
}

// US5-1, status.show: status prints each held namespace with its end
// time, and each group's Ready and total workload counts.
func TestRestartStatus_heldNamespacesAndGroupCounts(t *testing.T) {
	f := newFakeRsCluster(t)
	f.app("mailserver", "2-user-facing", 2)
	f.app("echo", "3-nice-to-have", 1)
	f.app("forgejo", "3-nice-to-have", 3)
	f.hold("echo", rsT0.Add(6*time.Hour))
	f.hold("forgejo", rsT0.Add(-2*time.Minute))
	f.advance(30 * time.Second) // the operator holds echo; forgejo's hold has ended
	f.w(rsDeployment, "mailserver", "mailserver-1").ready = 0
	f.w(rsDeployment, "mailserver", "mailserver-1").stuckReady = true

	var out bytes.Buffer
	if err := rsStatus(context.Background(), f, f.now, &out); err != nil {
		t.Fatal(err)
	}
	s := out.String()
	for _, want := range []string{
		"Held namespaces (2):",
		"echo",
		"until 2026-12-24T04:00:00Z (in 5h59m)",
		"forgejo",
		"until 2026-12-23T21:58:00Z (ended 2m30s ago; the operator restores it)",
		"1-critical",
		"2-user-facing",
		"1/2",
		"3-nice-to-have",
		"3/4",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("status has no %q:\n%s", want, s)
		}
	}
	if len(f.writes) != 0 {
		t.Fatalf("status wrote: %v", f.writes)
	}

	g := newFakeRsCluster(t)
	out.Reset()
	if err := rsStatus(context.Background(), g, g.now, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "Nothing is held.") {
		t.Fatalf("status with no hold:\n%s", out.String())
	}
}

// check.controller, check.window: a missing or not Ready Cold-start
// controller, and an open maintenance window, each fail check.
func TestRestartCheck_controllerAndWindowFail(t *testing.T) {
	f := newFakeRsCluster(t)
	c := f.w(rsDeployment, rsControllerNamespace, rsControllerDeployment)
	c.ready, c.stuckReady = 0, true
	rep, out := rsCheckOutput(t, f)
	if len(rep.Problems) != 1 || !strings.Contains(out, "the Cold-start controller is not Ready: deploy/cold-start-controller in cold-start-controller: 0/1 Ready") {
		t.Fatalf("not Ready controller: problems %v\n%s", rep.Problems, out)
	}

	delete(f.workloads, "Deployment/"+rsControllerNamespace+"/"+rsControllerDeployment)
	f.app("immich", "2-user-facing", 1)
	f.deploy("immich", "immich-twin", 1).labels = map[string]string{mtTwinLabel: "true"}
	rep, out = rsCheckOutput(t, f)
	for _, want := range []string{
		"deploy/cold-start-controller in cold-start-controller does not exist",
		"a maintenance window is open: 1 Deployment carries island-twin=true, immich/immich-twin first",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("check output has no %q:\n%s", want, out)
		}
	}
	if len(rep.Problems) != 2 || restartCheckExit(rep) == nil {
		t.Fatalf("problems %v", rep.Problems)
	}
}

// US5-1, status.state: status prints the controller's phase, the Cold
// start time, the budget, each group's released and Ready counts and the
// next release units, before the held namespaces.
func TestRestartStatus_controllerState(t *testing.T) {
	f := newFakeRsCluster(t)
	f.app("immich", "2-user-facing", 1)
	f.app("echo", "3-nice-to-have", 1)
	f.hold("echo", rsT0.Add(80*time.Minute))
	f.coldState(map[string]string{
		"phase":            "releasing",
		"kind":             "cold-start",
		"coldStartKey":     "2026-12-23T21:50:00Z",
		"coldStartAt":      "2026-12-23T21:50:00Z",
		"holdAt":           "2026-12-23T21:50:40Z",
		"holdUntil":        "2026-12-23T23:20:00Z",
		"infraReadyAt":     "2026-12-23T21:58:00Z",
		"releaseStartedAt": "2026-12-23T21:58:00Z",
		"budget":           "4",
		"namespaces": `{"immich":{"group":"2-user-facing","releasedAt":"2026-12-23T21:58:10Z","readyAt":"2026-12-23T21:59:30Z","deadline":false},` +
			`"tv":{"group":"2-user-facing","releasedAt":"2026-12-23T21:58:10Z","readyAt":"","deadline":true},` +
			`"vault":{"group":"1-critical","releasedAt":"2026-12-23T21:20:00Z","readyAt":"","deadline":false},` +
			`"echo":{"group":"3-nice-to-have","releasedAt":"","readyAt":"","deadline":false}}`,
		"queue":     `[["echo"],["a","b"],["c"],["d"],["e"],["f"],["g"]]`,
		"updatedAt": "2026-12-23T21:59:50Z",
	})
	var out bytes.Buffer
	if err := rsStatus(context.Background(), f, f.now, &out); err != nil {
		t.Fatal(err)
	}
	s := rsSquash(out.String())
	for _, want := range []string{
		"Cold-start controller: releasing",
		"Cold start: 2026-12-23T21:50:00Z (10m0s ago)",
		"Hold ends: 2026-12-23T23:20:00Z (in 1h20m)",
		"Budget: 4 namespaces starting at once",
		// tv was released 1m50s ago and is not Ready; immich is Ready, and
		// vault, released 40 min ago and not Ready, is past the 30 min.
		"In flight: 1 released, not Ready, under 30 min",
		"GROUP NAMESPACES RELEASED READY ON DEADLINE",
		"2-user-facing 2 2 1 1",
		"3-nice-to-have 1 0 0 0",
		"Next: echo, a+b, c, d, e and 2 more units",
		"Held namespaces (1):",
		"echo 3-nice-to-have until 2026-12-23T23:20:00Z (in 1h20m)",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("status has no %q:\n%s", want, s)
		}
	}
	if strings.Index(s, "Cold-start controller") > strings.Index(s, "Held namespaces") {
		t.Errorf("the controller's state is not first:\n%s", s)
	}

	// Idle: the times are the last run's, and a Hold end still ahead gets
	// no countdown, since nothing is held.
	f.coldState(map[string]string{"phase": "idle", "kind": "rehearsal", "coldStartAt": "2026-12-23T21:50:00Z",
		"holdUntil": "2026-12-23T23:20:00Z",
		"rehearsal": `{"namespaces":["echo"],"requestedAt":"2026-12-23T21:50:00Z","endedAt":"2026-12-23T21:55:00Z","result":"released"}`})
	out.Reset()
	if err := rsStatus(context.Background(), f, f.now, &out); err != nil {
		t.Fatal(err)
	}
	s = rsSquash(out.String())
	for _, want := range []string{"Last Rehearsal: 2026-12-23T21:50:00Z (10m0s ago)", "Hold ends: 2026-12-23T23:20:00Z", "Rehearsal request: echo, asked"} {
		if !strings.Contains(s, want) {
			t.Errorf("idle status has no %q:\n%s", want, s)
		}
	}
	if strings.Contains(s, "Hold ends: 2026-12-23T23:20:00Z (in") {
		t.Errorf("idle status counts down to the Hold's end:\n%s", s)
	}
	f.coldState(map[string]string{"phase": "idle", "kind": "cold-start", "coldStartAt": "2026-12-23T21:50:00Z"})
	out.Reset()
	if err := rsStatus(context.Background(), f, f.now, &out); err != nil {
		t.Fatal(err)
	}
	if s = rsSquash(out.String()); !strings.Contains(s, "Last Cold start: 2026-12-23T21:50:00Z (10m0s ago)") {
		t.Errorf("idle status after a Cold start:\n%s", s)
	}

	f.coldState(map[string]string{"phase": "idle", "queue": "not json"})
	out.Reset()
	if err := rsStatus(context.Background(), f, f.now, &out); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"Cold-start controller: idle", "Cold start: none recorded", "WARNING: key queue does not parse"} {
		if !strings.Contains(rsSquash(out.String()), want) {
			t.Errorf("status has no %q:\n%s", want, out.String())
		}
	}

	f.coldState(nil)
	out.Reset()
	if err := rsStatus(context.Background(), f, f.now, &out); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out.String(), "Cold-start controller: no state yet; ConfigMap cold-start-controller/cold-start-state does not exist.") {
		t.Fatalf("status with no state:\n%s", out.String())
	}
	if len(f.writes) != 0 {
		t.Fatalf("status wrote: %v", f.writes)
	}
}

// rsSquash folds each run of spaces and newlines into one space, so a
// test reads tabwriter output without counting columns.
func rsSquash(s string) string { return strings.Join(strings.Fields(s), " ") }
