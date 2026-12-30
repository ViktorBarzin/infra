package main

import (
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

// Tests for the snapshot, the route finder (move.hosts), the database
// sizes (move.rules) and mtSourceFor (twin.names).

// check.read-only: the snapshot lists each kind once, cluster-wide, and
// lists Secrets without Helm releases.
func TestMaintenance_checkReadOnly_snapshotListsEachKindOnce(t *testing.T) {
	kube := mtFixtureKube(t)
	snap := mtFixtureSnapshot(t, kube, mtFixtureList(t))
	lists := map[string]int{}
	for _, c := range kube.calls {
		switch {
		case strings.HasPrefix(c, "list "):
			lists[strings.TrimPrefix(c, "list ")]++
		case c == "get /nodes/dell-worker":
		default:
			t.Fatalf("check.read-only: the snapshot made call %q", c)
		}
	}
	for _, key := range []string{"/deployments", "/services", "/ingresses", "/ingressroutes.traefik.io", "/middlewares.traefik.io",
		"/persistentvolumeclaims", "/secrets?owner!=helm", "/configmaps", "/externalsecrets.external-secrets.io", "/cronjobs", "/namespaces"} {
		if lists[key] != 1 {
			t.Errorf("check.read-only: %s listed %d times, want once", key, lists[key])
		}
	}
	if len(lists) != 11 {
		t.Errorf("lists %v", lists)
	}
	if snap.Node != nil || snap.nodeIP(mtFixtureList(t).Precision) != "192.168.8.20" || snap.nodeTaints()[0].Key != mtOpportunisticTaint {
		t.Fatal("the absent Precision falls back to the list's address and the opportunistic taint")
	}
	if _, ok := snap.deployment("vaultwarden", "vaultwarden"); !ok || len(snap.Namespaces) < 190 {
		t.Fatal("snapshot misses objects")
	}
}

func mtFindRoute(t *testing.T, routes map[string][]mtRoute, key, host string) mtRoute {
	t.Helper()
	for _, r := range routes[key] {
		if r.Host == host {
			return r
		}
	}
	t.Fatalf("move.hosts: %s has no route for %s; routes %+v", key, host, routes[key])
	return mtRoute{}
}

// move.hosts: hosts come from Ingresses and IngressRoutes. HostRegexp,
// routes with no Host() and TraefikService backends are skipped.
func TestMaintenance_moveHosts_ingressesAndIngressRoutes(t *testing.T) {
	l := mtFixtureList(t)
	snap := mtFixtureSnapshot(t, mtFixtureKube(t), l)
	routes := mtRoutes(snap, l.Tunnels)

	ir := mtFindRoute(t, routes, "irapp/irapp", "ir.viktorbarzin.me")
	if ir.Match != "Host(`ir.viktorbarzin.me`) && PathPrefix(`/`)" || ir.Path != "/" || ir.Tunnel != "sof" || ir.Auth != mtAuthAnonymous ||
		ir.Service != "irapp" || ir.ServicePort != 8080 || ir.TargetPort != 8080 {
		t.Fatalf("move.hosts: IngressRoute route %+v", ir)
	}
	if n := len(routes["irapp/irapp"]); n != 1 {
		t.Fatalf("move.hosts: irapp routes %+v; HostRegexp, PathPrefix-only and TraefikService rules have no host", routes["irapp/irapp"])
	}

	shop := mtFindRoute(t, routes, "tatkovagradina/tatkovagradina", "www.tatkovagradina.com")
	if shop.Tunnel != "com" || shop.ServicePort != 3000 || shop.TargetPort != 3000 || shop.Path != "/" {
		t.Fatalf("move.hosts: shop route %+v", shop)
	}
	// Listmonk's host carries forward auth on one Ingress; the other is public.
	var auths []string
	for _, r := range routes["tatkovagradina/listmonk"] {
		auths = append(auths, r.Path+"="+string(r.Auth))
	}
	if got := strings.Join(auths, ","); !strings.Contains(got, "/=forward-auth") || !strings.Contains(got, "/subscription/=") {
		t.Fatalf("move.hosts: listmonk auth classes %s", got)
	}
	// A named targetPort resolves to the container port.
	auth := mtFindRoute(t, routes, "authentik/goauthentik-server", "authentik.viktorbarzin.me")
	if auth.ServicePort != 80 || auth.TargetPort != 9000 {
		t.Fatalf("move.hosts: authentik route %+v", auth)
	}
	if _, ok := routes["orders/mailer"]; ok {
		t.Fatal("move.hosts: a Deployment no Service selects has no route")
	}
}

func TestMaintenance_moveHosts_middlewareClasses(t *testing.T) {
	raw := `{"items":[
	 {"metadata":{"namespace":"traefik","name":"authentik-forward-auth"},"spec":{"forwardAuth":{"address":"http://auth-proxy.traefik.svc.cluster.local:9000/outpost.goauthentik.io/auth/traefik"}}},
	 {"metadata":{"namespace":"traefik","name":"authentik-forward-auth-public"},"spec":{"forwardAuth":{"address":"http://ak-outpost-public.authentik.svc.cluster.local:9000/outpost.goauthentik.io/auth/traefik"}}},
	 {"metadata":{"namespace":"traefik","name":"ai-bot-block"},"spec":{"forwardAuth":{"address":"http://bot-block-proxy.traefik.svc.cluster.local:8080/auth"}}},
	 {"metadata":{"namespace":"owntracks","name":"basic-auth"},"spec":{"basicAuth":{"secret":"basic-auth-secret"}}},
	 {"metadata":{"namespace":"traefik","name":"local-only"},"spec":{"ipAllowList":{"sourceRange":["10.0.0.0/8"]}}},
	 {"metadata":{"namespace":"frigate","name":"chain"},"spec":{"chain":{"middlewares":[{"name":"local-only","namespace":"traefik"},{"name":"auth"}]}}},
	 {"metadata":{"namespace":"frigate","name":"auth"},"spec":{"basicAuth":{"secret":"frigate-users"}}},
	 {"metadata":{"namespace":"traefik","name":"x402"},"spec":{"forwardAuth":{"address":"http://x402-gateway.traefik.svc.cluster.local:8080/auth"}}},
	 {"metadata":{"namespace":"turnstile-gate","name":"auth-standard"},"spec":{"forwardAuth":{"address":"http://turnstile-gate-shim.turnstile-gate.svc.cluster.local:8080/auth"}}},
	 {"metadata":{"namespace":"turnstile-gate","name":"anubis"},"spec":{"forwardAuth":{"address":"http://turnstile-gate-shim.turnstile-gate.svc.cluster.local:8080/anubis"}}},
	 {"metadata":{"namespace":"learn","name":"gate"},"spec":{"chain":{"middlewares":[{"name":"anubis","namespace":"turnstile-gate"},{"name":"ai-bot-block","namespace":"traefik"}]}}},
	 {"metadata":{"namespace":"acme","name":"sso"},"spec":{"forwardAuth":{"address":"http://sso-proxy.acme.svc.cluster.local:8080/check"}}},
	 {"metadata":{"namespace":"acme","name":"gate"},"spec":{"chain":{"middlewares":[{"name":"sso"},{"name":"x402","namespace":"traefik"}]}}}
	]}`
	var l mtObjList[mtMiddleware]
	if err := json.Unmarshal([]byte(raw), &l); err != nil {
		t.Fatal(err)
	}
	got := mtMiddlewareClasses(l.Items)
	want := map[string]mtMWClass{
		"traefik-authentik-forward-auth":        {Auth: mtAuthForward},
		"traefik-authentik-forward-auth-public": {Auth: mtAuthForwardPublic},
		"traefik-ai-bot-block":                  {},
		"owntracks-basic-auth":                  {Auth: mtAuthBasic, Secret: "owntracks/basic-auth-secret"},
		"traefik-local-only":                    {Auth: mtAuthIPAllowList, IPAllowList: true},
		"frigate-chain":                         {Auth: mtAuthBasic, Secret: "frigate/frigate-users", IPAllowList: true},
		"frigate-auth":                          {Auth: mtAuthBasic, Secret: "frigate/frigate-users"},
		// island.forward-auth: the bot guards (AI bot block, Turnstile,
		// Anubis, x402) are dropped on the Island, through chains too.
		"traefik-x402":                 {},
		"turnstile-gate-auth-standard": {},
		"learn-gate":                   {},
		// Any other forwardAuth is a guard island-proxy does not reproduce,
		// named by its Middleware, through chains too.
		"acme-sso":  {Guards: []string{"acme-sso"}},
		"acme-gate": {Guards: []string{"acme-sso"}},
	}
	for k, w := range want {
		if !reflect.DeepEqual(got[k], w) {
			t.Errorf("island.forward-auth: middleware %s = %+v, want %+v", k, got[k], w)
		}
	}
	// island.forward-auth: a route that chains an IP allow list with
	// another guard keeps the allow list as a flag beside the class.
	fold := mtStrongest(got, []string{"traefik-authentik-forward-auth", "traefik-local-only"})
	if !reflect.DeepEqual(fold, mtMWClass{Auth: mtAuthForward, IPAllowList: true}) {
		t.Errorf("island.forward-auth: forward auth plus an allow list folds to %+v", fold)
	}
	if fold := mtStrongest(got, []string{"traefik-local-only"}); !reflect.DeepEqual(fold, mtMWClass{Auth: mtAuthIPAllowList, IPAllowList: true}) {
		t.Errorf("island.forward-auth: an allow list alone folds to %+v", fold)
	}
	// Guards add up across a route's Middlewares, sorted and once each,
	// beside the strongest auth class.
	fold = mtStrongest(got, []string{"traefik-x402", "traefik-authentik-forward-auth", "acme-gate", "turnstile-gate-anubis", "acme-sso"})
	want2 := mtMWClass{Auth: mtAuthForward, Guards: []string{"acme-sso"}}
	if !reflect.DeepEqual(fold, want2) {
		t.Errorf("island.forward-auth: guards fold to %+v, want %+v", fold, want2)
	}
	if mtMiddlewareAuth(l.Items)["traefik-authentik-forward-auth"] != mtAuthForward {
		t.Fatal("mtMiddlewareAuth must agree with the classes")
	}
}

func TestMaintenance_moveHosts_matchHostsAndTunnels(t *testing.T) {
	for match, want := range map[string]string{
		"Host(`a.viktorbarzin.me`)":                                    "a.viktorbarzin.me",
		"Host(`A.viktorbarzin.me`, `b.viktorbarzin.me`) && Path(`/x`)": "a.viktorbarzin.me,b.viktorbarzin.me",
		"(Host(`a.x`) || Host(`b.x`)) && PathPrefix(`/p`)":             "a.x,b.x",
		"HostRegexp(`^.+\\.x$`)":                                       "",
		"HostSNI(`*`)":                                                 "",
		"PathPrefix(`/_t/`)":                                           "",
	} {
		if got := strings.Join(mtMatchHosts(match), ","); got != want {
			t.Errorf("move.hosts: %s gave %q, want %q", match, got, want)
		}
	}
	tunnels := map[string]mtTunnel{"sof": {Domains: []string{"viktorbarzin.me"}}, "com": {Domains: []string{"tatkovagradina.com"}}}
	for host, want := range map[string]string{
		"viktorbarzin.me": "sof", "a.b.viktorbarzin.me": "sof", "tatkovagradina.com": "com", "www.tatkovagradina.com": "com",
		"notviktorbarzin.me": "", "x.viktorbarzin.lan": "",
	} {
		if got := mtTunnelFor(tunnels, host); got != want {
			t.Errorf("mtTunnelFor(%s) = %q, want %q", host, got, want)
		}
	}
}

// move.rules: one Prometheus answer gives every database's size.
func TestMaintenance_moveRules_parsesDatabaseSizes(t *testing.T) {
	sizes, err := mtParseDBSizes(mtFixture(t, "prometheus-db-sizes.json"))
	if err != nil {
		t.Fatal(err)
	}
	if sizes["authentik"] != 415236096 || sizes["bigdata"] != 2147483648 || sizes["orders"] != 1<<30 || len(sizes) != 7 {
		t.Fatalf("move.rules: sizes %v", sizes)
	}
	dup := `{"status":"success","data":{"result":[{"metric":{"datname":"a"},"value":[1,"5"]},{"metric":{"datname":"a"},"value":[1,"9"]},{"metric":{"datname":"a"},"value":[1,"7"]}]}}`
	if s, err := mtParseDBSizes([]byte(dup)); err != nil || s["a"] != 9 {
		t.Fatalf("a repeated name keeps the largest: %v %v", s, err)
	}
	for name, body := range map[string]string{
		"error status": `{"status":"error","error":"bad query"}`,
		"no series":    `{"status":"success","data":{"result":[]}}`,
		"not json":     `<html>`,
		"bad value":    `{"status":"success","data":{"result":[{"metric":{"datname":"a"},"value":[1,"x"]}]}}`,
	} {
		if _, err := mtParseDBSizes([]byte(body)); err == nil {
			t.Errorf("move.rules: %s must be an error", name)
		}
	}
}

// twin.names: a Twin's hostAliases cover the Island's Postgres, Garage and
// Redis names and its moved siblings' Service names.
func TestMaintenance_twinNames_sourceForNames(t *testing.T) {
	src := mtFixtureSource(t, "orders", "api")
	for _, want := range []string{"pg-cluster-rw.dbaas.svc.cluster.local", "postgresql.dbaas", "pgbouncer.authentik.svc", "garage.garage",
		"redis-master.redis", "redis-v2-headless.redis.svc.cluster.local"} {
		if !mtContains(src.IslandNames, want) {
			t.Errorf("twin.names: IslandNames lacks %s: %v", want, src.IslandNames)
		}
	}
	want := "api,api.orders,api.orders.svc,api.orders.svc.cluster.local,cache,cache.orders,cache.orders.svc,cache.orders.svc.cluster.local"
	if got := strings.Join(src.SiblingNames, ","); got != want {
		t.Fatalf("twin.names: SiblingNames %s, want %s", got, want)
	}
	if len(src.Services) != 1 || src.Services[0].Name != "api" || src.Secrets["orders-db"].Name == "" || src.ConfigMaps["orders-ui"].Name == "" {
		t.Fatalf("source %+v", src)
	}
	shop := mtFixtureSource(t, "vaultwarden", "vaultwarden")
	if len(shop.PVCs) != 1 || len(shop.CronJobs) != 0 {
		t.Fatalf("vaultwarden PVCs %v CronJobs %v", shop.PVCs, shop.CronJobs)
	}
	pb := mtFixtureSource(t, "plotting-book", "plotting-book")
	if len(pb.PVCs) != 1 || strings.Join(pb.CronJobs, ",") != "plotting-book-backup" {
		t.Fatalf("plotting-book PVCs %v CronJobs %v", pb.PVCs, pb.CronJobs)
	}
	tk := mtFixtureSource(t, "tatkovagradina", "tatkovagradina")
	if tk.DBSecrets[mtRoleKey("tatkovagradina")] != "tatkovagradina-db-creds" || len(tk.Secrets) != 12 {
		t.Fatalf("shop DBSecrets %v secrets %d", tk.DBSecrets, len(tk.Secrets))
	}
}

func mtContains(xs []string, x string) bool {
	for _, s := range xs {
		if s == x {
			return true
		}
	}
	return false
}

// check.read-only: a failed List fails the snapshot and names the kind.
func TestMaintenance_checkReadOnly_snapshotFailsOnListError(t *testing.T) {
	kube := &failingListKube{fakeMtKube: mtFixtureKube(t), fail: "configmaps"}
	if _, err := mtReadSnapshot(context.Background(), kube, "dell-worker"); err == nil || !strings.Contains(err.Error(), "configmaps") {
		t.Fatalf("a failed list must fail the snapshot and name the kind: %v", err)
	}
}

type failingListKube struct {
	*fakeMtKube
	fail string
}

func (f *failingListKube) List(ctx context.Context, ns, resource, selector string) ([]byte, error) {
	if resource == f.fail {
		return nil, errMtNotFound
	}
	return f.fakeMtKube.List(ctx, ns, resource, selector)
}
