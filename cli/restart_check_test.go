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
		"1-critical: 7 namespaces, 7 workloads",
		"2-user-facing: 2 namespaces, 7 workloads",
		"immich 4, mailserver 3",
		"3-nice-to-have: 2 namespaces, 4 workloads",
		"echo 1, forgejo 3",
		"Operator: deploy/go-kube-downscaler in kube-downscaler: 1/1 Ready",
		"No problems: hold may run.",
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

// group.legacy-values: until every namespace is relabelled, the four-group
// values read as the group each became, so check passes mid-migration.
func TestRestartGroup_legacyValuesRead(t *testing.T) {
	for v, want := range map[string]rsGroup{
		"2-must-have": rsUserFacing, "3-user-facing": rsUserFacing, "4-nice-to-have": rsNiceToHave,
		"1-critical": rsCritical, "2-user-facing": rsUserFacing, "3-nice-to-have": rsNiceToHave,
	} {
		if got, ok := rsParseGroup(v); !ok || got != want {
			t.Errorf("rsParseGroup(%q) = %v, %v; want %v", v, got, ok, want)
		}
	}
	if _, ok := rsParseGroup("5-whatever"); ok {
		t.Error("an unknown value parsed")
	}
}
