package main

import (
	"bytes"
	"context"
	"errors"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
)

// abort.undo, both branches: the shop failed at copy-db, so it is undone,
// as are vaultwarden and learn, which never started; Authentik had moved,
// so it runs end's steps. Reverse start order.
func TestMaintenanceAbort_AbortUndo_BothBranches(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	env := w.env(&out)
	w.fail = func(call string) error {
		if strings.Contains(call, "apply Pod tatkovagradina/mt-job-copy-db") {
			return errors.New("admission denied")
		}
		return nil
	}
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "step copy-db (tatkovagradina/tatkovagradina)") {
		t.Fatalf("start err = %v", err)
	}
	w.fail = nil
	w.log, w.all = nil, nil
	out.Reset()
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatalf("abort: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		// the shop: undone, before copy-db, its job Secret gone too
		"delete secrets tatkovagradina/mt-db-tatkovagradina",
		"delete secrets tatkovagradina/tatkovagradina-db-creds-twin",
		"delete secrets tatkovagradina/tatkovagradina-bucket-twin",
		"scale tatkovagradina/tatkovagradina 2",
		// Authentik: end's per-app steps
		"scale authentik/goauthentik-server-twin 0",
		`RENAME TO "authentik_prewindow_`,
		"delete deployments authentik/goauthentik-server-twin",
		"scale authentik/goauthentik-server 2",
		"scale authentik/goauthentik-worker 1", // island.authentik-no-worker
		// then end's window-wide steps
		"delete pods island/island-postgres",
		"marker clear",
		"node systemctl start "+mtTetherTimer,
		"node systemctl poweroff",
		"ha switch.turn_off",
	)
	for _, never := range []string{"tatkovagradina_restore", "mt-job-restore-db-tatkovagradina", "mt-job-rclone", "scale tatkovagradina/tatkovagradina-twin", "scale cloudflared/cloudflared", "scale vaultwarden/", "scale learn/"} {
		wfNone(t, w.log, never)
	}
	if !strings.HasSuffix(out.String(), "Maintenance window aborted. The Precision is off.\n") {
		t.Fatalf("output:\n%s", out.String())
	}
}

// abort.undo: an app Sablier parks gets its sablier.enable label back and
// stays at its recorded 0 replicas.
func TestMaintenanceAbort_AbortUndo_RestoresSablier(t *testing.T) {
	w := newWfWorld(t)
	env := w.env(&bytes.Buffer{})
	w.fail = func(call string) error {
		if call == "scale learn/learn 0" {
			return errors.New("apiserver: timeout")
		}
		return nil
	}
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "step scale-down (learn/learn)") {
		t.Fatalf("start err = %v", err)
	}
	if d, _ := wfGet[appsv1.Deployment](w, "learn", "deployments", "learn"); d.Labels["sablier.enable"] != "false" {
		t.Fatalf("start left Sablier on: %v", d.Labels)
	}
	w.fail = nil
	w.log, w.all = nil, nil
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatalf("abort: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "scale learn/learn 0", `patch deployments learn/learn {"metadata":{"labels":{"sablier.enable":"true"}}}`, "marker clear")
	d, _ := wfGet[appsv1.Deployment](w, "learn", "deployments", "learn")
	if d.Labels["sablier.enable"] != "true" || *d.Spec.Replicas != 0 {
		t.Fatalf("learn after abort: labels %v replicas %d", d.Labels, *d.Spec.Replicas)
	}
}

// abort.undo past copy-db runs end; a copy that never finished is never
// mirrored back over Sofia.
func TestMaintenanceAbort_AbortUndo_PartialCopyNotRestored(t *testing.T) {
	w := newWfWorld(t)
	env := w.env(&bytes.Buffer{})
	w.fail = func(call string) error {
		if strings.Contains(call, "apply Pod tatkovagradina/mt-job-rclone-sofia") {
			return errors.New("boom")
		}
		return nil
	}
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "step copy-buckets") {
		t.Fatalf("start err = %v", err)
	}
	w.fail = nil
	w.log, w.all = nil, nil
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatalf("abort: %v\n%s", err, wfDump(w.log))
	}
	// The database copy finished, so end restores it; the buckets did not.
	wfAssertOrder(t, w.log, `CREATE DATABASE "tatkovagradina_restore"`, "RENAME TO", "scale tatkovagradina/tatkovagradina 2", "marker clear")
	wfNone(t, w.log, "mt-job-rclone-island")
}

func TestMaintenanceAbort_AbortUndo_NoWindow(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := mtAbort(context.Background(), w.env(&out)); err != nil {
		t.Fatal(err)
	}
	if out.String() != "No maintenance window is open.\n" || len(w.log) != 0 {
		t.Fatalf("out %q log %v", out.String(), w.log)
	}
}

// abort.undo: a KV marker with no Vault record has nothing to undo; abort
// clears it.
func TestMaintenanceAbort_AbortUndo_MarkerWithoutRecord(t *testing.T) {
	w := newWfWorld(t)
	w.markerState = mtMarkerState{KVActive: true}
	env := w.env(&bytes.Buffer{})
	if err := mtEnd(context.Background(), env); err == nil || !strings.Contains(err.Error(), "abort` clears the marker") {
		t.Fatalf("end err = %v", err)
	}
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	if strings.Join(w.log, ",") != "marker clear kv" {
		t.Fatalf("log %v", w.log)
	}
}

// abort.undo with a pending tail: abort finishes it as end does.
func TestMaintenanceAbort_AbortUndo_FinishesPendingTail(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if call == "node systemctl poweroff" {
			return &mtNodeUnreachable{errors.New("ssh: connect to host 192.168.8.20 port 22: Connection timed out")}
		}
		return nil
	}
	if err := mtEnd(context.Background(), env); err == nil || !strings.Contains(err.Error(), "step precision-off (window)") {
		t.Fatalf("err = %v", err)
	}
	if w.plug != "on" || w.closing == nil {
		t.Fatalf("plug %s closing %v", w.plug, w.closing)
	}
	w.fail = nil
	w.log = nil
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	wfAssertOrder(t, w.log, "node systemctl poweroff", "ha switch.turn_off switch.precision", "closing clear")
	wfNone(t, w.log, "node systemctl start")
}
