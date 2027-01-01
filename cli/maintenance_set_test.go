package main

import (
	"context"
	"slices"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
)

// Tests for the moved-set walk over testdata/maintenance: the two
// captured apps, cluster.yaml and the committed list. Names carry the spec
// 005 IDs move.default, move.rules, move.siblings, move.sibling-names and
// start.db-order.

func mtMovedKeys(set mtMovedSet) []string {
	var out []string
	for _, a := range set.Moved {
		out = append(out, a.key())
	}
	return out
}

func mtMovedApp(t *testing.T, set mtMovedSet, key string) mtApp {
	t.Helper()
	for _, a := range set.Moved {
		if a.key() == key {
			return a
		}
	}
	t.Fatalf("%s does not move; stays: %s", key, mtStayReason(set, key))
	return mtApp{}
}

// mtStayReason is the reason key stays: its own, or its namespace's.
func mtStayReason(set mtMovedSet, key string) string {
	ns, name, _ := strings.Cut(key, "/")
	reason := ""
	for _, s := range set.Stays {
		switch {
		case s.Namespace == ns && s.Deployment == name:
			return s.Reason
		case s.Namespace == ns && s.Deployment == "":
			reason = s.Reason
		}
	}
	return reason
}

func mtWantStay(t *testing.T, set mtMovedSet, key, want string) {
	t.Helper()
	if slices.Contains(mtMovedKeys(set), key) {
		t.Fatalf("%s moves; want it to stay with %q", key, want)
	}
	if r := mtStayReason(set, key); !strings.Contains(r, want) {
		t.Fatalf("%s stays with %q, want %q", key, r, want)
	}
}

// move.default: every Deployment outside the excluded and platform
// namespaces moves when it passes the rules, a worker with no Service too.
func TestMaintenance_moveDefault_fixtureMovedSet(t *testing.T) {
	set := mtFixtureSet(t)
	want := []string{
		"authentik/goauthentik-server",
		"ledger/ledger",
		"orders/api", "orders/cache", "orders/mailer",
		"stremio/cinemeta-proxy", "stremio/stremio-setup",
		"irapp/client", "irapp/irapp",
		"pages/web",
		"plotting-book/plotting-book",
		"tatkovagradina/tatkovagradina",
		"vaultwarden/vaultwarden",
		"wifi/wifi",
	}
	if got := strings.Join(mtMovedKeys(set), ","); got != strings.Join(want, ",") {
		t.Fatalf("move.default: moved %s\nwant  %s\nstays %+v", got, strings.Join(want, ","), set.Stays)
	}
}

// list.excludes and move.default: platform, excluded and Cloud namespaces
// stay once each with their reason; one excluded Deployment stays while
// its sibling moves; a tunnel connector stays.
func TestMaintenance_moveDefault_excludedNamespacesStayOnce(t *testing.T) {
	set := mtFixtureSet(t)
	count := map[string]int{}
	for _, s := range set.Stays {
		if s.Deployment == "" {
			count[s.Namespace]++
		}
	}
	for ns, want := range map[string]string{
		"kube-system": "platform",
		"echo":        "a Sofia helper",
		"p-demo":      "Cloud Project namespace",
		"authentik":   "only the server moves",
		"cloudflared": "platform",
	} {
		if count[ns] != 1 {
			t.Errorf("list.excludes: namespace %s listed %d times", ns, count[ns])
		}
		mtWantStay(t, set, ns+"/x", want)
	}
	mtWantStay(t, set, "authentik/goauthentik-worker", "only the server moves")
	mtWantStay(t, set, "wifi/wifi-proxy", "excluded: reached through a MetalLB address")
	mtWantStay(t, set, "tatkovagradina/cloudflared", "connector of tunnel com")
	// Namespace stays come first, then Deployments, each sorted.
	seenDeploy := false
	for _, s := range set.Stays {
		if s.Deployment != "" {
			seenDeploy = true
		} else if seenDeploy {
			t.Fatalf("check.reports-set: namespace stay %s after a Deployment stay", s.Namespace)
		}
	}
}

// move.rules: NFS, MySQL and a database over 1 GiB keep a Deployment in
// Sofia. A 1Gi PVC and a 1 GiB database pass.
func TestMaintenance_moveRules_fixtureStays(t *testing.T) {
	set := mtFixtureSet(t)
	mtWantStay(t, set, "pages/sync", "volume data is NFS")
	mtWantStay(t, set, "tatkovagradina/listmonk", "PVC listmonk-uploads is on NFS storage class nfs-pve")
	mtWantStay(t, set, "blogsql/blog", "uses MySQL")
	mtWantStay(t, set, "bigdata/bigdata", "database bigdata uses 2.0 GiB, over 1 GiB")
	mtMovedApp(t, set, "vaultwarden/vaultwarden") // its PVC is exactly 1Gi
	mtMovedApp(t, set, "orders/api")              // its database is exactly 1 GiB
}

// move.partial-host: pages/web moves although pages/sync and
// pages-state/state, on the same host, stay on NFS. The staying paths ride
// on the moved app as Closed routes, so island-proxy answers 503 on them.
// pages/web names its own host, which moves with it, so that name keeps it
// in Sofia no more than the shared host does.
func TestMaintenance_movePartialHost_sharedHostMovesAndClosesStayingPaths(t *testing.T) {
	set := mtFixtureSet(t)
	mtWantStay(t, set, "pages/sync", "volume data is NFS")
	mtWantStay(t, set, "pages-state/state", "volume state is NFS")
	web := mtMovedApp(t, set, "pages/web")
	if len(web.Routes) != 1 || web.Routes[0].Path != "/" {
		t.Fatalf("move.partial-host: web routes %+v", web.Routes)
	}
	var closed []string
	for _, c := range web.Closed {
		if c.Host != "pages.viktorbarzin.me" || c.Tunnel != "sof" {
			t.Fatalf("move.partial-host: closed route %+v", c)
		}
		closed = append(closed, c.Path+" "+c.Service)
	}
	if got := strings.Join(closed, ","); got != "/_state state,/sync sync" {
		t.Fatalf("move.partial-host: web closes %q, want the staying paths /_state and /sync", got)
	}
	if slices.Contains(web.Absent, "pages.viktorbarzin.me") {
		t.Fatalf("move.partial-host: web's own host moves; it is not absent: %v", web.Absent)
	}
	for _, a := range set.Moved {
		if a.key() != "pages/web" && a.key() != "stremio/stremio-setup" && len(a.Closed) > 0 {
			t.Fatalf("move.partial-host: %s shares no host with a stayer, yet closes %+v", a.key(), a.Closed)
		}
	}
}

// move.rules: a Deployment Sofia holds at 0 replicas without Sablier is
// switched off, so it stays; one Sablier parks at 0 still moves.
func TestMaintenance_moveRules_switchedOffStays(t *testing.T) {
	zero := int32(0)
	set := func(key string, sablier bool) func(*mtSetEnv, *fakeMtKube) {
		return func(e *mtSetEnv, _ *fakeMtKube) {
			for i, d := range e.snap.Deployments {
				if d.Namespace+"/"+d.Name != key {
					continue
				}
				e.snap.Deployments[i].Spec.Replicas = &zero
				labels := map[string]string{}
				for k, v := range d.Labels {
					labels[k] = v
				}
				delete(labels, mtSablierEnable)
				if sablier {
					labels[mtSablierEnable] = "true"
				}
				e.snap.Deployments[i].Labels = labels
			}
		}
	}
	w := mtWalkWith(t, set("orders/mailer", false))
	mtWantStay(t, w.Set, "orders/mailer", "Sofia holds it at 0 replicas without sablier.enable")
	w = mtWalkWith(t, set("orders/mailer", true))
	mtMovedApp(t, w.Set, "orders/mailer")
}

func mtWalkWith(t *testing.T, edit func(*mtSetEnv, *fakeMtKube)) mtWalkResult {
	t.Helper()
	l := mtFixtureList(t)
	kube := mtFixtureKube(t)
	snap := mtFixtureSnapshot(t, kube, l)
	sizes, err := mtFixtureSizes(t)(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	env := mtSetEnv{list: l, snap: snap, sizes: sizes, kube: kube, resolve: publicResolver().resolve}
	edit(&env, kube)
	w, err := mtWalkSet(context.Background(), env)
	if err != nil {
		t.Fatal(err)
	}
	return w
}

func TestMaintenance_moveRules_dataLimits(t *testing.T) {
	cases := []struct {
		name, key, want string
		edit            func(*mtSetEnv, *fakeMtKube)
	}{
		{"database missing", "ledger/ledger", "database ledger does not exist on the shared Postgres", func(e *mtSetEnv, _ *fakeMtKube) {
			delete(e.sizes, "ledger")
		}},
		{"database sizes unknown", "ledger/ledger", "the Prometheus query failed", func(e *mtSetEnv, _ *fakeMtKube) {
			e.sizes = nil
		}},
		{"database one byte over", "orders/api", "over 1 GiB", func(e *mtSetEnv, _ *fakeMtKube) {
			e.sizes["orders"] = 1<<30 + 1
		}},
		{"bucket over 1 GiB", "tatkovagradina/tatkovagradina", "bucket tatkovagradina uses 2.0 GiB, over 1 GiB", func(_ *mtSetEnv, k *fakeMtKube) {
			k.execs["garage/deploy/garage//garage bucket info tatkovagradina"] = "Size:            2.1 GB (2.0 GiB)\n"
		}},
		{"PVC over 1Gi", "vaultwarden/vaultwarden", "requests 2Gi, over 1Gi", func(e *mtSetEnv, _ *fakeMtKube) {
			for i, p := range e.snap.PVCs {
				if p.Name == "vaultwarden-data-encrypted" {
					e.snap.PVCs[i].Spec.Resources.Requests[corev1.ResourceStorage] = resource.MustParse("2Gi")
				}
			}
			e.snap.index()
		}},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			w := mtWalkWith(t, c.edit)
			mtWantStay(t, w.Set, c.key, c.want)
		})
	}
}

// move.rules: a name outside the Island that is not an Absent service
// keeps a Deployment in Sofia; the reason names the variable and the host.
func TestMaintenance_moveRules_lostNameStays(t *testing.T) {
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) {
		e.list.Absent.Shared = slices.DeleteFunc(slices.Clone(e.list.Absent.Shared), func(n string) bool { return n == "mail.viktorbarzin.me" })
	})
	mtWantStay(t, w.Set, "vaultwarden/vaultwarden", "env SMTP_HOST (container vaultwarden) names mail.viktorbarzin.me")
	// The Authentik server stays too, and the shop, which signs in through
	// it, follows on the next round.
	mtWantStay(t, w.Set, "authentik/goauthentik-server", "mail.viktorbarzin.me")
	mtWantStay(t, w.Set, "tatkovagradina/tatkovagradina", "authentik.viktorbarzin.me, served by authentik/goauthentik-server, which stays")
}

// move.rules: names no rule classes go to the resolver, once each, and
// only for Deployments still moving.
func TestMaintenance_moveRules_resolverRunsLastAndOnce(t *testing.T) {
	r := publicResolver()
	r.answers["nnjg0i-du.myshopify.com"] = []string{"10.0.20.9"}
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) { e.resolve = r.resolve })
	mtWantStay(t, w.Set, "tatkovagradina/tatkovagradina", "nnjg0i-du.myshopify.com: it resolves to Sofia address 10.0.20.9")
	// m.data is orders/api's JavaScript, and .data is a real top-level
	// domain: one harmless lookup. Hosts the cluster serves, Secret values
	// and Deployments that already stay are never looked up.
	asked := r.askedSorted()
	if want := "m.data,nnjg0i-du.myshopify.com,smtp-relay.brevo.com,v3-cinemeta.strem.io"; strings.Join(asked, ",") != want {
		t.Fatalf("twin.scan: DNS lookups %v, want each of %s once", asked, want)
	}
}

// move.siblings: a Deployment that stays is an Absent service for its own
// namespace: the shop loses Listmonk by Service name and by host.
func TestMaintenance_moveSiblings_stayingSiblingIsAbsent(t *testing.T) {
	set := mtFixtureSet(t)
	shop := mtMovedApp(t, set, "tatkovagradina/tatkovagradina")
	for _, want := range []string{"listmonk.tatkovagradina", "newsletter-tatkovagradina.viktorbarzin.me", "rybbit.rybbit"} {
		if !slices.Contains(shop.Absent, want) {
			t.Errorf("move.siblings: shop Absent %v lacks %s", shop.Absent, want)
		}
	}
	if slices.Contains(shop.Absent, "authentik.viktorbarzin.me") {
		t.Error("move.siblings: authentik moves; it is not absent")
	}
}

// move.sibling-names: a moved sibling is reached over HTTP by its Service
// name; a call over another protocol keeps the caller in Sofia.
func TestMaintenance_moveSiblingNames_httpOnly(t *testing.T) {
	set := mtFixtureSet(t)
	mtMovedApp(t, set, "orders/mailer")
	mtWantStay(t, set, "orders/worker", "calls moved sibling Service cache.orders over a protocol that is not HTTP")
}

func TestMaintenance_moveSiblingNames_portDecidesWithoutAScheme(t *testing.T) {
	routed := map[string]bool{mtRoutedKey("ns", "web", 80): true}
	svc := corev1.Service{}
	svc.Namespace, svc.Name = "ns", "web"
	svc.Spec.Ports = []corev1.ServicePort{{Name: "web", Port: 80}, {Name: "grpc", Port: 9090}}
	if !mtServiceHTTP(svc, 80, routed) {
		t.Fatal("move.sibling-names: a port an Ingress routes to is HTTP")
	}
	if mtServiceHTTP(svc, 9090, routed) || mtServiceHTTP(svc, 0, routed) {
		t.Fatal("move.sibling-names: a non-HTTP port, or no port on a mixed Service, is not HTTP")
	}
	h2 := "http2"
	svc.Spec.Ports[1].AppProtocol = &h2
	if !mtServiceHTTP(svc, 0, routed) {
		t.Fatal("move.sibling-names: appProtocol http2 is HTTP")
	}
}

// start.db-order: Moved is sorted with the Authentik server first, then by
// the namespace's restart group (no label last), then by key.
func TestMaintenance_startDBOrder_byRestartGroup(t *testing.T) {
	set := mtFixtureSet(t)
	keys := mtMovedKeys(set)
	if keys[0] != "authentik/goauthentik-server" {
		t.Fatalf("Moved %v does not start with the Authentik server", keys)
	}
	if got := mtMovedApp(t, set, "ledger/ledger").Group; got != rsCritical {
		t.Errorf("ledger group %s", got)
	}
	if got := mtMovedApp(t, set, "orders/mailer").Group; got != rsUserFacing {
		t.Errorf("orders/mailer group %s, want 2-user-facing", got)
	}
	for i := 2; i < len(set.Moved); i++ {
		if mtGroupRank(set.Moved[i-1].Group) > mtGroupRank(set.Moved[i].Group) {
			t.Fatalf("Moved is not sorted by restart group: %v", keys)
		}
	}
	if keys[1] != "ledger/ledger" {
		t.Fatalf("Moved %v: ledger, the only group 1 app, is not second", keys)
	}
}

// Ports and hostPorts: one hostPort per distinct target port, from 18100
// up, apps by key. Memory is the pinned limit.
func TestMaintenance_moveSiblingNames_hostPortsAndMemory(t *testing.T) {
	set := mtFixtureSet(t)
	auth := mtMovedApp(t, set, "authentik/goauthentik-server")
	if auth.MemoryBytes != 2<<30 {
		t.Fatalf("memory %d", auth.MemoryBytes)
	}
	byTarget := map[int32]int32{}
	for _, p := range auth.Ports {
		if prev, ok := byTarget[p.TargetPort]; ok && prev != p.HostPort {
			t.Fatalf("two Service ports with one target port must share a hostPort: %+v", auth.Ports)
		}
		byTarget[p.TargetPort] = p.HostPort
		if !p.HTTP {
			t.Fatalf("port %+v is named http(s), so HTTP", p)
		}
	}
	if byTarget[9000] != 18100 || byTarget[9443] != 18101 || len(auth.Ports) != 3 {
		t.Fatalf("authentik ports %+v", auth.Ports)
	}
	seen := map[int32]string{}
	for _, a := range set.Moved {
		for _, p := range a.Ports {
			if owner, ok := seen[p.HostPort]; ok && owner != a.key() {
				t.Fatalf("hostPort %d is used by %s and %s", p.HostPort, owner, a.key())
			}
			seen[p.HostPort] = a.key()
		}
	}
	cache := mtMovedApp(t, set, "orders/cache")
	if len(cache.Ports) != 1 || cache.Ports[0].HTTP {
		t.Fatalf("a redis port is not HTTP: %+v", cache.Ports)
	}
}

func TestMaintenance_moveRules_podMemory(t *testing.T) {
	mem := func(lim string) corev1.ResourceRequirements {
		return corev1.ResourceRequirements{Limits: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse(lim)}}
	}
	always := corev1.ContainerRestartPolicyAlways
	spec := corev1.PodSpec{
		InitContainers: []corev1.Container{{Name: "migrate", Resources: mem("1Gi")}},
		Containers:     []corev1.Container{{Name: "a", Resources: mem("256Mi")}, {Name: "b", Resources: corev1.ResourceRequirements{Requests: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("128Mi")}}}},
	}
	if got := mtPodMemory(spec); got != 1<<30 {
		t.Fatalf("a big init container sets the pod's memory: %d", got)
	}
	spec.InitContainers = []corev1.Container{{Name: "sidecar", RestartPolicy: &always, Resources: mem("64Mi")}}
	if got := mtPodMemory(spec); got != (256+128+64)<<20 {
		t.Fatalf("a sidecar adds to the sum: %d", got)
	}
}

// move.default: the routes of a host outside every tunnel are a note.
func TestMaintenance_moveHosts_hostOutsideTunnelsIsANote(t *testing.T) {
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) {
		tn := e.list.Tunnels["com"]
		tn.Domains = []string{"example.org"}
		tunnels := map[string]mtTunnel{"sof": e.list.Tunnels["sof"], "com": tn}
		e.list.Tunnels = tunnels
	})
	shop := mtMovedApp(t, w.Set, "tatkovagradina/tatkovagradina")
	for _, r := range shop.Routes {
		if r.Tunnel != "" {
			t.Fatalf("route %+v", r)
		}
	}
	found := false
	for _, n := range w.Notes {
		if strings.Contains(n, "tatkovagradina.com is outside every tunnel") {
			found = true
		}
	}
	if !found {
		t.Fatalf("notes %v", w.Notes)
	}
}

// move.rules, move.partial-host: stremio's player asks for a GPU, so it
// stays; stremio-setup, on its host's /setup, still moves and closes "/",
// and cinemeta-proxy moves with kube-dns as the Absent service of its
// namespace.
func TestMaintenance_moveRules_stremioPlayerStaysItsNeighboursMove(t *testing.T) {
	w := mtWalkWith(t, func(*mtSetEnv, *fakeMtKube) {})
	mtWantStay(t, w.Set, "stremio/stremio", "container stremio asks for nvidia.com/gpu, which the Precision does not run")
	setup := mtMovedApp(t, w.Set, "stremio/stremio-setup")
	if len(setup.Closed) != 1 || setup.Closed[0].Host != "stremio.viktorbarzin.me" || setup.Closed[0].Service != "stremio" {
		t.Fatalf("move.partial-host: stremio-setup closes %+v", setup.Closed)
	}
	cm := mtMovedApp(t, w.Set, "stremio/cinemeta-proxy")
	if !slices.Equal(cm.Absent, []string{"10.96.0.10"}) {
		t.Fatalf("cinemeta-proxy's Absent services %v", cm.Absent)
	}
}
