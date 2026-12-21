package main

import (
	"context"
	"strings"
	"testing"
)

// Tests for twin.scan: which names in env, Secret and ConfigMap values the
// Twin would lose.

func mtScanOne(t *testing.T, v mtScanValue, allow []string, r *fakeMtResolver) []mtFinding {
	t.Helper()
	app := mtApp{Namespace: "shop", Deployment: "shop", Hosts: []string{"shop.example"}, Allow: allow}
	return mtScan(context.Background(), []mtScanValue{v}, app, []string{"dbaas", "garage", "rybbit", "shop"}, r.resolve)
}

func TestMaintenance_twinScan_flagsSofiaNames(t *testing.T) {
	cases := []struct{ name, value, host string }{
		{"cluster.local", "http://listmonk.shop.svc.cluster.local:9000", "listmonk.shop.svc.cluster.local"},
		{"svc suffix", "redis.redis.svc", "redis.redis.svc"},
		{"svc inside", "x.svc.local", "x.svc.local"},
		{"namespace name", "postgres://u@pg.dbaas:5432/db", "pg.dbaas"},
		{"public domain", "https://authentik.viktorbarzin.me/x", "authentik.viktorbarzin.me"},
		{"apex", "viktorbarzin.me", "viktorbarzin.me"},
		{"lan", "nas.viktorbarzin.lan", "nas.viktorbarzin.lan"},
		{"sofia v4", "http://10.0.20.203:443", "10.0.20.203"},
		{"sofia lan", "192.168.1.127", "192.168.1.127"},
		{"sofia v6", "[2001:470:5a7f:20::100]:80", "2001:470:5a7f:20::100"},
		{"sofia ula", "fd62:f088:7d06::1", "fd62:f088:7d06::1"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := mtScanOne(t, mtScanValue{Where: "env X (container c)", Value: c.value}, nil, &fakeMtResolver{})
			if len(got) != 1 || got[0].Name != c.host || got[0].Where != "env X (container c)" {
				t.Fatalf("twin.scan: %q gave %+v, want one finding for %s", c.value, got, c.host)
			}
		})
	}
}

func TestMaintenance_twinScan_allowsWhatTheEntryAllows(t *testing.T) {
	cases := []struct{ name, value string }{
		{"allow list", "https://authentik.viktorbarzin.me"},
		{"entry host", "https://shop.example,https://www.shop.example"},
		{"data name", "postgres://shop@pg-cluster-rw.dbaas.svc.cluster.local:5432/shop"},
		{"garage", "http://garage.garage.svc.cluster.local:3900"},
		{"whole email", "vaultwarden@viktorbarzin.me"},
		{"london address", "192.168.8.20"},
		{"public name", "smtp-relay.brevo.com"},
		{"not a host", "/secrets/db/password"},
		{"version", "1.38.0"},
	}
	r := publicResolver()
	r.answers["www.shop.example"] = []string{"1.1.1.1"}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := mtScanOne(t, mtScanValue{Where: "env X", Value: c.value}, []string{"authentik.viktorbarzin.me"}, r)
			if len(got) != 0 {
				t.Fatalf("twin.scan: %q gave %+v, want none", c.value, got)
			}
		})
	}
}

func TestMaintenance_twinScan_resolvesOnlyNonSecretValues(t *testing.T) {
	r := &fakeMtResolver{answers: map[string][]string{
		"sneaky.example":  {"10.0.20.5"},
		"public.example":  {"1.1.1.1"},
		"london.example":  {"192.168.8.5"},
		"from-cm.example": {"192.168.1.10"},
	}}
	app := mtApp{Namespace: "shop", Deployment: "shop", Hosts: []string{"shop.example"}}
	vals := []mtScanValue{
		{Where: "env A (container c)", Value: "https://sneaky.example/x"},
		{Where: "env B (container c)", Value: "public.example"},
		{Where: "env C (container c)", Value: "london.example"},
		{Where: "configmap cfg key url", Value: "from-cm.example"},
		{Where: "secret s key dsn", Value: "https://k@secret-host.example/1", Secret: true},
	}
	got := mtScan(context.Background(), vals, app, nil, r.resolve)
	if len(got) != 2 || got[0].Name != "sneaky.example" || got[1].Name != "from-cm.example" {
		t.Fatalf("twin.scan: findings = %+v", got)
	}
	if !strings.Contains(got[0].Why, "10.0.20.5") {
		t.Fatalf("the finding must say where the name resolves: %q", got[0].Why)
	}
	for _, h := range r.askedSorted() {
		if h == "secret-host.example" {
			t.Fatal("twin.scan: a Secret value must never be sent to a public resolver")
		}
	}
	// Each name is resolved once, however many values hold it.
	r2 := &fakeMtResolver{}
	mtScan(context.Background(), []mtScanValue{{Where: "a", Value: "x.example"}, {Where: "b", Value: "x.example"}}, app, nil, r2.resolve)
	if len(r2.asked) != 1 {
		t.Fatalf("asked %v, want one lookup", r2.asked)
	}
}

func TestMaintenance_twinScan_secretValuesStillGetTheNameRules(t *testing.T) {
	app := mtApp{Namespace: "shop", Deployment: "shop", Hosts: []string{"shop.example"}}
	got := mtScan(context.Background(), []mtScanValue{{Where: "secret s key SENTRY_DSN", Value: "http://k@glitchtip.glitchtip.svc.cluster.local/80", Secret: true}}, app, nil, (&fakeMtResolver{}).resolve)
	if len(got) != 1 || got[0].Name != "glitchtip.glitchtip.svc.cluster.local" || got[0].Where != "secret s key SENTRY_DSN" {
		t.Fatalf("twin.scan: %+v", got)
	}
}

func TestMaintenance_twinScan_valuesFromSource(t *testing.T) {
	kube := mtFixtureKube(t)
	l := mtFixtureList(t)
	src, err := mtLoadSource(context.Background(), kube, l, mtFixtureApp(t, l, "tatkovagradina"))
	if err != nil {
		t.Fatal(err)
	}
	vals := mtScanValues(src)
	var sawEnv, sawInit, sawSecret bool
	for _, v := range vals {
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
	// With today's allow list, nothing in the shop is lost unannounced.
	r := publicResolver()
	if got := mtScan(context.Background(), vals, src.App, src.Namespaces, r.resolve); len(got) != 0 {
		t.Fatalf("outcome.check-live: shop findings %+v", got)
	}
	if want := "nnjg0i-du.myshopify.com,smtp-relay.brevo.com"; strings.Join(r.askedSorted(), ",") != want {
		t.Fatalf("DNS lookups = %v, want only %s", r.askedSorted(), want)
	}
}
