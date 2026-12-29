package main

import (
	"bytes"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func rsRehearseCluster(t *testing.T) *fakeRsCluster {
	f := newFakeRsCluster(t)
	f.ns("p-salsa", "")
	f.app("immich", "2-user-facing", 2)
	f.app("echo", "3-nice-to-have", 1)
	return f
}

// fakeRsController plays the Cold-start controller on the fake clock: it
// takes the trigger on the first tick, releases on the third and records
// result on the fourth, then deletes the trigger.
type fakeRsController struct {
	f      *fakeRsCluster
	result string
	ticks  int
	asked  string // the trigger's namespaces key when taken
}

func (c *fakeRsController) tick() {
	c.ticks++
	f := c.f
	trigger := rsControllerNamespace + "/configmaps/" + rsTriggerConfigMap
	rehearsal := func(ended string) string {
		b, _ := json.Marshal(rsColdRehearsal{Namespaces: []string{"echo"}, RequestedAt: rsT0.Format(time.RFC3339), EndedAt: ended, Result: map[bool]string{true: c.result}[ended != ""]})
		return string(b)
	}
	switch c.ticks {
	case 1:
		var cm struct{ Data map[string]string }
		_ = json.Unmarshal(f.objects[trigger], &cm)
		c.asked = cm.Data["namespaces"]
		f.coldState(map[string]string{"phase": "holding", "kind": "rehearsal", "budget": "1",
			"namespaces": `{"echo":{"group":"3-nice-to-have","releasedAt":"","readyAt":""}}`, "rehearsal": rehearsal("")})
	case 3:
		f.coldState(map[string]string{"phase": "releasing", "kind": "rehearsal", "budget": "2",
			"namespaces": `{"echo":{"group":"3-nice-to-have","releasedAt":"2026-12-23T22:00:30Z","readyAt":"2026-12-23T22:00:40Z"}}`, "rehearsal": rehearsal("")})
	case 4:
		f.coldState(map[string]string{"phase": "idle", "kind": "rehearsal", "budget": "2",
			"namespaces": `{"echo":{"group":"3-nice-to-have","releasedAt":"2026-12-23T22:00:30Z","readyAt":"2026-12-23T22:00:40Z"}}`, "rehearsal": rehearsal("2026-12-23T22:00:40Z")})
		delete(f.objects, trigger)
	}
}

func rsRunRehearse(t *testing.T, f *fakeRsCluster, names ...string) (string, error) {
	t.Helper()
	var out bytes.Buffer
	err := rsRehearseVerb(f.env(&out), names)
	return out.String(), err
}

// US4-2, cli.rehearse, rehearsal.trigger: rehearse --namespace echo
// creates the trigger with key namespaces=echo, prints each change of the
// state and ends with the controller's result.
func TestRestartRehearse_createsTheTriggerAndFollowsToTheEnd(t *testing.T) {
	f := rsRehearseCluster(t)
	c := &fakeRsController{f: f, result: "released"}
	f.onSleep = c.tick
	out, err := rsRunRehearse(t, f, "echo", "echo")
	if err != nil {
		t.Fatalf("rehearse: %v\n%s", err, out)
	}
	if strings.Join(f.writes, "|") != "create rehearsal echo" || c.asked != "echo" {
		t.Fatalf("writes %v, the controller read namespaces=%q", f.writes, c.asked)
	}
	for _, want := range []string{
		"Rehearsal of 1 namespace: echo.",
		"Created ConfigMap cold-start-controller/rehearsal at 2026-12-23T22:00:00Z.",
		"10s: holding, released 0/1, Ready 0/1, budget 1",
		"30s: releasing, released 1/1, Ready 1/1, budget 2",
		"Rehearsal ended at 2026-12-23T22:00:40Z: released.",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output has no %q:\n%s", want, out)
		}
	}
	// One line per change: the second holding read prints nothing.
	if n := strings.Count(out, "holding,"); n != 1 {
		t.Errorf("%d holding lines:\n%s", n, out)
	}
}

// US4-1, rehearsal.trigger: a full Rehearsal creates the trigger with no
// namespaces key, which means every target.
func TestRestartRehearse_fullHasNoNamespacesKey(t *testing.T) {
	f := rsRehearseCluster(t)
	c := &fakeRsController{f: f, result: "released"}
	f.onSleep = c.tick
	out, err := rsRunRehearse(t, f)
	if err != nil {
		t.Fatalf("rehearse: %v\n%s", err, out)
	}
	if strings.Join(f.writes, "|") != "create rehearsal " || c.asked != "" {
		t.Fatalf("writes %q, namespaces %q", f.writes, c.asked)
	}
	if !strings.Contains(out, "Rehearsal of every namespace in groups 2 and 3, 2 namespaces now.") {
		t.Fatalf("output:\n%s", out)
	}
	if got := rsCreateRehearsalArgv(nil); strings.Join(got, " ") != "create configmap rehearsal -n cold-start-controller -o json" {
		t.Fatalf("argv %q", got)
	}
	if got := rsCreateRehearsalArgv([]string{"echo", "url"}); got[len(got)-1] != "--from-literal=namespaces=echo,url" {
		t.Fatalf("argv %q", got)
	}
}

// US4-3, rehearsal.window: the controller refuses during a maintenance
// window; rehearse prints the recorded reason and exits non-zero.
func TestRestartRehearse_refusedResultFails(t *testing.T) {
	f := rsRehearseCluster(t)
	c := &fakeRsController{f: f, result: "refused: a maintenance window is open"}
	f.onSleep = c.tick
	out, err := rsRunRehearse(t, f, "echo")
	if err == nil || !strings.Contains(err.Error(), "refused: a maintenance window is open") {
		t.Fatalf("err %v\n%s", err, out)
	}
	if !strings.Contains(out, "Rehearsal ended at 2026-12-23T22:00:40Z: refused: a maintenance window is open.") {
		t.Fatalf("output:\n%s", out)
	}
}

// cli.rehearse: a namespace the controller never holds, a missing one, a
// not Ready controller or a trigger that already exists refuses before
// any write.
func TestRestartRehearse_refusesBeforeAnyWrite(t *testing.T) {
	f := rsRehearseCluster(t)
	f.app("orphan", "", 1)
	out, err := rsRunRehearse(t, f, "vault", "p-salsa", "nope", "orphan", "echo")
	if err == nil {
		t.Fatalf("no error:\n%s", out)
	}
	for _, want := range []string{
		"Rehearsal refused (4):",
		"namespace vault is in group 1-critical, which is never held",
		"namespace p-salsa is a Cloud namespace",
		"namespace nope does not exist",
		"namespace orphan: no restart-group label",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output has no %q:\n%s", want, out)
		}
	}

	f = rsRehearseCluster(t)
	c := f.w(rsDeployment, rsControllerNamespace, rsControllerDeployment)
	c.ready, c.stuckReady = 0, true
	f.configMap(rsControllerNamespace, rsTriggerConfigMap, map[string]string{"namespaces": "immich"})
	out, err = rsRunRehearse(t, f, "echo")
	if err == nil {
		t.Fatalf("no error:\n%s", out)
	}
	for _, want := range []string{
		"the Cold-start controller is not Ready: deploy/cold-start-controller in cold-start-controller: 0/1 Ready",
		"ConfigMap cold-start-controller/rehearsal exists: a Rehearsal is already asked for",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("output has no %q:\n%s", want, out)
		}
	}
	if len(f.writes) != 0 || len(f.claims) != 0 {
		t.Fatalf("a refused rehearse wrote %v and claimed %v", f.writes, f.claims)
	}
}

// cli.rehearse: while the controller holds or releases, a Cold start's or
// a Rehearsal's, rehearse refuses before the claim and any write.
func TestRestartRehearse_refusesUnlessTheControllerIsIdle(t *testing.T) {
	for _, kind := range []string{"cold-start", "rehearsal"} {
		f := rsRehearseCluster(t)
		f.coldState(map[string]string{"phase": "releasing", "kind": kind})
		out, err := rsRunRehearse(t, f, "echo")
		if err == nil || !strings.Contains(out, "the Cold-start controller is releasing") {
			t.Errorf("%s: err %v\n%s", kind, err, out)
		}
		if len(f.writes) != 0 || len(f.claims) != 0 {
			t.Errorf("%s: wrote %v, claimed %v", kind, f.writes, f.claims)
		}
	}
}

// cli.rehearse: the state's record of an earlier Rehearsal is not this
// one, and a trigger deleted with no result recorded ends the run with an
// error after two reads.
func TestRestartRehearse_triggerGoneWithNoResult(t *testing.T) {
	f := rsRehearseCluster(t)
	old, _ := json.Marshal(rsColdRehearsal{Namespaces: []string{"echo"}, RequestedAt: "2026-12-22T10:00:00Z", EndedAt: "2026-12-22T10:20:00Z", Result: "released"})
	f.coldState(map[string]string{"phase": "idle", "rehearsal": string(old)})
	f.onSleep = func() { f.configMap(rsControllerNamespace, rsTriggerConfigMap, nil) }
	out, err := rsRunRehearse(t, f, "echo")
	if err == nil || !strings.Contains(err.Error(), "is gone and cold-start-state records no end for this Rehearsal") {
		t.Fatalf("err %v\n%s", err, out)
	}
	if strings.Contains(out, "Rehearsal ended") {
		t.Fatalf("took the earlier Rehearsal as this one:\n%s", out)
	}
}

// cli.rehearse: a controller that never takes the trigger gets one hint
// after 2 min, and rehearse gives up after 2 h.
func TestRestartRehearse_untakenTriggerHintsThenTimesOut(t *testing.T) {
	f := rsRehearseCluster(t)
	out, err := rsRunRehearse(t, f, "echo")
	if err == nil || !strings.Contains(err.Error(), "no end recorded after 2h0m0s") {
		t.Fatalf("err %v\n%s", err, out)
	}
	if n := strings.Count(out, "the controller has not taken the trigger yet"); n != 1 {
		t.Fatalf("%d hints:\n%s", n, out)
	}
	if !strings.Contains(out, "2m0s: the controller has not taken the trigger yet") {
		t.Fatalf("output:\n%s", out)
	}
}
