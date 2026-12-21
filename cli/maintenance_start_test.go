package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
)

// start.order: design section 5's steps run in order, each app in list order.
func TestMaintenanceStart_StartOrder(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := mtStart(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		"marker set",
		"ha switch.turn_on switch.precision",
		"node systemctl stop "+mtTetherTimer,
		"node rm -rf /var/lib/state/island/postgres /var/lib/state/island/garage",
		"apply Pod island/island-postgres",
		"apply Pod island/island-garage",
		// vaultwarden, first in the list
		"apply Secret vaultwarden/vaultwarden-secrets-twin",
		"patch cronjobs vaultwarden/vaultwarden-backup {\"spec\":{\"suspend\":true}}",
		"scale vaultwarden/vaultwarden 0",
		"apply PersistentVolumeClaim vaultwarden/vaultwarden-data-encrypted-twin",
		"exec vaultwarden/mt-recv-vaultwarden-data-encrypted: tar -C /data -xpf -",
		"patch persistentvolumeclaims vaultwarden/vaultwarden-data-encrypted-twin",
		"apply NetworkPolicy vaultwarden/vaultwarden-twin",
		"apply Deployment vaultwarden/vaultwarden-twin",
		// the shop
		"apply Secret tatkovagradina/tatkovagradina-db-creds-twin",
		"scale tatkovagradina/tatkovagradina 0",
		`CREATE DATABASE "tatkovagradina" OWNER "tatkovagradina"`,
		"apply Pod tatkovagradina/mt-job-copy-db-tatkovagradina",
		`COMMENT ON DATABASE "tatkovagradina" IS 'homelab-maintenance copy 2026-12-21T09:30:00Z'`,
		"/garage key import --yes",
		"/garage bucket create tatkovagradina",
		"/garage bucket allow --read --write tatkovagradina --key "+wfKeyID,
		"apply Pod tatkovagradina/mt-job-rclone-sofia",
		"apply Deployment tatkovagradina/tatkovagradina-twin",
		// the edge
		"apply Secret island/island-connector-com",
		"apply Pod island/island-connector-com",
		"apply Pod island/island-connector-sof",
		"apply Pod island/island-proxy",
		"scale tatkovagradina/cloudflared 0",
		"scale cloudflared/cloudflared 0",
	)
	// The gates read only; they come after their steps in the full log.
	wfAssertOrder(t, w.all,
		"apply Pod island/island-proxy",
		"node curl -sk -o /dev/null -w %{http_code} --max-time 20 --connect-to ::127.0.0.1:443 https://traefik.traefik.svc.cluster.local/ -H Host: vaultwarden.viktorbarzin.me",
		"node curl -sk -o /dev/null -w %{http_code} --max-time 20 --connect-to ::127.0.0.1:443 https://traefik.traefik.svc.cluster.local/assets/page.css -H Host: pages.viktorbarzin.me",
		"scale cloudflared/cloudflared 0",
		"public GET https://vaultwarden.viktorbarzin.me/",
		"public GET https://www.tatkovagradina.com/",
		"public GET https://pages.viktorbarzin.me/assets/page.css",
	)
	if !strings.HasSuffix(out.String(), "R730 safe to shut down\n") {
		t.Fatalf("output does not end with the safe line:\n%s", out.String())
	}
	st := w.markerState.Window
	if st == nil || st.Apps["tatkovagradina/tatkovagradina"].Reached != "twin" || st.Apps[mtWindowKey].Reached != "public-gate" {
		t.Fatalf("record %+v", st)
	}
	if st.Apps["tatkovagradina/tatkovagradina"].Replicas != 2 || st.ConnectorReplicas["sof"] != 3 || st.ConnectorReplicas["com"] != 2 {
		t.Fatalf("recorded replicas %+v", st)
	}
	if got := st.Apps["vaultwarden/vaultwarden"].CronJobs; strings.Join(got, ",") != "vaultwarden-backup,vaultwarden-integrity-check" {
		t.Fatalf("recorded CronJobs %v", got)
	}
}

// marker.set: the marker is the first write; nothing changes before it.
func TestMaintenanceStart_MarkerSet_FirstWrite(t *testing.T) {
	w := newWfWorld(t)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatal(err)
	}
	if len(w.log) == 0 || w.log[0] != "marker set" {
		t.Fatalf("first write is not the marker:\n%s", wfDump(w.log))
	}
	// The preflight and the Twin build happen before it, and read only.
	wfAssertOrder(t, w.all, "preflight", "twin vaultwarden/vaultwarden", "marker set")
}

// start.resumable: a second run after a full start finds every step done
// and writes nothing.
func TestMaintenanceStart_StartResumable_SecondRunWritesNothing(t *testing.T) {
	w, env, out := wfStarted(t)
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("second start: %v\n%s", err, wfDump(w.all))
	}
	if len(w.log) != 0 {
		t.Fatalf("a resumed start wrote:\n%s", wfDump(w.log))
	}
	wfNone(t, w.all, "preflight")
	if !strings.Contains(out.String(), "Resuming the maintenance window opened at 2026-12-21T09:30:00Z") ||
		!strings.HasSuffix(out.String(), "R730 safe to shut down\n") {
		t.Fatalf("output:\n%s", out.String())
	}
}

// start.order and start.resumable: a failure names the step and the app and
// leaves earlier steps in place; the next run redoes nothing before it.
func TestMaintenanceStart_StartResumable_AfterFailure(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	env := w.env(&out)
	w.fail = func(call string) error {
		if strings.Contains(call, "/garage key import") {
			return errors.New("garage: connection refused")
		}
		return nil
	}
	err := mtStart(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "step copy-buckets (tatkovagradina/tatkovagradina)") {
		t.Fatalf("err = %v", err)
	}
	if strings.Contains(out.String(), "R730 safe") {
		t.Fatal("a failed start reported success")
	}
	if r := w.markerState.Window.Apps["tatkovagradina/tatkovagradina"].Reached; r != "copy-pvc" { // the shop has no PVC
		t.Fatalf("shop reached %q, want copy-pvc", r)
	}
	if _, ok := wfGet[struct{}](w, "tatkovagradina", "deployments", "tatkovagradina-twin"); ok {
		t.Fatal("the twin was created after a failed step")
	}

	w.fail = nil
	w.log, w.all = nil, nil
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("resumed start: %v\n%s", err, wfDump(w.log))
	}
	for _, earlier := range []string{
		"marker set", "ha switch.turn_on", "node systemctl stop", "node rm -rf",
		"apply Pod island/island-postgres", "apply Secret tatkovagradina/tatkovagradina-db-creds-twin",
		"scale tatkovagradina/tatkovagradina 0", "mt-job-copy-db", `CREATE DATABASE "tatkovagradina"`,
		"apply Deployment vaultwarden/vaultwarden-twin", "mt-recv-vaultwarden",
	} {
		wfNone(t, w.log, earlier)
	}
	wfAssertOrder(t, w.log, "/garage key import", "apply Deployment tatkovagradina/tatkovagradina-twin", "scale cloudflared/cloudflared 0")
}

// wake.plug: no plug, no start, and nothing changes.
func TestMaintenanceStart_WakePlug_RefusesEmptyPlug(t *testing.T) {
	w := newWfWorld(t)
	env := w.env(&bytes.Buffer{})
	env.List.Precision.PlugEntity = ""
	err := mtStart(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "plug_entity is empty") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

// Spec edge case: dell-worker never joins; start stops at the wake step.
func TestMaintenanceStart_WakePlug_NodeNeverJoins(t *testing.T) {
	w := newWfWorld(t)
	w.nodeWakes = false
	err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
	if err == nil || !strings.Contains(err.Error(), "step wake (window)") || !strings.Contains(err.Error(), "dell-worker is not in the cluster") {
		t.Fatalf("err = %v", err)
	}
	wfNone(t, w.log, "systemctl stop")
	wfNone(t, w.log, "apply")
}

func TestMaintenanceStart_PreflightBlocks(t *testing.T) {
	w := newWfWorld(t)
	env := w.env(&bytes.Buffer{})
	env.Preflight = func(context.Context) error { return errors.New("1 blocker(s)") }
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "preflight") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

func TestMaintenanceStart_TwinBlockersRefuse(t *testing.T) {
	w := newWfWorld(t)
	env := w.env(&bytes.Buffer{})
	twins := wfTwins()
	env.Twin = func(_ context.Context, _ mtList, app mtApp) (mtTwin, []mtBlocker, error) {
		return twins[app.key()], []mtBlocker{{App: app.key(), Reason: "PVC over 1 GiB"}}, nil
	}
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "PVC over 1 GiB") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

// A copy whose row counts differ stops start at copy-db, before the twin.
func TestMaintenanceStart_CopyDBCountsMustMatch(t *testing.T) {
	w := newWfWorld(t)
	w.counts["island/tatkovagradina"] = "public.items|4\ndrizzle.migrations|3\n"
	err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
	if err == nil || !strings.Contains(err.Error(), "step copy-db (tatkovagradina/tatkovagradina)") || !strings.Contains(err.Error(), "public.items: 5 vs 4") {
		t.Fatalf("err = %v", err)
	}
	wfNone(t, w.log, "COMMENT ON DATABASE")
}

func TestMtParseCounter(t *testing.T) {
	text := "# HELP cloudflared_tunnel_total_requests x\ncloudflared_tunnel_total_requests 12\ncloudflared_tunnel_total_requests_other 99\n"
	if n, err := mtParseCounter(text, "cloudflared_tunnel_total_requests"); err != nil || n != 12 {
		t.Fatalf("n=%v err=%v", n, err)
	}
	if _, err := mtParseCounter("x 1\n", "cloudflared_tunnel_total_requests"); err == nil {
		t.Fatal("a missing metric must be an error")
	}
}

func TestMaintenanceWindowArgs_HelpAndUnknownFlags(t *testing.T) {
	for _, a := range []string{"-h", "--help", "-help"} {
		if help, err := mtWindowArgs("start", []string{a}); err != nil || !help {
			t.Errorf("%s: help=%v err=%v", a, help, err)
		}
	}
	for _, a := range []string{"--force", "now", "-x"} {
		if _, err := mtWindowArgs("end", []string{a}); err == nil || !strings.Contains(err.Error(), "unknown argument") {
			t.Errorf("%s: err=%v", a, err)
		}
	}
	if help, err := mtWindowArgs("abort", nil); err != nil || help {
		t.Errorf("no args: help=%v err=%v", help, err)
	}
}

// wake.plug: a Precision that is off (NotReady) does not block start; one
// missing from the cluster does.
func TestMaintenanceStart_WakePlug_OffPrecisionIsNoBlocker(t *testing.T) {
	got := mtStartBlockers([]mtBlocker{
		{App: mtWindowScope, Reason: "node dell-worker is not Ready"},
		{App: mtWindowScope, Reason: "node dell-worker is not in the cluster"},
		{App: "a/b", Reason: "PVC over 1 GiB"},
	}, "dell-worker")
	if len(got) != 2 || got[0].Reason != "node dell-worker is not in the cluster" {
		t.Fatalf("blockers %+v", got)
	}
}

// start.order (public-gate, local-gate): www.tatkovagradina.com is sent to
// the apex with a 301 at the Cloudflare edge, so a redirect passes while
// another host of the same app answers 200.
func TestMaintenanceStart_StartOrder_GatesAcceptEdgeRedirect(t *testing.T) {
	w := newWfWorld(t)
	w.codes["www.tatkovagradina.com"] = 301
	var out bytes.Buffer
	if err := mtStart(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	if !strings.HasSuffix(out.String(), "R730 safe to shut down\n") {
		t.Fatalf("output:\n%s", out.String())
	}
}

// start.order (public-gate): a redirect alone proves nothing, and neither
// does a redirect next to a failing host.
func TestMaintenanceStart_StartOrder_GatesRefuseRedirectAlone(t *testing.T) {
	for _, tc := range []struct {
		name  string
		codes map[string]int
		want  string
	}{
		{"only host redirects", map[string]int{"vaultwarden.viktorbarzin.me": 302}, "vaultwarden.viktorbarzin.me/ answered 302"},
		{"apex fails", map[string]int{"tatkovagradina.com": 502, "www.tatkovagradina.com": 301}, "www.tatkovagradina.com/ answered 301"},
		{"unlisted probe redirects", map[string]int{"pages.viktorbarzin.me": 301}, "answered 301"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := newWfWorld(t)
			w.codes = tc.codes
			err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
			if err == nil || !strings.Contains(err.Error(), "step local-gate (window)") || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("err = %v", err)
			}
			wfNone(t, w.log, "scale cloudflared/cloudflared 0")
		})
	}
	got := mtJudgeHosts([]mtProbe{{what: "a", code: 200}, {what: "b", code: 301}, {what: "c", code: 404}, {what: "d", err: errors.New("timeout")}})
	if len(got) != 2 || got[0] != "c answered 404" || got[1] != "d: timeout" {
		t.Fatalf("judged %q", got)
	}
}

// The window verbs read secret/maintenance and secret/platform with the
// caller's own Vault token. They must not swap in the claude-auth-sync
// scoped token, which cannot read those paths.
func TestMaintenanceWindow_VaultUsesCallerToken(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("VAULT_TOKEN", "")
	t.Setenv("VAULT_ADDR", "")
	path := scopedTokenPath(home)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte("hvs.scoped"), 0o600); err != nil {
		t.Fatal(err)
	}
	mtPrepareVault()
	if tok := os.Getenv("VAULT_TOKEN"); tok != "" {
		t.Fatalf("VAULT_TOKEN = %q, want the caller's own token (unset)", tok)
	}
	if os.Getenv("VAULT_ADDR") == "" {
		t.Fatal("VAULT_ADDR is not set")
	}
}

// end.restore-checked: a database the round trip would change refuses start
// before any write. The island restore runs as the owner, and end swaps in a
// database made with a plain CREATE DATABASE, so grants to other roles,
// objects of other owners, extensions, a database ACL or setting, and a
// database comment would fail the copy or be lost on the way back.
func TestMaintenanceStart_EndRestoreChecked_DBPreflightRefuses(t *testing.T) {
	w := newWfWorld(t)
	w.dbProblems = "grant to tv_readonly on table public.items\nextension postgis\n"
	err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
	if err == nil || !strings.Contains(err.Error(), "tatkovagradina/tatkovagradina: database tatkovagradina: grant to tv_readonly on table public.items") ||
		!strings.Contains(err.Error(), "extension postgis") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

// end.restore-checked: the preflight query reads only, and asks about every
// part of a database that pg_dump without --create leaves out or that a
// non-superuser restore cannot make.
func TestMaintenanceStart_EndRestoreChecked_DBPreflightSQL(t *testing.T) {
	sql := mtDBPreflightSQL("tatkovagradina")
	for _, want := range []string{mtDBPreflightTag, "pg_extension", "aclexplode", "pg_default_acl", "pg_db_role_setting", "acldefault('d'", "datdba", "shobj_description", "relowner", "proowner", "nspowner", "typowner", "'tatkovagradina'"} {
		if !strings.Contains(sql, want) {
			t.Errorf("preflight SQL lacks %q:\n%s", want, sql)
		}
	}
	for _, write := range []string{"CREATE", "DROP", "ALTER", "COMMENT ON", "GRANT ", "REVOKE"} {
		if strings.Contains(strings.ToUpper(sql), write) {
			t.Errorf("preflight SQL contains %q", write)
		}
	}
}

// start.resumable: start does not resume a window whose end has already
// brought an app back to Sofia. Its island copy is stale, so a resumed Twin
// would serve old data and the next end would skip the restore. start
// refuses with no write; end finishes the window.
func TestMaintenanceStart_StartResumable_RefusesAppPastTwin(t *testing.T) {
	w, env, out := wfStarted(t)
	w.counts["sofia/tatkovagradina_restore"] = "public.items|4\ndrizzle.migrations|3\n"
	if err := mtEnd(context.Background(), env); err == nil {
		t.Fatal("end passed with a count mismatch")
	}
	if r := w.markerState.Window.Apps["vaultwarden/vaultwarden"].Reached; r != "cleanup-app" {
		t.Fatalf("vaultwarden reached %q", r)
	}
	w.log, w.all = nil, nil
	out.Reset()
	err := mtStart(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "vaultwarden/vaultwarden") || !strings.Contains(err.Error(), "homelab maintenance end") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("a refused start wrote:\n%s", wfDump(w.log))
	}

	delete(w.counts, "sofia/tatkovagradina_restore")
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, `RENAME TO "tatkovagradina_prewindow_`, "scale tatkovagradina/tatkovagradina 2", "marker clear")
	wfNone(t, w.log, "scale vaultwarden/vaultwarden 0")
	if d, ok := wfGet[appsv1.Deployment](w, "vaultwarden", "deployments", "vaultwarden"); !ok || *d.Spec.Replicas != 1 {
		t.Fatal("vaultwarden is not back at 1 replica")
	}
}
