package main

import (
	"bytes"
	"context"
	"strings"
	"testing"
)

// purge.explicit: purge refuses while a window is open.
func TestMaintenancePurge_PurgeExplicit_RefusesWhileOpen(t *testing.T) {
	for _, st := range []mtMarkerState{{VaultActive: true}, {KVActive: true}} {
		w := newWfWorld(t)
		w.markerState = st
		err := mtPurge(context.Background(), w.env(&bytes.Buffer{}))
		if err == nil || !strings.Contains(err.Error(), "a maintenance window is open") {
			t.Fatalf("%+v: err = %v", st, err)
		}
		if len(w.log) != 0 {
			t.Fatalf("wrote:\n%s", wfDump(w.log))
		}
	}
}

// purge.explicit: with no window, purge drops every database named the way
// prewindowName names them, builds no Twin, and deletes the island data.
func TestMaintenancePurge_PurgeExplicit_ByPatternWithoutTwins(t *testing.T) {
	w := newWfWorld(t)
	w.plug, w.nodeUp = "on", true
	w.prewindow = []string{"tatkovagradina_prewindow_20261221t093000", "gone_app_prewindow_20261228t101500_2", "notes_prewindow_draft"}
	var out bytes.Buffer
	if err := mtPurge(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("purge: %v\n%s", err, wfDump(w.all))
	}
	wfAssertOrder(t, w.log,
		`DROP DATABASE "gone_app_prewindow_20261228t101500_2"`,
		`DROP DATABASE "tatkovagradina_prewindow_20261221t093000"`,
		"node rm -rf /var/lib/state/island",
	)
	wfNone(t, w.log, "notes_prewindow_draft")
	wfNone(t, w.all, "twins")
	wfNone(t, w.all, "preflight")
	if !strings.Contains(out.String(), "Deleted /var/lib/state/island on dell-worker.") {
		t.Fatalf("output:\n%s", out.String())
	}
}

// purge.explicit: end leaves the Precision off. purge still drops the
// _prewindow databases, says the island data stays until the next start,
// and succeeds.
func TestMaintenancePurge_PurgeExplicit_PrecisionOff(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	w.log, w.all = nil, nil
	var out bytes.Buffer
	env.Out = &out
	if err := mtPurge(context.Background(), env); err != nil {
		t.Fatalf("purge: %v\n%s", err, wfDump(w.all))
	}
	wfAssertOrder(t, w.log, `DROP DATABASE "tatkovagradina_prewindow_20261221t093000"`, "node rm -rf /var/lib/state/island")
	if w.databases["sofia/tatkovagradina_prewindow_20261221t093000"] {
		t.Fatal("the prewindow database is still there")
	}
	for _, want := range []string{"Dropped database tatkovagradina_prewindow_20261221t093000.", "the Precision is unreachable", "/var/lib/state/island stays on dell-worker. The next `homelab maintenance start` wipes it."} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("output lacks %q:\n%s", want, out.String())
		}
	}
}

// purge.explicit: end leaves the island data in place.
func TestMaintenancePurge_PurgeExplicit_EndKeepsIslandData(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	wfNone(t, w.log, "rm -rf /var/lib/state/island")
	wfNone(t, w.log, "prewindow_20261221\"; DROP")
	if w.stamp != "2026-12-21T09:30:00Z" {
		t.Fatalf("stamp %q", w.stamp)
	}
}
