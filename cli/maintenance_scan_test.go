package main

import (
	"context"
	"strings"
	"testing"
)

// Tests for twin.scan: which names in env, Secret and ConfigMap values the
// Twin would lose.

// mtTestIndex knows namespaces dbaas, garage, rybbit, shop, send and
// default, and the Services pg (dbaas), listmonk (shop) and api (shop).
func mtTestIndex() mtNameIndex {
	return mtNameIndex{services: map[string]map[string]bool{
		"dbaas":   {"pg": true},
		"garage":  {"garage": true},
		"rybbit":  {},
		"shop":    {"listmonk": true, "api": true},
		"send":    {},
		"default": {"kubernetes": true},
	}}
}

func mtScanOne(t *testing.T, v mtScanValue, allowed func(string) bool, r *fakeMtResolver) []mtFinding {
	t.Helper()
	return mtScan(context.Background(), []mtScanValue{v}, allowed, mtTestIndex(), r.resolve)
}

func TestMaintenance_twinScan_flagsSofiaNames(t *testing.T) {
	cases := []struct{ name, value, host, canonical string }{
		{"cluster.local", "http://listmonk.shop.svc.cluster.local:9000", "listmonk.shop.svc.cluster.local", "listmonk.shop"},
		{"svc suffix", "redis.redis.svc", "redis.redis.svc", "redis.redis"},
		{"svc inside", "x.svc.local", "x.svc.local", "x.svc.local"},
		{"service of a namespace", "postgres://u@pg.dbaas:5432/db", "pg.dbaas", "pg.dbaas"},
		{"public domain", "https://authentik.viktorbarzin.me/x", "authentik.viktorbarzin.me", "authentik.viktorbarzin.me"},
		{"apex", "viktorbarzin.me", "viktorbarzin.me", "viktorbarzin.me"},
		{"lan", "nas.viktorbarzin.lan", "nas.viktorbarzin.lan", "nas.viktorbarzin.lan"},
		{"sofia v4", "http://10.0.20.203:443", "10.0.20.203", "10.0.20.203"},
		{"sofia lan", "192.168.1.127", "192.168.1.127", "192.168.1.127"},
		{"sofia v6", "[2001:470:5a7f:20::100]:80", "2001:470:5a7f:20::100", "2001:470:5a7f:20::100"},
		{"sofia ula", "fd62:f088:7d06::1", "fd62:f088:7d06::1", "fd62:f088:7d06::1"},
		{"smtp url with a user", "smtp://u@mail.viktorbarzin.me:587", "mail.viktorbarzin.me", "mail.viktorbarzin.me"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := mtScanOne(t, mtScanValue{Where: "env X (container c)", Value: c.value}, nil, &fakeMtResolver{})
			if len(got) != 1 || got[0].Name != c.host || got[0].Canonical != c.canonical || got[0].Where != "env X (container c)" {
				t.Fatalf("twin.scan: %q gave %+v, want one finding for %s (%s)", c.value, got, c.host, c.canonical)
			}
		})
	}
}

// twin.scan: an email address and a JavaScript member expression are not
// names. A two-label name counts only when its first label is a Service of
// the namespace the second label names.
func TestMaintenance_twinScan_skipsEmailsAndJavaScript(t *testing.T) {
	cases := []struct{ name, value string }{
		{"whole email", "vaultwarden@viktorbarzin.me"},
		{"display-name email", "No Reply <noreply@viktorbarzin.me>"},
		{"email in a sentence", "write to ops@viktorbarzin.me today"},
		{"js call on a namespace name", "ws.onmessage = (m) => self.send(m.data);"},
		{"js member on a namespace name", "const opts = merge.default;"},
		{"not a service of that namespace", "s.url and req.url and resp.resume"},
		{"london address", "192.168.8.20"},
		{"not a host", "/secrets/db/password"},
		{"version", "1.38.0"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := mtScanOne(t, mtScanValue{Where: "env X", Value: c.value}, nil, &fakeMtResolver{}); len(got) != 0 {
				t.Fatalf("twin.scan: %q gave %+v, want none", c.value, got)
			}
		})
	}
}

func TestMaintenance_twinScan_allowedNamesAreSkipped(t *testing.T) {
	allowed := func(n string) bool { return n == "pg.dbaas" || n == "mail.viktorbarzin.me" }
	for _, v := range []string{"postgres://u@pg.dbaas.svc.cluster.local:5432/db", "smtp://u@mail.viktorbarzin.me"} {
		if got := mtScanOne(t, mtScanValue{Where: "env X", Value: v}, allowed, &fakeMtResolver{}); len(got) != 0 {
			t.Fatalf("twin.scan: %q gave %+v; allowed is matched on the canonical name", v, got)
		}
	}
}

// move.sibling-names needs the scheme and port a name is called with.
func TestMaintenance_twinScan_recordsSchemeAndPort(t *testing.T) {
	got := mtScanOne(t, mtScanValue{Where: "env X", Value: "http://api.shop.svc.cluster.local:8080/v1 redis://listmonk.shop:6379"}, nil, &fakeMtResolver{})
	if len(got) != 2 {
		t.Fatalf("findings %+v", got)
	}
	if !got[0].HTTP || got[0].Port != 8080 || got[0].Service != "api" || got[0].Namespace != "shop" {
		t.Fatalf("twin.scan: http finding %+v", got[0])
	}
	if got[1].HTTP || got[1].Port != 6379 || got[1].Service != "listmonk" {
		t.Fatalf("twin.scan: redis finding %+v", got[1])
	}
	got = mtScanOne(t, mtScanValue{Where: "env X", Value: "wss://u:p@api.shop.svc/ws"}, nil, &fakeMtResolver{})
	if len(got) != 1 || !got[0].HTTP {
		t.Fatalf("twin.scan: wss with userinfo %+v", got)
	}
}

func TestMaintenance_twinScan_resolvesOnlyNonSecretPublicNames(t *testing.T) {
	r := &fakeMtResolver{answers: map[string][]string{
		"sneaky.example.com":  {"10.0.20.5"},
		"public.example.com":  {"1.1.1.1"},
		"london.example.com":  {"192.168.8.5"},
		"from-cm.example.com": {"192.168.1.10"},
	}}
	vals := []mtScanValue{
		{Where: "env A (container c)", Value: "https://sneaky.example.com/x"},
		{Where: "env B (container c)", Value: "public.example.com"},
		{Where: "env C (container c)", Value: "london.example.com"},
		{Where: "configmap cfg key url", Value: "from-cm.example.com"},
		{Where: "configmap cfg key js", Value: "window.location and app.internal"},
		{Where: "secret s key dsn", Value: "https://k@secret-host.example.com/1", Secret: true},
	}
	got := mtScan(context.Background(), vals, nil, mtTestIndex(), r.resolve)
	if len(got) != 2 || got[0].Name != "sneaky.example.com" || got[1].Name != "from-cm.example.com" || got[0].Kind != mtNameResolved {
		t.Fatalf("twin.scan: findings = %+v", got)
	}
	if !strings.Contains(got[0].Why, "10.0.20.5") {
		t.Fatalf("the finding must say where the name resolves: %q", got[0].Why)
	}
	for _, h := range r.askedSorted() {
		switch h {
		case "secret-host.example.com":
			t.Fatal("twin.scan: a Secret value must never be sent to a public resolver")
		case "window.location", "app.internal":
			t.Fatalf("twin.scan: %s has no ICANN public suffix and must not be resolved", h)
		}
	}
	// Each name is resolved once per scan, however many values hold it.
	r2 := &fakeMtResolver{}
	mtScan(context.Background(), []mtScanValue{{Where: "a", Value: "x.example.com"}, {Where: "b", Value: "x.example.com"}}, nil, mtTestIndex(), r2.resolve)
	if len(r2.asked) != 1 {
		t.Fatalf("asked %v, want one lookup", r2.asked)
	}
	// Without a resolver only the name rules run.
	if got := mtScan(context.Background(), vals, nil, mtTestIndex(), nil); len(got) != 0 {
		t.Fatalf("twin.scan: no resolver gave %+v", got)
	}
}

func TestMaintenance_twinScan_secretValuesStillGetTheNameRules(t *testing.T) {
	got := mtScan(context.Background(), []mtScanValue{{Where: "secret s key SENTRY_DSN", Value: "http://k@glitchtip.glitchtip.svc.cluster.local/80", Secret: true}}, nil, mtTestIndex(), (&fakeMtResolver{}).resolve)
	if len(got) != 1 || got[0].Name != "glitchtip.glitchtip.svc.cluster.local" || got[0].Canonical != "glitchtip.glitchtip" || got[0].Where != "secret s key SENTRY_DSN" {
		t.Fatalf("twin.scan: %+v", got)
	}
}

// twin.scan over the fixture's orders API: its ConfigMap holds self.send(
// while a namespace send exists, and its sender is "Shop <noreply@...>".
func TestMaintenance_twinScan_fixtureFalsePositivesAreGone(t *testing.T) {
	l := mtFixtureList(t)
	kube := mtFixtureKube(t)
	snap := mtFixtureSnapshot(t, kube, l)
	src := mtSourceFor(snap, l, mtMovedSet{}, mtApp{Namespace: "orders", Deployment: "api"})
	got := mtScan(context.Background(), mtScanValues(src), nil, mtNewNameIndex(snap), nil)
	var names []string
	for _, f := range got {
		names = append(names, f.Canonical)
	}
	if strings.Join(names, ",") != "mail.viktorbarzin.me,pg-cluster-rw.dbaas" {
		t.Fatalf("twin.scan: orders/api names %v, want only the SMTP host and the database", names)
	}
}

func TestMaintenance_twinScan_valuesFromSource(t *testing.T) {
	src := mtFixtureSource(t, "tatkovagradina", "tatkovagradina")
	var sawEnv, sawInit, sawSecret bool
	for _, v := range mtScanValues(src) {
		switch {
		case v.Where == "env LISTMONK_URL (container tatkovagradina)" && !v.Secret:
			sawEnv = true
		case v.Where == "env DATABASE_URL (init container migrate)":
			sawInit = true
		case v.Where == "secret tatkovagradina-errors key SENTRY_DSN" && v.Secret:
			sawSecret = true
		}
	}
	if !sawEnv || !sawInit || !sawSecret {
		t.Fatalf("twin.scan: values missing env=%v init=%v secret=%v", sawEnv, sawInit, sawSecret)
	}
}
