package main

import (
	"context"
	"errors"
	"strings"
	"testing"
	"time"
)

// end.order: connectors back first, then each app restored and swapped in
// reverse start order, then the island down, the marker cleared, the
// Tether resumed, the Precision off.
func TestMaintenanceEnd_EndOrder(t *testing.T) {
	w, env, out := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		"scale tatkovagradina/cloudflared 2", // tunnels in name order: com, sof
		"scale cloudflared/cloudflared 3",
		"delete pods island/island-connector-com",
		// learn, last to start: back at 0 replicas and to Sablier
		"scale learn/learn-twin 0",
		"delete deployments learn/learn-twin",
		"scale learn/learn 0",
		`patch deployments learn/learn {"metadata":{"labels":{"sablier.enable":"true"}}}`,
		// vaultwarden
		"scale vaultwarden/vaultwarden-twin 0",
		"exec vaultwarden/mt-recv-vaultwarden-data-encrypted: tar -C /data -xpf -",
		"delete deployments vaultwarden/vaultwarden-twin",
		"delete persistentvolumeclaims vaultwarden/vaultwarden-data-encrypted-twin",
		"scale vaultwarden/vaultwarden 1",
		`patch cronjobs vaultwarden/vaultwarden-export {"spec":{"suspend":false}}`,
		// the shop
		"scale tatkovagradina/tatkovagradina-twin 0",
		`CREATE DATABASE "tatkovagradina_restore" OWNER "tatkovagradina"`,
		"apply Secret tatkovagradina/mt-db-tatkovagradina",
		"apply Pod tatkovagradina/mt-job-restore-db-tatkovagradina",
		"delete secrets tatkovagradina/mt-db-tatkovagradina",
		`RENAME TO "tatkovagradina_prewindow_20261221t093000"`,
		"apply Pod tatkovagradina/mt-job-rclone-island",
		"delete deployments tatkovagradina/tatkovagradina-twin",
		"delete secrets tatkovagradina/tatkovagradina-db-creds-twin",
		"scale tatkovagradina/tatkovagradina 2",
		// Authentik, first to start, last back
		"scale authentik/goauthentik-server-twin 0",
		`RENAME TO "authentik_prewindow_20261221t093000"`,
		"delete deployments authentik/goauthentik-server-twin",
		"scale authentik/goauthentik-server 2",
		"scale authentik/goauthentik-worker 1", // island.authentik-no-worker
		// window-wide
		"delete pods island/island-postgres",
		"marker clear",
		"node systemctl start "+mtTetherTimer,
		"node systemctl poweroff",
		"ha switch.turn_off switch.precision",
	)
	wfNone(t, w.log, "node rm -rf") // purge.explicit: island data stays
	if !strings.HasSuffix(out.String(), "Maintenance window closed. The Precision is off.\n") {
		t.Fatalf("output:\n%s", out.String())
	}
	if w.comments["sofia/tatkovagradina"] != "homelab-maintenance restore 2026-12-21T09:30:00Z" {
		t.Fatalf("Sofia comment %q", w.comments["sofia/tatkovagradina"])
	}
	if !w.databases["sofia/tatkovagradina_prewindow_20261221t093000"] || w.databases["sofia/tatkovagradina_restore"] {
		t.Fatalf("databases %v", wfSortedKeys(w.databases))
	}
}

// end.order: island-proxy and island-redis go down with the other Island
// services, after the last Twin: the sibling listeners serve the Twins
// until each one is down. connectors-back removes only the connectors.
func TestMaintenanceEnd_EndOrder_ReverseTier_ProxyAndRedisInIslandDown(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		"delete secrets island/island-connector-sof",
		"scale learn/learn-twin 0",
		"scale vaultwarden/vaultwarden-twin 0",
		"scale tatkovagradina/tatkovagradina-twin 0",
		"scale authentik/goauthentik-server-twin 0",
		"delete pods island/island-postgres",
		"delete pods island/island-garage",
		"delete pods island/island-redis",
		"delete pods island/island-proxy",
		"delete configmaps island/island-proxy",
		"delete secrets island/island-redis",
		"delete secrets island/island-proxy-auth",
		"marker clear",
	)
	for _, name := range []string{"island-redis", "island-proxy"} {
		if i, j := wfIndex(w.log, 0, "delete pods island/"+name), wfIndex(w.log, 0, "delete deployments authentik/goauthentik-server-twin"); i < j {
			t.Fatalf("%s went down at %d, before the last Twin at %d", name, i, j)
		}
	}
}

// end.restore-parallel: the restore runs pg_restore with 4 jobs from the
// -Fc file, not in one transaction; counts compared before the swap,
// connections blocked before the renames.
func TestMaintenanceEnd_EndRestoreParallel(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	job, ok := wfGetApplied(w, "tatkovagradina/mt-job-restore-db-tatkovagradina")
	if !ok {
		t.Fatal("no restore job")
	}
	for _, want := range []string{"pg_restore -j 4 --exit-on-error -L /work/db.list", "-d 'tatkovagradina_restore' /work/db.dump", "pg_dump -Fc -h 192.168.8.20", "-f /work/db.dump", "set -eo pipefail"} {
		if !strings.Contains(job, want) {
			t.Errorf("restore script lacks %q:\n%s", want, job)
		}
	}
	if strings.Contains(job, "--single-transaction") {
		t.Errorf("end.restore-parallel: the restore still runs in one transaction:\n%s", job)
	}
	wfAssertOrder(t, w.all,
		"apply Pod tatkovagradina/mt-job-restore-db-tatkovagradina",
		"exec island/island-postgres: psql -X -h /tmp -U postgres -d tatkovagradina -v ON_ERROR_STOP=1 -tA <<< SELECT n.nspname",
		"exec dbaas/"+wfPrimary+": psql -X -U postgres -d tatkovagradina_restore -v ON_ERROR_STOP=1 -tA <<< SELECT n.nspname",
		`ALTER DATABASE "tatkovagradina" ALLOW_CONNECTIONS false;`,
	)
	swap := w.all[wfIndex(w.all, 0, `ALLOW_CONNECTIONS false`)]
	for _, seq := range [][]string{
		{`ALTER DATABASE "tatkovagradina" ALLOW_CONNECTIONS false`, `ALTER DATABASE "tatkovagradina_restore" ALLOW_CONNECTIONS false`, "pg_terminate_backend", "BEGIN;",
			`ALTER DATABASE "tatkovagradina" RENAME TO "tatkovagradina_prewindow_20261221t093000"`, `ALTER DATABASE "tatkovagradina_restore" RENAME TO "tatkovagradina"`,
			`ALTER DATABASE "tatkovagradina" ALLOW_CONNECTIONS true`, "COMMIT;"},
	} {
		at := 0
		for _, part := range seq {
			i := strings.Index(swap[at:], part)
			if i < 0 {
				t.Fatalf("swap SQL lacks %q after position %d:\n%s", part, at, swap)
			}
			at += i + len(part)
		}
	}
}

// end.failure-keeps-twin: a row-count mismatch drops the restore database,
// scales the twin back up, keeps the island and stops before the marker.
func TestMaintenanceEnd_EndFailureKeepsTwin_Counts(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.counts["sofia/tatkovagradina_restore"] = "public.items|4\ndrizzle.migrations|3\n"
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step restore-db (tatkovagradina/tatkovagradina)") || !strings.Contains(err.Error(), "row counts differ") ||
		!strings.Contains(err.Error(), "the twin serves tatkovagradina/tatkovagradina again") {
		t.Fatalf("err = %v", err)
	}
	wfAssertOrder(t, w.log,
		"scale tatkovagradina/tatkovagradina-twin 0",
		`CREATE DATABASE "tatkovagradina_restore"`,
		`DROP DATABASE IF EXISTS "tatkovagradina_restore" WITH (FORCE)`,
		"scale tatkovagradina/tatkovagradina-twin 1",
	)
	for _, never := range []string{"RENAME TO", "marker clear", "delete pods island/island-postgres", "node rm", "systemctl poweroff", "switch.turn_off", "delete deployments tatkovagradina/tatkovagradina-twin"} {
		wfNone(t, w.log, never)
	}
	if !w.markerState.VaultActive || !w.markerState.KVActive {
		t.Fatal("the marker was cleared")
	}
	// Fixed, end runs again and finishes; vaultwarden is not restored twice.
	delete(w.counts, "sofia/tatkovagradina_restore")
	w.log, w.all = nil, nil
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("second end: %v\n%s", err, wfDump(w.log))
	}
	wfNone(t, w.log, "mt-recv-vaultwarden")
	wfAssertOrder(t, w.log, `RENAME TO "tatkovagradina_prewindow_20261221t`, "marker clear", "ha switch.turn_off")
}

// end.failure-keeps-twin and end.volumes-mirrored: a failed SQLite check
// keeps the twin.
func TestMaintenanceEnd_EndFailureKeepsTwin_Volume(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if strings.Contains(call, "PRAGMA integrity_check") {
			return errors.New("exit status 1")
		}
		return nil
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step restore-pvc (vaultwarden/vaultwarden)") || !strings.Contains(err.Error(), "integrity check") {
		t.Fatalf("err = %v", err)
	}
	wfAssertOrder(t, w.log, "scale vaultwarden/vaultwarden-twin 0", "scale vaultwarden/vaultwarden-twin 1")
	wfNone(t, w.log, "scale vaultwarden/vaultwarden 1")
	wfNone(t, w.log, "marker clear")
}

// end.volumes-mirrored: the Sofia volume is emptied before the copy is
// extracted, the sums are compared and SQLite files are checked.
func TestMaintenanceEnd_EndVolumesMirrored(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	recv := "exec vaultwarden/mt-recv-vaultwarden-data-encrypted: "
	wfAssertOrder(t, w.all,
		"apply Pod vaultwarden/mt-send-vaultwarden-data-encrypted",
		"exec vaultwarden/mt-send-vaultwarden-data-encrypted: sh -c "+mtIntegrityScriptRO,
		recv+"sh -c "+mtClearScript,
		"exec vaultwarden/mt-send-vaultwarden-data-encrypted: tar -C /data -cf - .",
		recv+"tar -C /data -xpf -",
		"exec vaultwarden/mt-send-vaultwarden-data-encrypted: sh -c "+mtSumScript,
		recv+"sh -c "+mtSumScript,
		recv+"sh -c "+mtIntegrityScript,
		"delete pods vaultwarden/mt-send-vaultwarden-data-encrypted",
	)
	send, _ := wfGetApplied(w, "vaultwarden/mt-send-vaultwarden-data-encrypted")
	recvPod, _ := wfGetApplied(w, "vaultwarden/mt-recv-vaultwarden-data-encrypted")
	if !strings.Contains(send, "claimName: vaultwarden-data-encrypted-twin") || !strings.Contains(send, "kubernetes.io/hostname: dell-worker") {
		t.Errorf("the sender must read the copy on the Precision:\n%s", send)
	}
	if !strings.Contains(recvPod, "claimName: vaultwarden-data-encrypted\n") || strings.Contains(recvPod, "dell-worker") {
		t.Errorf("the receiver must write the Sofia volume in Sofia:\n%s", recvPod)
	}
	for _, script := range []string{mtIntegrityScript, mtIntegrityScriptRO} {
		if !strings.Contains(script, `head -c 16`) || !strings.Contains(script, "PRAGMA integrity_check") {
			t.Fatal("the check must read the 16-byte header and run integrity_check")
		}
	}
	if !strings.Contains(mtIntegrityScriptRO, "immutable=1") {
		t.Fatal("the read-only check must open WAL databases as immutable")
	}
}

// end.volumes-mirrored and end.failure-keeps-twin: a corrupt island copy
// stops the restore before the Sofia volume loses anything.
func TestMaintenanceEnd_EndVolumesMirrored_CorruptCopyKeepsSofia(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if strings.Contains(call, "mt-send-") && strings.Contains(call, "immutable=1") {
			return errors.New("exit status 1")
		}
		return nil
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "before anything was cleared") || !strings.Contains(err.Error(), "the twin serves vaultwarden/vaultwarden again") {
		t.Fatalf("err = %v", err)
	}
	wfNone(t, w.all, "mt-recv-vaultwarden-data-encrypted: sh -c "+mtClearScript)
	wfNone(t, w.log, "-xpf")
	wfAssertOrder(t, w.log, "scale vaultwarden/vaultwarden-twin 0", "scale vaultwarden/vaultwarden-twin 1")
}

// end.failure-keeps-twin: a failure after restore-db swapped the database
// brings the twin back, which takes writes again. The rerun must restore
// the database again, so those writes reach Sofia, and the second swap
// keeps the first restore under a name of its own.
func TestMaintenanceEnd_EndFailureKeepsTwin_AfterSwapRestoresAgain(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if strings.HasPrefix(call, "apply Pod tatkovagradina/mt-job-rclone-island") {
			return errors.New("rclone check: 1 differences found")
		}
		return nil
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step restore-buckets (tatkovagradina/tatkovagradina)") || !strings.Contains(err.Error(), "the twin serves tatkovagradina/tatkovagradina again") {
		t.Fatalf("err = %v", err)
	}
	wfAssertOrder(t, w.log,
		`RENAME TO "tatkovagradina_prewindow_20261221t093000"`,
		"apply Pod tatkovagradina/mt-job-rclone-island",
		"COMMENT ON DATABASE %I IS NULL",
		"marker save",
		"scale tatkovagradina/tatkovagradina-twin 1",
	)
	if c := w.comments["sofia/tatkovagradina"]; c != "" {
		t.Fatalf("Sofia still carries the restore comment %q", c)
	}
	if got := w.markerState.Window.Apps["tatkovagradina/tatkovagradina"].Reached; got != "twin" {
		t.Fatalf("reached %q, want twin", got)
	}
	// Fixed, end runs again: the database and the buckets are copied again.
	w.fail = nil
	w.log, w.all = nil, nil
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("second end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		"scale tatkovagradina/tatkovagradina-twin 0",
		"apply Pod tatkovagradina/mt-job-restore-db-tatkovagradina",
		`RENAME TO "tatkovagradina_prewindow_20261221t093000_2"`,
		"apply Pod tatkovagradina/mt-job-rclone-island",
		"delete deployments tatkovagradina/tatkovagradina-twin",
		"marker clear",
	)
	if !w.databases["sofia/tatkovagradina_prewindow_20261221t093000"] || !w.databases["sofia/tatkovagradina_prewindow_20261221t093000_2"] {
		t.Fatalf("databases %v", wfSortedKeys(w.databases))
	}
}

// end.restore-parallel: a prewindow copy left by an earlier window on the
// same day does not block the swap.
func TestMaintenanceEnd_EndRestoreParallel_PrewindowNameTaken(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.databases["sofia/tatkovagradina_prewindow_20261221t093000"] = true
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, `RENAME TO "tatkovagradina_prewindow_20261221t093000_2"`, "marker clear")
}

// end.restore-parallel: a database name with no room for its copies is
// refused before Sofia changes.
func TestMaintenanceEnd_EndRestoreParallel_NameTooLong(t *testing.T) {
	w, env, _ := wfStarted(t)
	s := &mtSession{env: env, list: env.List, win: &mtWindow{Apps: map[string]mtAppState{}}}
	if _, err := s.prewindowName(context.Background(), strings.Repeat("d", 40)); err == nil || !strings.Contains(err.Error(), "too long") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

// marker.set: end clears the marker after every app is back and before the
// Tether resumes.
func TestMaintenanceEnd_MarkerSet_ClearAfterAppsBeforeTether(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	wfAssertOrder(t, w.log, "scale tatkovagradina/tatkovagradina 2", "delete pods island/island-garage", "marker clear", "node systemctl start "+mtTetherTimer)
	// Nothing saves the record after the clear: Save would open the window again.
	clear := wfIndex(w.log, 0, "marker clear")
	wfNone(t, w.log[clear:], "marker save")
	if w.markerState.VaultActive || w.markerState.KVActive {
		t.Fatal("the marker is still set")
	}
}

// wake.plug: the plug goes off only after the Precision is down.
func TestMaintenanceEnd_WakePlug_TurnOffAfterPoweroff(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	wfAssertOrder(t, w.all, "node systemctl poweroff", "node true", "ha switch.turn_off switch.precision")
	if w.plug != "off" {
		t.Fatalf("plug %s", w.plug)
	}
}

// end.restore-parallel: a failed restore job drops <db>_restore, and the
// Twin serves again (end.failure-keeps-twin).
func TestMaintenanceEnd_EndRestoreParallel_FailedRestoreDropsRestoreDB(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.failedJobs["tatkovagradina/mt-job-restore-db-tatkovagradina"] = true
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "mt-job-restore-db-tatkovagradina failed") {
		t.Fatalf("err = %v", err)
	}
	wfAssertOrder(t, w.log,
		"apply Pod tatkovagradina/mt-job-restore-db-tatkovagradina",
		`DROP DATABASE IF EXISTS "tatkovagradina_restore"`,
		"scale tatkovagradina/tatkovagradina-twin 1",
	)
	if w.databases["sofia/tatkovagradina_restore"] {
		t.Fatal("end.restore-parallel: tatkovagradina_restore is still there")
	}
	wfNone(t, w.log, `RENAME TO "tatkovagradina_prewindow_`)
}

// wake.plug: HA London reports the plug's new state a few seconds after
// the switch, so precision-off polls the state instead of reading it once.
// The first drill's abort failed on that one read.
func TestMaintenanceEnd_WakePlug_PrecisionOffPollsThePlug(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.plugLag = 3
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.all))
	}
	if w.plugLag != 0 {
		t.Fatalf("wake.plug: %d lagging reads left", w.plugLag)
	}
}

// wake.plug: a plug that is still on after 60 s fails precision-off.
func TestMaintenanceEnd_WakePlug_PrecisionOffGivesUpAfter60s(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.plugLag = 1 << 20
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "precision-off") || !strings.Contains(err.Error(), "1m0s") {
		t.Fatalf("err = %v", err)
	}
	if reads := wfCount(w.all[wfIndex(w.all, 0, "ha switch.turn_off"):], "ha state"); reads < 12 || reads > 14 {
		t.Fatalf("wake.plug: %d state reads after the switch, want about 13 (every 5 s for 60 s)", reads)
	}
}

// wake.plug: if the Precision does not go down, the plug stays on.
func TestMaintenanceEnd_WakePlug_PlugStaysOnWhenNodeStaysUp(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if call == "node systemctl poweroff" {
			return errors.New("sudo: a password is required")
		}
		return nil
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "the plug stays on") {
		t.Fatalf("err = %v", err)
	}
	wfNone(t, w.log, "switch.turn_off")
}

// wake.plug: sudo failing on a running Precision is not "down".
func TestMaintenanceEnd_WakePlug_SudoFailureIsNotDown(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if call == "node systemctl poweroff" || call == "node true" {
			return errors.New("sudo: a password is required")
		}
		return nil
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "the plug stays on") {
		t.Fatalf("err = %v", err)
	}
	wfNone(t, w.log, "switch.turn_off")
}

func TestMaintenanceEnd_NoWindow(t *testing.T) {
	w := newWfWorld(t)
	var out strings.Builder
	env := w.env(nil)
	env.Out = &out
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	if out.String() != "No maintenance window is open.\n" || len(w.log) != 0 {
		t.Fatalf("out %q log %v", out.String(), w.log)
	}
}

// start.resumable for end: a second end after a full end writes nothing.
func TestMaintenanceEnd_StartResumable_EndTwice(t *testing.T) {
	w, env, _ := wfStarted(t)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	w.log = nil
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

// wfGetApplied renders a stored pod as YAML-ish text for content checks.
func wfGetApplied(w *wfWorld, nsName string) (string, bool) {
	for i := len(w.applied) - 1; i >= 0; i-- {
		if w.applied[i].name == nsName {
			return w.applied[i].yaml, true
		}
	}
	return "", false
}

// start.resumable for end: tether-resume and precision-off run after the
// marker is clear. When one fails (an ssh blip), the closing note in Vault
// keeps the window, and the next end finishes the tail without opening the
// window again.
func TestMaintenanceEnd_StartResumable_TailAfterMarkerClear(t *testing.T) {
	w, env, out := wfStarted(t)
	blip := true
	w.fail = func(call string) error {
		if blip && call == "node systemctl start "+mtTetherTimer {
			return &mtNodeUnreachable{errors.New("ssh: connect to host 192.168.8.20 port 22: Connection timed out")}
		}
		return nil
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step tether-resume (window)") {
		t.Fatalf("err = %v", err)
	}
	if w.markerState.VaultActive || w.markerState.KVActive {
		t.Fatal("the marker is still set")
	}
	if w.closing == nil {
		t.Fatal("no closing note after the marker was cleared")
	}
	wfAssertOrder(t, w.log, "closing write", "marker clear")

	blip = false
	w.log, w.all = nil, nil
	out.Reset()
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("second end: %v\n%s", err, wfDump(w.all))
	}
	wfAssertOrder(t, w.log, "node systemctl start "+mtTetherTimer, "node systemctl poweroff", "ha switch.turn_off switch.precision", "closing clear")
	for _, never := range []string{"marker save", "marker set", "scale ", "apply ", "delete "} {
		wfNone(t, w.log, never)
	}
	if w.closing != nil || w.plug != "off" || !w.tetherOn {
		t.Fatalf("closing %v plug %s tether %t", w.closing, w.plug, w.tetherOn)
	}
	if !strings.Contains(out.String(), "Finishing the maintenance window opened at 2026-12-21T09:30:00Z") ||
		!strings.HasSuffix(out.String(), "Maintenance window closed. The Precision is off.\n") {
		t.Fatalf("output:\n%s", out.String())
	}

	w.log = nil
	out.Reset()
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	if out.String() != "No maintenance window is open.\n" || len(w.log) != 0 {
		t.Fatalf("out %q log %v", out.String(), w.log)
	}
}

// start.resumable for end: once the plug is off the Precision is down, so a
// pending note only needs clearing; nothing is asked of the box. The Tether
// timer is enabled, so it starts again at the next boot.
func TestMaintenanceEnd_StartResumable_TailNoteAfterPlugOff(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.fail = func(call string) error {
		if call == "closing clear" {
			return errors.New("vault: connection refused")
		}
		return nil
	}
	if err := mtEnd(context.Background(), env); err == nil || !strings.Contains(err.Error(), "step closing-clear (window)") {
		t.Fatalf("err = %v", err)
	}
	if w.plug != "off" || w.closing == nil {
		t.Fatalf("plug %s closing %v", w.plug, w.closing)
	}
	w.fail = nil
	w.log, w.all = nil, nil
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("second end: %v\n%s", err, wfDump(w.all))
	}
	if strings.Join(w.log, ",") != "closing clear" {
		t.Fatalf("log:\n%s", wfDump(w.log))
	}
	wfNone(t, w.all, "node ")
}

// start.resumable for end: the Vault closing note sits beside the marker's
// keys and leaves them alone, survives a Clear-style rewrite and goes away
// on Clear.
func TestMaintenanceEnd_StartResumable_VaultClosingNote(t *testing.T) {
	kv := newFleetFakeKV()
	kv.set("secret/maintenance", map[string]string{"active": "false", "started_at": "2026-12-21T09:30:00Z", "state": "{}"})
	note := mtVaultClosing{kv: kv, path: "secret/maintenance"}
	ctx := context.Background()
	if w, err := note.Read(ctx); err != nil || w != nil {
		t.Fatalf("empty read: %v %v", w, err)
	}
	win := mtWindow{StartedAt: time.Date(2026, 12, 21, 9, 30, 0, 0, time.UTC), ListYAML: "x"}
	if err := note.Write(ctx, win); err != nil {
		t.Fatal(err)
	}
	got, err := note.Read(ctx)
	if err != nil || got == nil || !got.StartedAt.Equal(win.StartedAt) || got.ListYAML != "x" {
		t.Fatalf("read %v %v", got, err)
	}
	data, _, _ := kv.Get("secret/maintenance")
	if data["active"] != "false" || data["state"] != "{}" || data["started_at"] == "" {
		t.Fatalf("the note changed the marker keys: %v", data)
	}
	if err := note.Clear(ctx); err != nil {
		t.Fatal(err)
	}
	data, _, _ = kv.Get("secret/maintenance")
	if _, ok := data[mtClosingKey]; ok || data["active"] != "false" {
		t.Fatalf("after clear: %v", data)
	}
	puts := len(kv.puts)
	if err := note.Clear(ctx); err != nil || len(kv.puts) != puts {
		t.Fatalf("a second clear wrote (err %v)", err)
	}
}

// db.round-trip: end reads the frame from the Island database and
// applies it to <db>_restore on Sofia before the restore job.
func TestMaintenanceEnd_DBRoundTrip_FrameBeforeRestore(t *testing.T) {
	w, env, _ := wfStarted(t)
	w.dbFrame = map[string]string{"island/tatkovagradina": `["role", "authentik"]
["extension", "pg_trgm", "public", "1.6"]
["setting", "authentik", "jit", "off"]
`}
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatal(err)
	}
	sofia := "exec dbaas/" + wfPrimary + ": psql -X -U postgres -d "
	wfAssertOrder(t, w.all,
		sofia+`postgres -v ON_ERROR_STOP=1 -tA <<< DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'authentik') THEN CREATE ROLE "authentik" NOLOGIN; END IF; END$$;
ALTER ROLE "authentik" IN DATABASE "tatkovagradina_restore" SET "jit" TO 'off';`,
		sofia+`tatkovagradina_restore -v ON_ERROR_STOP=1 -tA <<< CREATE EXTENSION IF NOT EXISTS "pg_trgm" WITH SCHEMA "public" VERSION '1.6';`,
		"apply Pod tatkovagradina/mt-job-restore-db-tatkovagradina")
}
