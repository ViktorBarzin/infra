package main

import (
	"path/filepath"
	"testing"
	"time"
)

func TestRestartAutoDue(t *testing.T) {
	marker := rsAutoMarker{
		HeldAt:  time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC),
		BootIDs: map[string]string{"k8s-master": "m1", "k8s-node1": "n1"},
	}
	cases := []struct {
		name   string
		nodes  []rsNodeBoot
		due    bool
		reason string
	}{
		{"every node booted again and Ready",
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", true}}, true, ""},
		{"a node with the same boot id has not restarted",
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n1", true}}, false, "k8s-node1 has not booted since the hold"},
		{"a booted node that is not Ready yet",
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", false}}, false, "k8s-node1 is not Ready"},
		{"a node missing from the cluster",
			[]rsNodeBoot{{"k8s-master", "m2", true}}, false, "k8s-node1 is not in the cluster"},
		{"a node added after the hold does not count",
			[]rsNodeBoot{{"k8s-master", "m2", true}, {"k8s-node1", "n2", true}, {"dell-worker", "d1", false}}, true, ""},
	}
	for _, c := range cases {
		due, reason := rsAutoDue(marker, c.nodes)
		if due != c.due || reason != c.reason {
			t.Errorf("%s: got (%v, %q), want (%v, %q)", c.name, due, reason, c.due, c.reason)
		}
	}
	if due, reason := rsAutoDue(rsAutoMarker{}, nil); due || reason == "" {
		t.Errorf("empty marker: got (%v, %q), want not due with a reason", due, reason)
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

func TestRestartAutoMarkerFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state", "restart-auto-release.json")
	if _, ok, err := rsReadAutoMarker(path); ok || err != nil {
		t.Fatalf("no file: got ok=%v err=%v, want not ok and no error", ok, err)
	}
	m := rsAutoMarker{HeldAt: time.Date(2026, 12, 26, 1, 0, 0, 0, time.UTC), BootIDs: map[string]string{"k8s-master": "m1"}}
	if err := rsWriteAutoMarker(path, m); err != nil {
		t.Fatal(err)
	}
	got, ok, err := rsReadAutoMarker(path)
	if !ok || err != nil || !got.HeldAt.Equal(m.HeldAt) || got.BootIDs["k8s-master"] != "m1" {
		t.Fatalf("round trip: got %+v ok=%v err=%v", got, ok, err)
	}
	if err := rsRemoveAutoMarker(path); err != nil {
		t.Fatal(err)
	}
	if _, ok, _ := rsReadAutoMarker(path); ok {
		t.Fatal("marker still there after remove")
	}
	if err := rsRemoveAutoMarker(path); err != nil {
		t.Fatalf("removing a missing marker: %v", err)
	}
}
