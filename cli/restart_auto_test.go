package main

import (
	"errors"
	"testing"
	"time"
)

func TestRestartAutoDue(t *testing.T) {
	held := time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC)
	marker := rsAutoMarker{
		HeldAt:  held,
		Until:   held.Add(6 * time.Hour),
		BootIDs: map[string]string{"k8s-master": "m1", "k8s-node1": "n1"},
	}
	now := held.Add(time.Hour)
	back := now.Add(-5 * time.Minute)
	longAgo := now.Add(-rsAutoGrace)
	cases := []struct {
		name      string
		restarted time.Time
		nodes     []rsNodeBoot
		due       bool
		reason    string
	}{
		{"every node booted again and Ready", back,
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", true}}, true, ""},
		{"a node with the same boot id has not restarted", back,
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n1", true}}, false, "k8s-node1 has not booted since the hold"},
		{"a booted node that is not Ready yet", back,
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", false}}, false, "k8s-node1 is not Ready"},
		{"a node missing from the cluster", back,
			[]rsNodeBoot{{"k8s-master", "m2", true}}, false, "k8s-node1 is not in the cluster"},
		{"a node added after the hold does not count", back,
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", true}, {"dell-worker", "d1", false}}, true, ""},
		{"a node still down when the grace has passed is left behind", longAgo,
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n1", false}}, true, "k8s-node1 has not booted since the hold"},
		{"no grace before the first node is back", time.Time{},
			[]rsNodeBoot{{"k8s-master", "m1", true}, {"k8s-node1", "n1", true}}, false, "k8s-master has not booted since the hold"},
	}
	for _, c := range cases {
		m := marker
		m.RestartedAt = c.restarted
		due, reason := rsAutoDue(m, c.nodes, now)
		if due != c.due || reason != c.reason {
			t.Errorf("%s: got (%v, %q), want (%v, %q)", c.name, due, reason, c.due, c.reason)
		}
	}
	if due, reason := rsAutoDue(rsAutoMarker{}, nil, now); due || reason == "" {
		t.Errorf("empty marker: got (%v, %q), want not due with a reason", due, reason)
	}
}

// hold.auto: a hold run again after the restart, to move the end time,
// keeps the boot IDs from before the restart. A stale marker is replaced.
func TestRestartAutoNextMarker(t *testing.T) {
	held := time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC)
	old := rsAutoMarker{HeldAt: held, Until: held.Add(6 * time.Hour), BootIDs: map[string]string{"k8s-master": "before", "k8s-node1": "n1"}}
	after := []rsNodeBoot{{"k8s-master", "after", true}}
	midway := []rsNodeBoot{{"k8s-master", "after", true}, {"k8s-node1", "n1", false}}

	again := rsNextMarker(old, true, midway, held.Add(time.Hour), held.Add(9*time.Hour))
	if again.BootIDs["k8s-master"] != "before" || !again.Until.Equal(held.Add(9*time.Hour)) || !again.HeldAt.Equal(held) {
		t.Errorf("live marker mid-restart: got %+v, want the old boot ids and held_at with the new end time", again)
	}
	fresh := rsNextMarker(old, true, after, held.Add(7*time.Hour), held.Add(13*time.Hour))
	if fresh.BootIDs["k8s-master"] != "after" || !fresh.HeldAt.Equal(held.Add(7*time.Hour)) {
		t.Errorf("stale marker: got %+v, want a new marker with today's boot ids", fresh)
	}
	// Left by a restart that is over: every node booted again (a release that
	// kept failing), or a v0.79.0 marker with no end time. Keeping its boot
	// ids would release the new hold within a minute, before the shutdown.
	two := rsAutoMarker{HeldAt: held, Until: held.Add(6 * time.Hour), BootIDs: map[string]string{"k8s-master": "m1", "k8s-node1": "n1"}}
	bothBack := []rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", true}}
	if m := rsNextMarker(two, true, bothBack, held.Add(time.Hour), held.Add(7*time.Hour)); m.BootIDs["k8s-node1"] != "n2" {
		t.Errorf("marker of a finished restart: got %+v, want today's boot ids", m)
	}
	legacy := rsAutoMarker{HeldAt: held, BootIDs: map[string]string{"k8s-master": "before"}}
	if m := rsNextMarker(legacy, true, after, held.Add(time.Hour), held.Add(7*time.Hour)); m.BootIDs["k8s-master"] != "after" || m.Until.IsZero() {
		t.Errorf("v0.79.0 marker: got %+v, want today's boot ids and an end time", m)
	}
}

func TestRestartAutoNodes(t *testing.T) {
	raw := []byte(`{"items":[
	  {"metadata":{"name":"k8s-node1"},"status":{"nodeInfo":{"bootID":"a"},"conditions":[{"type":"Ready","status":"True"}]}},
	  {"metadata":{"name":"k8s-node2"},"status":{"nodeInfo":{"bootID":"b"},"conditions":[{"type":"Ready","status":"Unknown"}]}},
	  {"metadata":{"name":"dell-worker"},"spec":{"taints":[{"key":"node-role.viktorbarzin.me/opportunistic","value":"true","effect":"NoSchedule"}]},
	   "status":{"nodeInfo":{"bootID":"c"},"conditions":[{"type":"Ready","status":"True"}]}}]}`)
	got, err := rsParseNodeBoots(raw)
	if err != nil {
		t.Fatal(err)
	}
	want := []rsNodeBoot{{"k8s-node1", "a", true}, {"k8s-node2", "b", false}}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Errorf("got %+v, want %+v (the opportunistic node left out)", got, want)
	}
}

// A hand-run release and the timer's release must not run at once: the
// second one gets errRsBusy, which `auto` treats as "wait" (release.auto).
func TestRestartLock(t *testing.T) {
	t.Setenv("HOMELAB_RESTART_MARKER", t.TempDir()+"/state/restart-auto-release.json")
	unlock, err := rsLock()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := rsLock(); !errors.Is(err, errRsBusy) {
		t.Fatalf("second lock: got %v, want errRsBusy", err)
	}
	unlock()
	again, err := rsLock()
	if err != nil {
		t.Fatalf("lock after unlock: %v", err)
	}
	again()
}
