package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
)

// start.order: design section 5's steps run in order, each app in start
// order (the Authentik server, then restart group, then namespace and
// Deployment).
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
		"apply Secret island/island-redis",
		"apply Pod island/island-redis",
		"apply ConfigMap island/island-proxy",
		"apply Pod island/island-proxy",
		// Authentik, first of the apps
		"apply Secret authentik/goauthentik-twin",
		"scale authentik/goauthentik-server 0",
		`CREATE DATABASE "authentik" OWNER "authentik"`,
		"apply Pod authentik/mt-job-copy-db-authentik",
		"apply Deployment authentik/goauthentik-server-twin",
		// the shop
		"apply Secret tatkovagradina/tatkovagradina-db-creds-twin",
		"scale tatkovagradina/tatkovagradina 0",
		`CREATE DATABASE "tatkovagradina" OWNER "tatkovagradina"`,
		"apply Secret tatkovagradina/mt-db-tatkovagradina",
		"apply Pod tatkovagradina/mt-job-copy-db-tatkovagradina",
		"delete secrets tatkovagradina/mt-db-tatkovagradina",
		`COMMENT ON DATABASE "tatkovagradina" IS 'homelab-maintenance copy 2026-12-21T09:30:00Z'`,
		"/garage key import --yes",
		"/garage bucket create tatkovagradina",
		"/garage bucket allow --read --write tatkovagradina --key "+wfKeyID,
		"apply Pod tatkovagradina/mt-job-rclone-sofia",
		"apply Deployment tatkovagradina/tatkovagradina-twin",
		// vaultwarden
		"apply Secret vaultwarden/vaultwarden-secrets-twin",
		"patch cronjobs vaultwarden/vaultwarden-export {\"spec\":{\"suspend\":true}}",
		"scale vaultwarden/vaultwarden 0",
		"apply PersistentVolumeClaim vaultwarden/vaultwarden-data-encrypted-twin",
		"exec vaultwarden/mt-recv-vaultwarden-data-encrypted: tar -C /data -xpf -",
		"patch persistentvolumeclaims vaultwarden/vaultwarden-data-encrypted-twin",
		"apply NetworkPolicy vaultwarden/vaultwarden-island-twin",
		"apply Deployment vaultwarden/vaultwarden-twin",
		// learn, internal and parked by Sablier
		`patch deployments learn/learn {"metadata":{"labels":{"sablier.enable":"false"}}}`,
		"scale learn/learn 0",
		"apply Deployment learn/learn-twin",
		// the edge
		"apply Secret island/island-connector-com",
		"apply Pod island/island-connector-com",
		"apply Pod island/island-connector-sof",
		"scale tatkovagradina/cloudflared 0",
		"scale cloudflared/cloudflared 0",
	)
	// The gates read only; they come after their steps in the full log.
	curl := "node curl -sk -o /dev/null -w %{http_code} %{redirect_url} --max-time 20 --connect-to ::127.0.0.1:443 https://traefik.traefik.svc.cluster.local"
	wfAssertOrder(t, w.all,
		"apply Pod island/island-connector-sof",
		curl+"/ -H Host: authentik.viktorbarzin.me",
		curl+"/ -H Host: learn.viktorbarzin.me",
		curl+"/ -H Host: learn.viktorbarzin.me -H X-Authentik-Username: x",
		curl+"/ -H Host: vaultwarden.viktorbarzin.me",
		curl+"/-/health/ready/ -H Host: authentik.viktorbarzin.me",
		curl+"/assets/page.css -H Host: pages.viktorbarzin.me",
		"scale cloudflared/cloudflared 0",
		"public GET https://learn.viktorbarzin.me/",
		"public GET https://www.tatkovagradina.com/",
		"public GET https://authentik.viktorbarzin.me/-/health/ready/",
		"public GET https://pages.viktorbarzin.me/assets/page.css",
	)
	if !strings.HasSuffix(out.String(), "R730 safe to shut down\n") || !strings.Contains(out.String(), "Pending Twins: none") {
		t.Fatalf("output:\n%s", out.String())
	}
	st := w.markerState.Window
	if st == nil || st.Apps["tatkovagradina/tatkovagradina"].Reached != "twin" || st.Apps[mtWindowKey].Reached != "public-gate" {
		t.Fatalf("record %+v", st)
	}
	if a := st.Apps["tatkovagradina/tatkovagradina"]; a.Replicas != 2 || !a.Recorded || st.ConnectorReplicas["sof"] != 3 || st.ConnectorReplicas["com"] != 2 {
		t.Fatalf("recorded replicas %+v", st)
	}
	if a := st.Apps["learn/learn"]; a.Replicas != 0 || !a.Recorded || !a.Sablier {
		t.Fatalf("learn record %+v: want 0 replicas recorded and Sablier", a)
	}
	if got := st.Apps["vaultwarden/vaultwarden"].CronJobs; strings.Join(got, ",") != "vaultwarden-export" {
		t.Fatalf("recorded CronJobs %v", got)
	}
	var keys []string
	for _, a := range st.Set {
		keys = append(keys, a.key())
	}
	if strings.Join(keys, ",") != "authentik/goauthentik-server,tatkovagradina/tatkovagradina,vaultwarden/vaultwarden,learn/learn" || st.Set[1].Ports[0].HostPort != 18102 {
		t.Fatalf("saved set %v %+v", keys, st.Set)
	}
	// The job's passwords: the Sofia one from the live URL, the island one
	// from the copy; the transient Secret is gone.
	if _, ok := wfGet[corev1.Secret](w, "tatkovagradina", "secrets", "mt-db-tatkovagradina"); ok {
		t.Fatal("the database job's Secret is still there")
	}
	sec, ok := wfGetApplied(w, "tatkovagradina/mt-db-tatkovagradina")
	if !ok || !strings.Contains(sec, "SRC_PASSWORD: "+base64.StdEncoding.EncodeToString([]byte("pw-live"))) {
		t.Fatalf("job Secret:\n%s", sec)
	}
}

// start.db-order: start copies every moved database in start order, so
// Authentik's comes before the apps that sign in through it.
func TestMaintenanceStart_StartDBOrder_AuthentikFirst(t *testing.T) {
	w := newWfWorld(t)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		`COMMENT ON DATABASE "authentik" IS 'homelab-maintenance copy`,
		"apply Deployment authentik/goauthentik-server-twin",
		"scale tatkovagradina/tatkovagradina 0",
		`COMMENT ON DATABASE "tatkovagradina" IS 'homelab-maintenance copy`,
	)
	// The island role of Authentik gets the password from key
	// AUTHENTIK_POSTGRESQL__PASSWORD of its 2-key Secret copy.
	wfAssertOrder(t, w.log, `ALTER ROLE "authentik" LOGIN PASSWORD 'pw-ak'`)
}

// island.services: island-redis and island-proxy run before the first
// Twin, island-postgres has its forwarder, and the connectors come only
// after the Twins.
func TestMaintenanceStart_IslandServices_BeforeApps(t *testing.T) {
	w := newWfWorld(t)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "apply Pod island/island-postgres", "apply Pod island/island-redis", "apply Pod island/island-proxy",
		"apply Deployment authentik/goauthentik-server-twin", "apply Deployment learn/learn-twin", "apply Pod island/island-connector-com")
	pg, _ := wfGetApplied(w, "island/island-postgres")
	if !strings.Contains(pg, "name: forwarder") {
		t.Fatalf("island-postgres has no forwarder:\n%s", pg)
	}
	cm, _ := wfGet[corev1.ConfigMap](w, mtIslandNamespace, "configmaps", mtIslandProxyName)
	if proxy := cm.Data["Caddyfile"]; !strings.Contains(proxy, "forward_auth 192.168.8.20:18100") || !strings.Contains(proxy, "http://:80 {") ||
		!strings.Contains(proxy, "@outside not remote_ip 10.10.0.0/16 192.168.8.20/32") {
		t.Fatalf("Caddyfile lacks forward auth or listeners:\n%s", cm.Data["Caddyfile"])
	}
	// move.sibling-names: pg_hba and the listeners admit the pod pool, so a
	// Twin in a block Calico claims later is still let in.
	hba, _ := wfGet[corev1.ConfigMap](w, mtIslandNamespace, "configmaps", mtIslandPostgresName)
	if !strings.Contains(hba.Data["pg_hba.conf"], "host all all 10.10.0.0/16 scram-sha-256") || strings.Contains(hba.Data["pg_hba.conf"], "fd62") {
		t.Fatalf("pg_hba does not admit the IPv4 pod pool:\n%s", hba.Data["pg_hba.conf"])
	}
}

// island.redis-empty: start only reads the Sofia Redis ACL file and writes
// it into Secret island-redis; nothing in namespace redis changes and the
// file never reaches the output.
func TestMaintenanceStart_IslandRedisEmpty_OnlyACLRead(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := mtStart(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	for _, c := range w.all {
		if strings.Contains(c, " redis/") && !strings.HasPrefix(c, "get ") && !strings.HasPrefix(c, "list ") && c != "exec redis/"+wfRedis+": cat "+mtRedisACLPath {
			t.Errorf("call to Sofia Redis: %s", c)
		}
	}
	wfNone(t, w.log, " redis/")
	if strings.Contains(out.String(), "#0000") || strings.Contains(out.String(), "user default") {
		t.Fatalf("the ACL file reached the output:\n%s", out.String())
	}
	sec, ok := wfGet[corev1.Secret](w, mtIslandNamespace, "secrets", mtIslandRedisName)
	if !ok || string(sec.Data["users.acl"]) != wfACL {
		t.Fatalf("island-redis Secret %+v", sec.Data)
	}
	pod, _ := wfGetApplied(w, "island/island-redis")
	if !strings.Contains(pod, "docker.io/library/redis:8.12.1-alpine") || strings.Contains(pod, "persistentVolumeClaim") || strings.Contains(pod, "hostPath") {
		t.Fatalf("island-redis pod:\n%s", pod)
	}
}

// island.forward-auth: a basic-auth host keeps its Sofia users. start
// reads the Sofia Secret and writes Secret island-proxy-auth before
// island-proxy, and the hash never reaches the output.
func TestMaintenanceStart_IslandForwardAuth_BasicAuthFromSofia(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := mtStart(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	sec, ok := wfGet[corev1.Secret](w, mtIslandNamespace, "secrets", mtIslandProxyAuth)
	if !ok || string(sec.Data["vaultwarden."+wfBasicAuthSecret]) != "alice "+wfBcrypt+"\n" {
		t.Fatalf("island-proxy-auth %+v", sec.Data)
	}
	wfAssertOrder(t, w.log, "apply Secret island/island-proxy-auth", "apply Pod island/island-proxy")
	cm, _ := wfGet[corev1.ConfigMap](w, mtIslandNamespace, "configmaps", mtIslandProxyName)
	if !strings.Contains(cm.Data["Caddyfile"], "import /etc/island-auth/vaultwarden."+wfBasicAuthSecret) || strings.Contains(cm.Data["Caddyfile"], wfBcrypt) {
		t.Fatalf("Caddyfile:\n%s", cm.Data["Caddyfile"])
	}
	if strings.Contains(out.String(), wfBcrypt) {
		t.Fatalf("the hash reached the output:\n%s", out.String())
	}
}

// island.authentik-no-worker: only the server's Twin runs; the worker is
// never copied, scaled or touched.
func TestMaintenanceStart_IslandAuthentikNoWorker(t *testing.T) {
	w := newWfWorld(t)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	wfNone(t, w.log, "goauthentik-worker-twin")
	wfNone(t, w.log, "outpost-twin")
}

// island.authentik-no-worker: the Sofia worker stops with the server,
// before the copy, so its writes and the tasks it runs from then on are
// not lost or run twice when end swaps the Island copy in. Its replicas
// are recorded, and end starts it again after the server.
func TestMaintenanceStart_IslandAuthentikNoWorker_SofiaWorkerStopsBeforeCopy(t *testing.T) {
	w := newWfWorld(t)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "scale authentik/goauthentik-worker 0", "scale authentik/goauthentik-server 0", "apply Pod authentik/mt-job-copy-db-authentik")
	if got := w.markerState.Window.Apps["authentik/goauthentik-server"].Stopped; got["authentik/goauthentik-worker"] != 1 || len(got) != 1 {
		t.Fatalf("stopped %v", got)
	}
}

// tier.placement: a Twin the scheduler leaves Pending does not stop start.
// It is saved and printed, and the gates skip its hosts.
func TestMaintenanceStart_TierPlacement_ReportsPendingAndSkipsGates(t *testing.T) {
	w := newWfWorld(t)
	w.pending["learn/learn-twin"] = true
	w.codes["learn.viktorbarzin.me"] = 502
	var out bytes.Buffer
	if err := mtStart(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	if !strings.Contains(out.String(), "Pending Twins: learn/learn") || !strings.HasSuffix(out.String(), "R730 safe to shut down\n") {
		t.Fatalf("output:\n%s", out.String())
	}
	if got := w.markerState.Window.Pending; strings.Join(got, ",") != "learn/learn" {
		t.Fatalf("saved Pending %v", got)
	}
	wfNone(t, w.all, "Host: learn.viktorbarzin.me")
	wfNone(t, w.all, "public GET https://learn.viktorbarzin.me/")
	if strings.Contains(out.String(), "placement") && strings.Contains(out.String(), "learn/learn") && strings.Count(out.String(), "Pending Twins") != 1 {
		t.Fatalf("output:\n%s", out.String())
	}
}

// move.partial-host: a moved host whose "/" stays answers 503 there, so
// the gates do not probe it; a host with a moved "/" is probed as before.
func TestMaintenanceStart_MovePartialHost_GatesSkipClosedRoot(t *testing.T) {
	route := func(host, path string) mtRoute {
		return mtRoute{Host: host, Path: path, Tunnel: "sof", Auth: mtAuthAnonymous, Service: "s", ServicePort: 80}
	}
	s := &mtSession{win: &mtWindow{}, moved: []mtApp{
		{Namespace: "stremio", Deployment: "stremio-setup", Routes: []mtRoute{route("stremio.viktorbarzin.me", "/setup")},
			Closed: []mtRoute{route("stremio.viktorbarzin.me", "")}},
		{Namespace: "kms", Deployment: "kms-diag", Routes: []mtRoute{route("kms.viktorbarzin.me", "/diag")}},
		{Namespace: "learn", Deployment: "learn", Routes: []mtRoute{route("pages.viktorbarzin.me", "/")},
			Closed: []mtRoute{route("pages.viktorbarzin.me", "/_state/")}},
	}}
	var got []string
	for _, h := range s.gateHosts() {
		got = append(got, h.Host)
	}
	if strings.Join(got, ",") != "kms.viktorbarzin.me,pages.viktorbarzin.me" {
		t.Fatalf("move.partial-host: gate hosts %v", got)
	}
}

// tier.placement: a Twin whose pod a quota refuses fails its step at once,
// quoting the reason, instead of waiting out the timeout.
func TestMaintenanceStart_TierPlacement_QuotaFailsFast(t *testing.T) {
	w := newWfWorld(t)
	w.quota["vaultwarden/vaultwarden-twin"] = `pods "vaultwarden-twin-abc" is forbidden: exceeded quota: tier-quota, requested: requests.memory=512Mi`
	before := w.now
	err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
	if err == nil || !strings.Contains(err.Error(), "step twin (vaultwarden/vaultwarden)") || !strings.Contains(err.Error(), "FailedCreate: pods \"vaultwarden-twin-abc\" is forbidden: exceeded quota") {
		t.Fatalf("err = %v", err)
	}
	if w.now.Sub(before) > time.Minute {
		t.Fatalf("start waited %s before failing", w.now.Sub(before))
	}
	wfNone(t, w.log, "apply Deployment learn/learn-twin")
}

// Gates: a forward-auth host must send a visitor to sign in, even with a
// forged X-Authentik-Username header (US5.3).
func TestMaintenanceStart_IslandForwardAuth_GateNeedsSignInRedirect(t *testing.T) {
	for _, tc := range []struct {
		name string
		edit func(*wfWorld)
		want string
	}{
		{"forged header passes", func(w *wfWorld) { w.forged["learn.viktorbarzin.me"] = 200 }, "learn.viktorbarzin.me/ with a forged X-Authentik-Username answered 200"},
		{"no sign-in redirect", func(w *wfWorld) { w.codes["learn.viktorbarzin.me"] = 200 }, "learn.viktorbarzin.me/ answered 200"},
		{"redirect elsewhere", func(w *wfWorld) { w.redirects["learn.viktorbarzin.me"] = "https://example.com/" }, `to "https://example.com/", want 302 to Authentik sign-in`},
		{"authentik not ready", func(w *wfWorld) { w.codes["authentik.viktorbarzin.me"] = 503 }, "authentik.viktorbarzin.me/-/health/ready/ answered 503"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := newWfWorld(t)
			tc.edit(w)
			err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
			if err == nil || !strings.Contains(err.Error(), "step local-gate (window)") || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("err = %v", err)
			}
			wfNone(t, w.log, "scale cloudflared/cloudflared 0")
		})
	}
}

// start.resumable: a resumed start uses the moved set saved at the first
// run and never plans again, even when the cluster would now give another
// set.
func TestMaintenanceStart_StartResumable_UsesRecordedSet(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	env := w.env(&out)
	w.fail = func(call string) error {
		if strings.Contains(call, "apply Deployment vaultwarden/vaultwarden-twin") {
			return errors.New("apiserver: timeout")
		}
		return nil
	}
	if err := mtStart(context.Background(), env); err == nil {
		t.Fatal("start passed")
	}
	w.fail = nil
	w.log, w.all = nil, nil
	env.Plan = func(context.Context) (mtCheckReport, error) {
		t.Fatal("a resumed start planned again")
		return mtCheckReport{}, nil
	}
	var asked []string
	env.Twins = func(_ context.Context, _ mtList, apps []mtApp) (map[string]mtTwin, []mtBlocker, error) {
		all := wfTwins()
		out := map[string]mtTwin{}
		for _, a := range apps {
			asked = append(asked, a.key())
			out[a.key()] = all[a.key()]
		}
		return out, nil, nil
	}
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("resumed start: %v\n%s", err, wfDump(w.log))
	}
	if strings.Join(asked, ",") != "authentik/goauthentik-server,tatkovagradina/tatkovagradina,vaultwarden/vaultwarden,learn/learn" {
		t.Fatalf("Twins built for %v", asked)
	}
	wfNone(t, w.log, "scale tatkovagradina/tatkovagradina 0")
	wfAssertOrder(t, w.log, "apply Deployment vaultwarden/vaultwarden-twin", "apply Deployment learn/learn-twin")
}

// The unlisted probe must stay in Sofia; a probe on a moved host refuses
// start before any write.
func TestMaintenanceStart_RefusesMovedProbeHost(t *testing.T) {
	w := newWfWorld(t)
	env := w.env(&bytes.Buffer{})
	env.List.Precision.UnlistedProbe = "https://learn.viktorbarzin.me/"
	env.Plan = func(context.Context) (mtCheckReport, error) { return w.wfPlan(env.List), nil }
	err := mtStart(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "unlisted_probe https://learn.viktorbarzin.me/ is on host learn.viktorbarzin.me, which learn/learn moves") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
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
	wfAssertOrder(t, w.all, "preflight", "marker set")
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
		"apply Pod island/island-postgres", "apply Pod island/island-proxy", "apply Secret tatkovagradina/tatkovagradina-db-creds-twin",
		"scale tatkovagradina/tatkovagradina 0", "mt-job-copy-db", `CREATE DATABASE "tatkovagradina"`,
		"apply Deployment authentik/goauthentik-server-twin",
	} {
		wfNone(t, w.log, earlier)
	}
	wfAssertOrder(t, w.log, "/garage key import", "apply Deployment tatkovagradina/tatkovagradina-twin", "apply Deployment vaultwarden/vaultwarden-twin", "scale cloudflared/cloudflared 0")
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
	env.Plan = func(context.Context) (mtCheckReport, error) {
		return mtCheckReport{}, errors.New("read the cluster: timeout")
	}
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "preflight") {
		t.Fatalf("err = %v", err)
	}
	if len(w.log) != 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

func TestMaintenanceStart_PlanBlockersRefuse(t *testing.T) {
	w := newWfWorld(t)
	w.planBlockers = []mtBlocker{{App: mtWindowScope, Reason: "namespace island does not exist"}}
	err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
	if err == nil || !strings.Contains(err.Error(), "1 blocker(s)") || !strings.Contains(err.Error(), "namespace island") {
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
	wfNone(t, w.log, `COMMENT ON DATABASE "tatkovagradina"`)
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
		if o, err := mtWindowArgs("start", []string{a}); err != nil || !o.Help {
			t.Errorf("%s: help=%v err=%v", a, o.Help, err)
		}
	}
	for _, a := range []string{"--force", "now", "-x", "--despite-users"} {
		if _, err := mtWindowArgs("end", []string{a}); err == nil || !strings.Contains(err.Error(), "unknown argument") {
			t.Errorf("%s: err=%v", a, err)
		}
	}
	if o, err := mtWindowArgs("abort", nil); err != nil || o.Help {
		t.Errorf("no args: help=%v err=%v", o.Help, err)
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

// start.order (local-gate, public-gate): a moved host passes with any
// answer from 100 to 499. An API answers 404 at "/", a forward-auth host
// 302, and www.tatkovagradina.com a 301 from the Cloudflare edge.
func TestMaintenanceStart_StartOrder_GatesAcceptAnyAnswerBelow500(t *testing.T) {
	w := newWfWorld(t)
	w.codes["www.tatkovagradina.com"] = 301
	w.codes["vaultwarden.viktorbarzin.me"] = 404
	var out bytes.Buffer
	if err := mtStart(context.Background(), w.env(&out)); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	if !strings.HasSuffix(out.String(), "R730 safe to shut down\n") {
		t.Fatalf("output:\n%s", out.String())
	}
}

// start.order (local-gate): no answer or a 5xx fails; the unlisted probe
// stays strict at 200.
func TestMaintenanceStart_StartOrder_GatesRefuse5xxAndProbeNot200(t *testing.T) {
	for _, tc := range []struct {
		name  string
		codes map[string]int
		want  string
	}{
		{"host 502", map[string]int{"vaultwarden.viktorbarzin.me": 502}, "vaultwarden.viktorbarzin.me/ answered 502"},
		{"no answer", map[string]int{"tatkovagradina.com": 0}, "tatkovagradina.com/: no HTTP answer"},
		{"unlisted probe redirects", map[string]int{"pages.viktorbarzin.me": 301}, "pages.viktorbarzin.me/assets/page.css answered 301, want 200"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			w := newWfWorld(t)
			for h, c := range tc.codes {
				w.codes[h] = c
			}
			err := mtStart(context.Background(), w.env(&bytes.Buffer{}))
			if err == nil || !strings.Contains(err.Error(), "step local-gate (window)") || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("err = %v", err)
			}
			wfNone(t, w.log, "scale cloudflared/cloudflared 0")
		})
	}
	if got := mtJudge(mtProbe{what: "a", code: 404}); got != "" {
		t.Fatalf("404 judged %q", got)
	}
	if got := mtJudge(mtProbe{what: "d", err: errors.New("timeout")}); got != "d: timeout" {
		t.Fatalf("error judged %q", got)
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

// db.round-trip: a database the round trip would change refuses start
// before any write. The island restore runs as the owner, and end swaps in a
// database made with a plain CREATE DATABASE, so grants to other roles,
// objects of other owners, extensions, a database ACL or setting, and a
// database comment would fail the copy or be lost on the way back.
func TestMaintenanceStart_DBRoundTrip_DBPreflightRefuses(t *testing.T) {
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

// db.round-trip: the preflight query reads only, and asks about every
// part of a database that pg_dump without --create leaves out or that a
// non-superuser restore cannot make.
func TestMaintenanceStart_DBRoundTrip_DBPreflightSQL(t *testing.T) {
	sql := mtDBPreflightSQL("tatkovagradina")
	for _, want := range []string{mtDBPreflightTag, "pg_extension", "aclexplode", "pg_default_acl", "deptype = 'e'", "datdba", "shobj_description", "relowner", "proowner", "nspowner", "typowner", "'tatkovagradina'"} {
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
	if r := w.markerState.Window.Apps["vaultwarden/vaultwarden"].Reached; r != "cleanup-app" { // end runs in reverse: learn, vaultwarden, then the shop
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

// db.round-trip: the frame carries what the owner's dump and
// restore cannot. start reads it from the Sofia database and applies it
// on the Island as postgres before the copy job; the job skips the
// extension entries, which the frame made.
func TestMaintenanceStart_DBRoundTrip_FrameBeforeCopy(t *testing.T) {
	w := newWfWorld(t)
	w.dbFrame = map[string]string{"sofia/tatkovagradina": `["role", "shop_grafana"]
["extension", "pg_trgm", "public", "1.6"]
["setting", "", "jit", "off"]
["setting", "tatkovagradina", "work_mem", "64MB"]
["database-acl"]
["database-grant", "", "CONNECT", "false"]
["database-grant", "shop_grafana", "CONNECT", "false"]
`}
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	island := "exec island/island-postgres: psql -X -h /tmp -U postgres -d "
	wfAssertOrder(t, w.log,
		island+`postgres -v ON_ERROR_STOP=1 -tA <<< DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'shop_grafana') THEN CREATE ROLE "shop_grafana" NOLOGIN; END IF; END$$;
ALTER DATABASE "tatkovagradina" SET "jit" TO 'off';
ALTER ROLE "tatkovagradina" IN DATABASE "tatkovagradina" SET "work_mem" TO '64MB';
REVOKE ALL ON DATABASE "tatkovagradina" FROM PUBLIC;
GRANT CONNECT ON DATABASE "tatkovagradina" TO PUBLIC;
GRANT CONNECT ON DATABASE "tatkovagradina" TO "shop_grafana";`,
		island+`tatkovagradina -v ON_ERROR_STOP=1 -tA <<< CREATE EXTENSION IF NOT EXISTS "pg_trgm" WITH SCHEMA "public" VERSION '1.6';`,
		"apply Pod tatkovagradina/mt-job-copy-db-tatkovagradina")
	job, ok := wfGetApplied(w, "tatkovagradina/mt-job-copy-db-tatkovagradina")
	if !ok {
		t.Fatal("no copy job")
	}
	for _, want := range []string{"pg_dump -Fc", "-f /work/db.dump", "sed -E '/ (EXTENSION - |COMMENT - EXTENSION )/d'", "pg_restore --exit-on-error -L /work/db.list", "emptyDir"} {
		if !strings.Contains(job, want) {
			t.Errorf("copy job lacks %q:\n%s", want, job)
		}
	}
}

// A list-valued setting keeps its stored quoting; any other value is one
// literal.
func TestMaintenanceDBFrame_SettingQuoting(t *testing.T) {
	f, err := mtParseDBFrame(`["setting", "", "search_path", "\"$user\", public, app"]
["setting", "", "TimeZone", "Europe/London"]
`)
	if err != nil {
		t.Fatal(err)
	}
	want := `ALTER DATABASE "d" SET "search_path" TO "$user", public, app;
ALTER DATABASE "d" SET "TimeZone" TO 'Europe/London';
`
	if got := f.clusterSQL("d"); got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
	if _, err := mtParseDBFrame(`["grant", "x"]`); err == nil {
		t.Fatal("an unknown row kind parsed")
	}
}
