package main

import (
	"bytes"
	"context"
	"errors"
	"slices"
	"strings"
	"testing"
	"time"
)

// rsWaveCluster is a small cluster with every group: group 1 from
// newFakeRsCluster, a Cloud namespace, and apps in groups 2 to 4.
func rsWaveCluster(t *testing.T) *fakeRsCluster {
	f := newFakeRsCluster(t)
	f.ns("p-salsa", "")
	f.deploy("p-salsa", "web", 1)
	f.app("mailserver", "2-user-facing", 2)
	f.sts("mailserver", "dovecot", 1)
	f.cron("mailserver", "backup", false)
	f.app("vaultwarden", "2-user-facing", 1)
	f.app("immich", "2-user-facing", 3)
	f.app("echo", "3-nice-to-have", 1)
	f.app("forgejo", "3-nice-to-have", 2)
	f.app("uptime-kuma", "3-nice-to-have", 1)
	return f
}

func rsRunHold(t *testing.T, f *fakeRsCluster, o rsHoldOpts) (string, error) {
	t.Helper()
	if o.For == 0 {
		o.For = rsDefaultFor
	}
	var out bytes.Buffer
	_, err := rsHold(context.Background(), f.env(&out), o)
	return out.String(), err
}

// US2-1, hold.annotate, hold.wait: every namespace in groups 2 to 4 gets
// "until <now + 6 h>", never group 1 or a Cloud namespace, and hold waits
// until each Deployment and StatefulSet is at 0 and each CronJob suspended.
func TestRestartHold_annotatesGroups2to4AndWaitsForZero(t *testing.T) {
	f := rsWaveCluster(t)
	out, err := rsRunHold(t, f, rsHoldOpts{})
	if err != nil {
		t.Fatalf("hold: %v\n%s", err, out)
	}
	want := []string{"echo", "forgejo", "immich", "mailserver", "uptime-kuma", "vaultwarden"}
	if got := rsSortedCopy(f.writesOf("hold")); strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("held %v, want %v", got, want)
	}
	for _, w := range f.writes {
		if !strings.HasSuffix(w, " until 2026-12-24T04:00:00Z") {
			t.Fatalf("write %q is not a hold until now + 6 h", w)
		}
	}
	for _, ns := range want {
		for _, w := range f.workloads {
			if w.ns != ns {
				continue
			}
			if w.kind == rsCronJob && !w.suspended || w.kind != rsCronJob && w.replicas != 0 {
				t.Errorf("%s %s/%s not stopped after hold", w.kind, w.ns, w.name)
			}
		}
	}
	if f.w(rsDeployment, "traefik", "traefik").replicas != 3 || f.w(rsDeployment, "p-salsa", "web").replicas != 1 {
		t.Fatal("hold touched group 1 or a Cloud namespace")
	}
	if !strings.Contains(out, "Held after 30 s") {
		t.Fatalf("hold output:\n%s", out)
	}
}

// US2-2: a workload already at 0 stays at 0 and gets no record, so a
// release leaves it at 0. The CLI writes only namespace annotations; the
// operator skips the workload, and hold's wait counts it as stopped.
func TestRestartHold_workloadAtZeroStaysAtZeroWithNoRecord(t *testing.T) {
	f := rsWaveCluster(t)
	parked := f.deploy("echo", "parked", 0)
	parked.current, parked.ready = 0, 0
	out, err := rsRunHold(t, f, rsHoldOpts{Namespaces: []string{"echo"}})
	if err != nil {
		t.Fatalf("hold: %v\n%s", err, out)
	}
	if _, ok := parked.annotations[rsRecordKey]; ok || parked.replicas != 0 {
		t.Fatalf("parked workload: replicas %d annotations %v", parked.replicas, parked.annotations)
	}
	if !strings.Contains(out, "1 already at 0 or suspended") {
		t.Fatalf("hold does not count the parked workload:\n%s", out)
	}
	for _, w := range f.writes {
		if !strings.HasPrefix(w, "hold ") {
			t.Fatalf("hold wrote something other than a namespace hold: %q", w)
		}
	}

	var rel bytes.Buffer
	if err := rsRelease(context.Background(), f.env(&rel), rsReleaseOpts{Namespaces: []string{"echo"}}); err != nil {
		t.Fatalf("release: %v\n%s", err, rel.String())
	}
	if parked.replicas != 0 || f.w(rsDeployment, "echo", "echo-0").replicas != 1 {
		t.Fatalf("after release: parked %d, echo-0 %d", parked.replicas, f.w(rsDeployment, "echo", "echo-0").replicas)
	}
}

// US2-3, hold.annotate: --for 2h ends the hold 2 h from now.
func TestRestartHold_forSetsTheEnd(t *testing.T) {
	f := rsWaveCluster(t)
	if _, err := rsRunHold(t, f, rsHoldOpts{For: 2 * time.Hour, Namespaces: []string{"echo"}}); err != nil {
		t.Fatal(err)
	}
	if len(f.writes) != 1 || f.writes[0] != "hold echo until 2026-12-24T00:00:00Z" {
		t.Fatalf("writes %v", f.writes)
	}
}

// hold.annotate: --for must be between 1 min and 24 h.
func TestRestartHold_forBounds(t *testing.T) {
	for _, tc := range []struct {
		arg string
		ok  bool
	}{{"1m", true}, {"24h", true}, {"90m", true}, {"59s", false}, {"25h", false}, {"soon", false}} {
		_, err := rsParseArgs("hold", []string{"--for", tc.arg})
		if (err == nil) != tc.ok {
			t.Errorf("--for %s: err %v, want ok %v", tc.arg, err, tc.ok)
		}
	}
	a, err := rsParseArgs("hold", nil)
	if err != nil || a.For != 6*time.Hour {
		t.Fatalf("default --for %v err %v", a.For, err)
	}
}

// US2-4: a second hold moves the end time to now plus --for and changes
// nothing else.
func TestRestartHold_rerunMovesTheEndOnly(t *testing.T) {
	f := rsWaveCluster(t)
	if _, err := rsRunHold(t, f, rsHoldOpts{}); err != nil {
		t.Fatal(err)
	}
	first := append([]string(nil), f.writes...)
	f.advance(time.Hour)
	f.writes = nil
	out, err := rsRunHold(t, f, rsHoldOpts{})
	if err != nil {
		t.Fatalf("second hold: %v\n%s", err, out)
	}
	if len(f.writes) != len(first) {
		t.Fatalf("second hold wrote %v, first %v", f.writes, first)
	}
	for _, w := range f.writes {
		if !strings.HasPrefix(w, "hold ") || !strings.HasSuffix(w, " until 2026-12-24T05:00:30Z") {
			t.Fatalf("second hold write %q", w)
		}
	}
	if !strings.Contains(out, "0 to stop, 12 already held") {
		t.Fatalf("second hold output:\n%s", out)
	}
}

// US2-5, hold.wait: a workload not at 0 after 5 min is named and hold
// exits non-zero.
func TestRestartHold_timeoutNamesTheWorkload(t *testing.T) {
	f := rsWaveCluster(t)
	f.w(rsDeployment, "forgejo", "forgejo-1").stuckStop = true
	start := f.now
	out, err := rsRunHold(t, f, rsHoldOpts{})
	if err == nil {
		t.Fatalf("hold exited zero with a workload not at 0:\n%s", out)
	}
	if !strings.Contains(err.Error(), "1 workload(s) not stopped after 5m0s") {
		t.Fatalf("err = %v", err)
	}
	if !strings.Contains(out, "Deployment forgejo/forgejo-1") {
		t.Fatalf("hold does not name the workload:\n%s", out)
	}
	if waited := f.now.Sub(start); waited < 5*time.Minute || waited > 5*time.Minute+rsPollEvery {
		t.Fatalf("hold waited %s", waited)
	}
}

// check.labels, check.operator, US2-8, hold.operator-down: a full hold
// refuses, and writes nothing, while a namespace has no group, and so does
// a hold of a namespace with no hold while the operator is not Ready.
func TestRestartHold_refusesWhatCheckFails(t *testing.T) {
	f := rsWaveCluster(t)
	f.app("newapp", "", 1)
	out, err := rsRunHold(t, f, rsHoldOpts{})
	if err == nil || !strings.Contains(out, "namespace newapp: no restart-group label") {
		t.Fatalf("hold with an unlabeled namespace: err %v\n%s", err, out)
	}
	if len(f.writes) != 0 {
		t.Fatalf("a refused hold wrote %v", f.writes)
	}

	g := rsWaveCluster(t)
	g.w(rsDeployment, "kube-downscaler", "go-kube-downscaler").ready = 0
	g.w(rsDeployment, "kube-downscaler", "go-kube-downscaler").stuckReady = true
	out, err = rsRunHold(t, g, rsHoldOpts{Namespaces: []string{"echo"}})
	if err == nil || !strings.Contains(out, "the operator is not Ready") || len(g.writes) != 0 {
		t.Fatalf("hold with the operator down: err %v writes %v\n%s", err, g.writes, out)
	}
}

// US1-5, US2-6, hold.window, check.window: hold refuses while a
// maintenance window is open, with or without --namespace. Each Twin is a
// Deployment labelled island-twin=true in its app's namespace, and the
// operator would scale it to 0 with the rest. check names it as well.
func TestRestartHold_refusesDuringAMaintenanceWindow(t *testing.T) {
	const want = "a maintenance window is open: 1 Deployment carries island-twin=true, vaultwarden/vaultwarden-twin first."
	twin := func() *fakeRsCluster {
		f := rsWaveCluster(t)
		f.deploy("vaultwarden", "vaultwarden-twin", 1).labels = map[string]string{mtTwinLabel: "true"}
		return f
	}
	for _, names := range [][]string{nil, {"echo"}} {
		f := twin()
		out, err := rsRunHold(t, f, rsHoldOpts{Namespaces: names})
		if err == nil || !strings.Contains(out, want) || len(f.writes) != 0 {
			t.Errorf("hold %v: err %v writes %v\n%s", names, err, f.writes, out)
		}
	}
	rep, err := rsRunCheck(context.Background(), twin())
	if err != nil {
		t.Fatal(err)
	}
	if !slices.ContainsFunc(rep.Problems, func(p string) bool { return strings.HasPrefix(p, want) }) {
		t.Fatalf("check problems %v", rep.Problems)
	}
}

// US2-7, hold.operator-down: after a boot, with the operator not Ready and
// the old end time passed, hold moves the end time of the held namespaces
// at once, without waiting, so the operator keeps them at 0 when it comes
// up. A namespace with no hold is named and left alone, and hold still
// moves the others and exits non-zero without errRsRefused, so the
// auto-release marker moves too.
func TestRestartHold_operatorDownMovesTheEndOfHeldNamespacesOnly(t *testing.T) {
	f := rsWaveCluster(t)
	if out, err := rsRunHold(t, f, rsHoldOpts{}); err != nil {
		t.Fatalf("first hold: %v\n%s", err, out)
	}
	held := rsSortedCopy(f.writesOf("hold"))
	op := f.w(rsDeployment, "kube-downscaler", "go-kube-downscaler")
	f.operator, op.ready, op.stuckReady = false, 0, true
	f.advance(7 * time.Hour)
	f.writes = nil

	start := f.now
	out, err := rsRunHold(t, f, rsHoldOpts{For: 2 * time.Hour})
	if err != nil {
		t.Fatalf("hold with the operator down: %v\n%s", err, out)
	}
	if f.now != start {
		t.Fatalf("hold waited %s with the operator down", f.now.Sub(start))
	}
	until := "until " + start.Add(2*time.Hour).Format(time.RFC3339)
	if got := rsSortedCopy(f.writesOf("hold")); strings.Join(got, ",") != strings.Join(held, ",") {
		t.Fatalf("moved %v, want the held %v", got, held)
	}
	for _, w := range f.writes {
		if !strings.HasSuffix(w, " "+until) {
			t.Fatalf("write %q does not end at %s", w, until)
		}
	}
	if !strings.Contains(out, "does not wait") {
		t.Fatalf("hold does not say it skips the wait:\n%s", out)
	}

	f.operator, op.ready, op.stuckReady = true, 1, false
	f.advance(time.Minute)
	if f.w(rsDeployment, "echo", "echo-0").replicas != 0 {
		t.Fatal("the operator restored a held namespace after the end time moved")
	}

	f.operator, op.ready, op.stuckReady = false, 0, true
	f.app("newapp", "3-nice-to-have", 1)
	f.writes = nil
	out, err = rsRunHold(t, f, rsHoldOpts{For: 2 * time.Hour})
	if err == nil || errors.Is(err, errRsRefused) {
		t.Fatalf("hold with an unheld namespace: err %v, want a non-refused error\n%s", err, out)
	}
	if got := f.writesOf("hold"); slices.Contains(got, "newapp") || len(got) != len(held) {
		t.Fatalf("hold wrote %v, want only the held %v", got, held)
	}
	if !strings.Contains(out, "newapp") {
		t.Fatalf("hold does not name the unheld namespace:\n%s", out)
	}
}
