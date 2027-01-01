package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
)

// Tests for `homelab maintenance check` (check.read-only, check.reports-set
// and acceptance scenarios 1 to 5 of user story 1).

// mtCountingSizes counts the Prometheus queries check makes.
type mtCountingSizes struct {
	inner mtDBSizes
	calls int
}

func (c *mtCountingSizes) sizes(ctx context.Context) (map[string]int64, error) {
	c.calls++
	return c.inner(ctx)
}

// mtCheckFixture is today's cluster: the fixture apps, both tunnels, no
// Precision, no island namespace or PriorityClasses, no plug chosen.
func mtCheckFixture(t *testing.T) (mtCheckEnv, *fakeMtKube, *fakeMtHA, *fakeMtMarker) {
	t.Helper()
	kube := mtFixtureKube(t)
	ha := &fakeMtHA{states: map[string]string{}}
	marker := &fakeMtMarker{}
	env := mtCheckEnv{list: mtFixtureList(t), kube: kube, marker: marker, ha: ha, resolve: publicResolver().resolve, sizes: mtFixtureSizes(t)}
	return env, kube, ha, marker
}

// mtReady adds the parts the other stages build, so only the named gap is left.
func mtReady(t *testing.T, env *mtCheckEnv, kube *fakeMtKube, ha *fakeMtHA) {
	t.Helper()
	env.list.Precision.PlugEntity = "switch.precision"
	ha.states["switch.precision"] = "off"
	kube.put("", "nodes", "dell-worker", []byte(`{"metadata":{"name":"dell-worker"},"spec":{"taints":[{"key":"node-role.viktorbarzin.me/opportunistic","value":"true","effect":"NoSchedule"}]},
		"status":{"addresses":[{"type":"InternalIP","address":"192.168.8.20"}],"conditions":[{"type":"Ready","status":"True"}]}}`))
	kube.put("", "namespaces", "island", []byte(`{"metadata":{"name":"island"}}`))
}

func mtRunCheck(t *testing.T, env mtCheckEnv) (mtCheckReport, string) {
	t.Helper()
	rep, err := mtCheck(context.Background(), env)
	if err != nil {
		t.Fatal(err)
	}
	var buf bytes.Buffer
	if err := mtRenderCheck(&buf, rep); err != nil {
		t.Fatal(err)
	}
	return rep, buf.String()
}

func mtWantCheckBlocker(t *testing.T, blockers []mtBlocker, want string) {
	t.Helper()
	for _, b := range blockers {
		if strings.Contains(b.Reason, want) {
			return
		}
	}
	t.Fatalf("no blocker mentions %q; got %+v", want, blockers)
}

// User story 1 scenario 4 and outcome.check-set: today only the Precision
// and what Stage 3 adds block; no app is a blocker.
func TestMaintenance_checkReadOnly_onlyThePrecisionBlocksToday(t *testing.T) {
	env, _, _, _ := mtCheckFixture(t)
	rep, out := mtRunCheck(t, env)
	if len(rep.Apps) != len(rep.Set.Moved) || len(rep.Apps) != 14 {
		t.Fatalf("apps %d moved %d", len(rep.Apps), len(rep.Set.Moved))
	}
	for _, b := range rep.Blockers {
		if b.App != mtWindowScope {
			t.Fatalf("check.read-only: app blocker %+v\n%s", b, out)
		}
	}
	for _, want := range []string{"plug", "node dell-worker is not in the cluster", "namespace island"} {
		mtWantCheckBlocker(t, rep.Blockers, want)
	}
	if len(rep.Blockers) != 3 {
		t.Fatalf("blockers %+v", rep.Blockers)
	}
}

// check.read-only: no writes anywhere, and exactly one database size query.
func TestMaintenance_checkReadOnly_noWritesAndOneSizeQuery(t *testing.T) {
	env, kube, _, marker := mtCheckFixture(t)
	ha := &fakeMtHA{states: map[string]string{"switch.precision": "off"}}
	env.ha = ha
	env.list.Precision.PlugEntity = "switch.precision"
	counter := &mtCountingSizes{inner: env.sizes}
	env.sizes = counter.sizes
	mtRunCheck(t, env)
	if len(kube.writes) != 0 {
		t.Fatalf("check.read-only: kube writes %v", kube.writes)
	}
	if len(ha.calls) != 0 {
		t.Fatalf("check.read-only: HA calls %v", ha.calls)
	}
	if len(marker.writes) != 0 {
		t.Fatalf("check.read-only: marker writes %v", marker.writes)
	}
	if counter.calls != 1 {
		t.Fatalf("check.read-only: %d database size queries, want 1", counter.calls)
	}
	gets := 0
	for _, c := range kube.calls {
		if strings.HasPrefix(c, "get ") && !strings.HasPrefix(c, "get /") {
			gets++
		}
	}
	if gets != 0 {
		t.Fatalf("check.read-only: check read namespaced objects one by one instead of from the snapshot: %v", kube.calls)
	}
}

func TestMaintenance_checkReadOnly_readyClusterHasNoBlockers(t *testing.T) {
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("blockers %+v", rep.Blockers)
	}
	if !strings.Contains(out, "No blockers") {
		t.Fatalf("output:\n%s", out)
	}
}

// check.reports-set: the moved set with restart group and memory, each Twin with its
// copies, and each stay with its reason.
func TestMaintenance_checkReportsSet_printsSetTwinsAndStays(t *testing.T) {
	env, _, _, _ := mtCheckFixture(t)
	_, out := mtRunCheck(t, env)
	for _, want := range []string{
		"Moved set: 14 Deployments, 4.2 GiB of memory (the Precision has 48 GB)",
		"GROUP          MOVED APP",
		"no group       vaultwarden/vaultwarden        512.0 MiB  vaultwarden.viktorbarzin.me",
		"1-critical     ledger/ledger",
		"2-user-facing  orders/mailer                  128.0 MiB  -",
		"kind: Deployment", "name: vaultwarden-twin", "name: tatkovagradina-twin", "name: goauthentik-server-twin",
		"== orders/api (2-user-facing) ==",
		"database tatkovagradina (owner tatkovagradina, password from Secret tatkovagradina-db-creds-twin key DB_PASSWORD)",
		"database orders (owner orders, password from Secret orders-db-twin key url)",
		"database authentik (owner authentik, password from Secret goauthentik-twin key AUTHENTIK_POSTGRESQL__PASSWORD)",
		"PVC vaultwarden-data-encrypted -> vaultwarden-data-encrypted-twin (1Gi, local-path)",
		"bucket tatkovagradina (100.4 MiB)",
		"tatkovagradina-bucket-twin: S3_ACCESS_KEY_ID, S3_BUCKET, S3_ENDPOINT, S3_REGION, S3_SECRET_ACCESS_KEY",
		"vaultwarden-secrets-twin: smtp_password",
		"CronJobs suspended for the window: plotting-book-backup",
		"Note: loses these Absent services during a window: glitchtip.glitchtip, listmonk.tatkovagradina",
		"Staying:\n  namespace authentik: only the server moves",
		"  namespace kube-system: platform",
		"  namespace p-demo: Cloud Project namespace",
		"  bigdata/bigdata: database bigdata uses 2.0 GiB, over 1 GiB",
		"  orders/worker: env QUEUE_URL (container worker) calls moved sibling Service cache.orders",
		"  pages/sync: volume data is NFS",
		"  stremio/stremio: container stremio asks for nvidia.com/gpu, which the Precision does not run",
		"Note: island-proxy answers 503 on these paths, whose Deployments stay: stremio.viktorbarzin.me/\n",
		"Note: island-proxy answers 503 on these paths, whose Deployments stay: pages.viktorbarzin.me/_state, pages.viktorbarzin.me/sync",
		"Blockers (3)",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("check.reports-set: output lacks %q", want)
		}
	}
	// move.partial-host: the host moves with pages/web; no stay blames it.
	if strings.Contains(out, "shares host") {
		t.Error("move.partial-host: a shared host keeps no Deployment in Sofia")
	}
	// check.read-only: an inline env value is not printed either; it may
	// be a token written in plain text.
	if strings.Contains(out, "fake-inline-api-key-1234") {
		t.Error("check.read-only: output shows the inline value of env LEDGER_API_KEY")
	}
	if !strings.Contains(out, "name: LEDGER_API_KEY") {
		t.Error("check.reports-set: the Twin still names its env variables")
	}
	if strings.Index(out, "  namespace p-demo") > strings.Index(out, "  bigdata/bigdata") {
		t.Error("check.reports-set: namespaces come before Deployments")
	}
	// No Secret value, raw or base64, may appear.
	kube := env.kube.(*fakeMtKube)
	for key, raw := range kube.objects {
		if !strings.Contains(key, "/secrets/") {
			continue
		}
		var s corev1.Secret
		if err := json.Unmarshal(raw, &s); err != nil {
			t.Fatal(err)
		}
		for k, v := range s.Data {
			switch k {
			case "S3_BUCKET", "S3_REGION", "S3_ENDPOINT", "AUTHENTIK_POSTGRESQL__HOST", "AUTHENTIK_POSTGRESQL__NAME", "AUTHENTIK_POSTGRESQL__USER", "AUTHENTIK_POSTGRESQL__PORT", "AUTHENTIK_REDIS__HOST":
				continue // plain config that also names a bucket, a host or a role
			}
			if len(v) < 6 {
				continue
			}
			if strings.Contains(out, string(v)) || strings.Contains(out, base64.StdEncoding.EncodeToString(v)) {
				t.Fatalf("check.read-only: output shows the value of %s key %s", s.Name, k)
			}
		}
	}
	if t.Failed() {
		t.Log(out)
	}
}

func TestMaintenance_checkReadOnly_windowWideBlockers(t *testing.T) {
	cases := []struct {
		name string
		edit func(*mtCheckEnv, *fakeMtKube, *fakeMtHA, *fakeMtMarker)
		want string
	}{
		{"plug not in HA", func(e *mtCheckEnv, _ *fakeMtKube, h *fakeMtHA, _ *fakeMtMarker) {
			delete(h.states, "switch.precision")
		}, "switch.precision"},
		{"marker store missing", func(_ *mtCheckEnv, _ *fakeMtKube, _ *fakeMtHA, m *fakeMtMarker) {
			m.err = errors.New(`marker store missing: no Workers KV namespace titled "maintenance-marker"`)
		}, "marker store missing"},
		{"island namespace missing", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			k.del("", "namespaces", "island")
		}, "namespace island does not exist"},
		{"tunnel secret key missing", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			mtReplaceListItem(t, k, "/secrets?owner!=helm", "tatkovagradina", "tatkovagradina-tunnel", `{"metadata":{"name":"tatkovagradina-tunnel","namespace":"tatkovagradina"},"data":{}}`)
		}, "TUNNEL_TOKEN"},
		{"tunnel deployment missing", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			mtReplaceListItem(t, k, "/deployments", "cloudflared", "cloudflared", "")
		}, "cloudflared/cloudflared"},
		{"an IP allow list beside forward auth", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			mtReplaceListItem(t, k, "/ingresses", "ledger", "ledger", `{"metadata":{"name":"ledger","namespace":"ledger","annotations":{
				"traefik.ingress.kubernetes.io/router.middlewares":"traefik-authentik-forward-auth@kubernetescrd,traefik-local-only@kubernetescrd"}},
				"spec":{"rules":[{"host":"ledger.viktorbarzin.me","http":{"paths":[{"path":"/","pathType":"Prefix","backend":{"service":{"name":"ledger","port":{"number":80}}}}]}}]}}`)
		}, "ledger/ledger: host ledger.viktorbarzin.me path / is behind an IP allow list"},
		{"an unknown forwardAuth guard on a moved route", func(_ *mtCheckEnv, k *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			mtReplaceListItem(t, k, "/middlewares.traefik.io", "traefik", "x402", `{"metadata":{"name":"sso","namespace":"traefik"},"spec":{"forwardAuth":{"address":"http://sso-proxy.acme.svc.cluster.local:8080/check"}}}`)
			mtReplaceListItem(t, k, "/ingresses", "ledger", "ledger", `{"metadata":{"name":"ledger","namespace":"ledger","annotations":{
				"traefik.ingress.kubernetes.io/router.middlewares":"traefik-ai-bot-block@kubernetescrd,turnstile-gate-auth-standard@kubernetescrd,traefik-sso@kubernetescrd"}},
				"spec":{"rules":[{"host":"ledger.viktorbarzin.me","http":{"paths":[{"path":"/","pathType":"Prefix","backend":{"service":{"name":"ledger","port":{"number":80}}}}]}}]}}`)
		}, "ledger/ledger: host ledger.viktorbarzin.me path / is behind Middlewares traefik-sso, which"},
		{"prometheus fails", func(e *mtCheckEnv, _ *fakeMtKube, _ *fakeMtHA, _ *fakeMtMarker) {
			e.sizes = func(context.Context) (map[string]int64, error) { return nil, errors.New("prometheus down") }
		}, "database sizes: prometheus down"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			env, kube, ha, marker := mtCheckFixture(t)
			mtReady(t, &env, kube, ha)
			c.edit(&env, kube, ha, marker)
			rep, _ := mtRunCheck(t, env)
			mtWantCheckBlocker(t, rep.Blockers, c.want)
			for _, b := range rep.Blockers {
				if b.App != mtWindowScope {
					t.Fatalf("check.read-only: only window-scope blockers, got %+v", b)
				}
			}
		})
	}
}

// mtReplaceListItem swaps item ns/name of a cluster-wide list for body, or
// drops it when body is "".
func mtReplaceListItem(t *testing.T, k *fakeMtKube, key, ns, name, body string) {
	t.Helper()
	var l struct {
		Items []json.RawMessage `json:"items"`
	}
	if err := json.Unmarshal(k.lists[key], &l); err != nil {
		t.Fatal(err)
	}
	var out []json.RawMessage
	done := false
	for _, it := range l.Items {
		var m struct {
			Metadata struct{ Name, Namespace string } `json:"metadata"`
		}
		if err := json.Unmarshal(it, &m); err != nil {
			t.Fatal(err)
		}
		if m.Metadata.Namespace == ns && m.Metadata.Name == name {
			done = true
			if body != "" {
				out = append(out, json.RawMessage(body))
			}
			continue
		}
		out = append(out, it)
	}
	if !done {
		t.Fatalf("no item %s in %s", name, key)
	}
	b, err := json.Marshal(map[string]any{"items": out})
	if err != nil {
		t.Fatal(err)
	}
	k.lists[key] = b
}

// User story 1 scenario 3: a Deployment with a database over 1 GiB stays
// with its reason, and check still exits zero when nothing else blocks.
func TestMaintenance_checkReportsSet_stayIsNotABlocker(t *testing.T) {
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("blockers %+v", rep.Blockers)
	}
	if !strings.Contains(out, "bigdata/bigdata: database bigdata uses 2.0 GiB, over 1 GiB") {
		t.Fatalf("output:\n%s", out)
	}
}

func TestMaintenance_checkReadOnly_openWindowIsInformation(t *testing.T) {
	env, kube, ha, marker := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	marker.state = mtMarkerState{VaultActive: true, KVActive: true}
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("an open window is not a blocker: %+v", rep.Blockers)
	}
	if !strings.Contains(out, "window is open") {
		t.Fatalf("output:\n%s", out)
	}
}

// check.read-only: the Precision is off before a window and start wakes it,
// so a joined but not Ready node is a note.
func TestMaintenance_checkReadOnly_precisionNotReadyIsANote(t *testing.T) {
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	kube.put("", "nodes", "dell-worker", []byte(`{"metadata":{"name":"dell-worker"},"status":{"conditions":[{"type":"Ready","status":"Unknown"}]}}`))
	rep, out := mtRunCheck(t, env)
	if len(rep.Blockers) != 0 {
		t.Fatalf("a not Ready Precision is not a blocker: %+v", rep.Blockers)
	}
	if !strings.Contains(out, "Note: node dell-worker is not Ready; start wakes it") {
		t.Fatalf("output:\n%s", out)
	}
}

func TestMaintenance_checkReadOnly_flags(t *testing.T) {
	if help, err := mtParseCheckArgs(nil); help || err != nil {
		t.Fatalf("no args: %v %v", help, err)
	}
	for _, h := range []string{"-h", "--help"} {
		if help, err := mtParseCheckArgs([]string{h}); !help || err != nil {
			t.Fatalf("%s: %v %v", h, help, err)
		}
	}
	for _, bad := range []string{"--force", "x"} {
		if _, err := mtParseCheckArgs([]string{bad}); err == nil {
			t.Fatalf("%s must be an error", bad)
		}
	}
}

// Bare `homelab maintenance` and `homelab maintenance --help` print the five
// verbs and exit 0, so nobody reads `unknown command` as a missing feature.
func TestMaintenance_parentVerb_bareAndHelpListVerbs(t *testing.T) {
	for _, args := range [][]string{nil, {"--help"}, {"-h"}, {"help"}} {
		var out bytes.Buffer
		if err := mtHelp(&out, args); err != nil {
			t.Fatalf("%v: err = %v", args, err)
		}
		for _, verb := range []string{"check", "start", "end", "abort", "purge", "docs/runbooks/maintenance-window.md"} {
			if !strings.Contains(out.String(), verb) {
				t.Fatalf("%v: help has no %q:\n%s", args, verb, out.String())
			}
		}
	}
}

func TestMaintenance_parentVerb_unknownVerbErrs(t *testing.T) {
	var out bytes.Buffer
	err := mtHelp(&out, []string{"list"})
	if err == nil || !strings.Contains(err.Error(), `"list"`) {
		t.Fatalf("err = %v", err)
	}
	if !strings.Contains(out.String(), "check") {
		t.Fatalf("an unknown verb still prints the verbs:\n%s", out.String())
	}
}

func TestMaintenance_parentVerb_dispatchRoutesBareMaintenance(t *testing.T) {
	reg := buildRegistry()
	found := false
	for _, c := range reg {
		if len(c.Path) == 1 && c.Path[0] == "maintenance" {
			found = c.Tier == TierRead
		}
	}
	if !found {
		t.Fatal("no read-tier parent command for `maintenance`")
	}
}

// db.round-trip: check runs start's database preflight, so a database
// that would not survive the round trip blocks the window in check, not
// only in start.
func TestMaintenance_checkBlocksDatabaseRoundTrip(t *testing.T) {
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	kube.sofiaPsql["authentik"] = "database setting for role x: jit=off\n"
	rep, _ := mtRunCheck(t, env)
	want := "database round trip: authentik/goauthentik-server: database authentik: database setting for role x: jit=off"
	for _, b := range rep.Blockers {
		if b.Reason == want {
			return
		}
	}
	t.Fatalf("blockers %v lack %q", rep.Blockers, want)
}

// check.fits: a trial Twin requests only cpu 10m and memory 32Mi
// (drill.trial), so no trial shows the moved set overflowing the
// Precision. check notes when the Twins' summed requests exceed the
// node's allocatable, without blocking: start still opens the window and
// the scheduler places Twins by restart group (tier.placement). It says
// nothing when they fit.
func TestMaintenance_checkNotesTwinsThatDoNotFit(t *testing.T) {
	node := func(cpu, mem string) []byte {
		return []byte(`{"metadata":{"name":"dell-worker"},"status":{"allocatable":{"cpu":"` + cpu + `","memory":"` + mem + `"},"conditions":[{"type":"Ready","status":"True"}]}}`)
	}
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	kube.put("", "nodes", "dell-worker", node("50m", "1Mi"))
	rep, _ := mtRunCheck(t, env)
	for _, want := range []string{"request cpu ", "request memory "} {
		if !slices.ContainsFunc(rep.Info, func(i string) bool { return strings.Contains(i, want) }) {
			t.Fatalf("check.fits: notes %v lack %q", rep.Info, want)
		}
	}
	for _, b := range rep.Blockers {
		if strings.Contains(b.Reason, "allocatable") {
			t.Fatalf("check.fits: blocker %q; an overcommit must not stop start (tier.placement)", b.Reason)
		}
	}

	env, kube, ha, _ = mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	kube.put("", "nodes", "dell-worker", node("64", "256Gi"))
	rep, _ = mtRunCheck(t, env)
	for _, i := range rep.Info {
		if strings.Contains(i, "allocatable") {
			t.Fatalf("check.fits: note %q for a set that fits", i)
		}
	}
}
