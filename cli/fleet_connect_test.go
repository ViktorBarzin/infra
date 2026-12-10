package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

const (
	fakeAppID     = "app-0123456789abcdef"
	fakeAppSecret = "SECRET-app-secret-0123456789"
	fakeCode      = "SECRET-code-0123456789"
	fakeVerifier  = "SECRET-verifier-0123456789abcdefghijklmnopqrstuvwxyz"
	fakeRedirect  = "https://fleet.example.test/connections/callback"
	fakeAccess    = "SECRET-access-0123456789abcdef"
	zoneC         = "cccccccccccccccccccccccccccccccc"
	acctC         = "dddddddddddddddddddddddddddddddd"
)

// connectWorld is a fleet world with our app saved and one sign-in pending
// at Cloudflare, whose session sees the client's zone (client.test).
func connectWorld(t *testing.T) *fleetWorld {
	t.Helper()
	w := newFleetWorld(t)
	w.kv.set(fleetCFAppPath, map[string]string{"client_id": fakeAppID, "client_secret": fakeAppSecret})
	w.apis.oauth = fakeOAuth{clientID: fakeAppID, secret: fakeAppSecret, code: fakeCode, verifier: fakeVerifier,
		redirect: fakeRedirect, access: fakeAccess}
	w.apis.cfZones[zoneC] = fakeCFZone{name: "client.test", account: acctC}
	w.apis.zonesOf[fakeAccess] = []string{zoneC}
	return w
}

func connectOpts(prefix, domain string) fleetConnectOpts {
	return fleetConnectOpts{RedirectURI: fakeRedirect, HostPrefix: prefix, Domain: domain, Code: fakeCode, Verifier: fakeVerifier}
}

func TestFleetConnectionAppSaveThenShow(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetConnectionAppShow(w.env, true); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != `{"client_id":null}` {
		t.Errorf("show before save = %s", got)
	}
	w.stdout.Reset()
	if err := fleetConnectionAppSave(w.env, fakeAppID, fakeAppSecret); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"client_id": fakeAppID, "client_secret": fakeAppSecret}
	if got := w.kv.data[fleetCFAppPath]; !reflect.DeepEqual(got, want) {
		t.Errorf("vault = %v", got)
	}
	w.stdout.Reset()
	if err := fleetConnectionAppShow(w.env, true); err != nil {
		t.Fatal(err)
	}
	var shown map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &shown); err != nil || shown["client_id"] != fakeAppID || len(shown) != 1 {
		t.Errorf("show = %s (%v)", w.stdout, err)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetConnectionAppSaveArgs(t *testing.T) {
	if _, err := parseFleetAppSaveArgs([]string{"--client-id=" + fakeAppID}); err != nil {
		t.Errorf("good args: %v", err)
	}
	for _, args := range [][]string{nil, {"--client-id=a b"}, {"--client-id=x"}, {fakeAppID}, {"--secret=x"}} {
		if _, err := parseFleetAppSaveArgs(args); err == nil {
			t.Errorf("%v: want an error", args)
		}
	}
	if _, err := checkFleetAppSecret("short"); err == nil {
		t.Error("a short secret passed")
	}
	if s, err := checkFleetAppSecret("  " + fakeAppSecret + "\n"); err != nil || s != fakeAppSecret {
		t.Errorf("secret = %q, %v", s, err)
	}
}

func TestFleetConnectArgs(t *testing.T) {
	o, err := parseFleetConnectArgs([]string{"--redirect-uri=" + fakeRedirect, "--host-prefix=", "--domain=Client.Test"})
	if err != nil || o.RedirectURI != fakeRedirect || o.HostPrefix != "" || o.Domain != "client.test" {
		t.Errorf("parse = %+v, %v", o, err)
	}
	for _, args := range [][]string{
		{"--host-prefix="},
		{"--redirect-uri=http://fleet.example.test/cb", "--host-prefix="},
		{"--redirect-uri=" + fakeRedirect},
		{"--redirect-uri=" + fakeRedirect, "--host-prefix=a.b"},
		{"--redirect-uri=" + fakeRedirect, "--host-prefix=", "--domain=nodot"},
	} {
		if _, err := parseFleetConnectArgs(args); err == nil {
			t.Errorf("%v: want an error", args)
		}
	}
	var c fleetConnectOpts
	if err := readFleetConnectStdin(`{"code":"`+fakeCode+`","code_verifier":"`+fakeVerifier+`"}`, &c); err != nil ||
		c.Code != fakeCode || c.Verifier != fakeVerifier {
		t.Errorf("stdin = %+v, %v", c, err)
	}
	for _, in := range []string{``, `{}`, `{"code":"x y","code_verifier":"` + fakeVerifier + `"}`, `{"code":"` + fakeCode + `","code_verifier":"short"}`} {
		if err := readFleetConnectStdin(in, &c); err == nil {
			t.Errorf("%q: want an error", in)
		}
	}
}

// The first Connection ever: the minted token goes into slot a as current.
func TestFleetConnectFirstConnection(t *testing.T) {
	w := connectWorld(t)
	if err := fleetConnect(w.env, connectOpts("", "")); err != nil {
		t.Fatalf("connect: %v\nstderr:\n%s", err, w.stderr)
	}
	if len(w.apis.minted) != 1 {
		t.Fatalf("minted %d tokens", len(w.apis.minted))
	}
	m := w.apis.minted[0]
	a := w.kv.data[fleetCFPrefix+"a"]
	want := map[string]string{"state": "current", "domain": "client.test", "host_prefix": "",
		"account_id": acctC, "zone_id": zoneC, "api_token": m.value}
	if !reflect.DeepEqual(a, want) {
		t.Errorf("slot a = %v", a)
	}
	if m.account != acctC {
		t.Errorf("minted in account %s", m.account)
	}
	wantPolicies := []any{
		map[string]any{"effect": "allow", "permission_groups": []any{map[string]any{"id": fleetPermTunnelWrite}},
			"resources": map[string]any{"com.cloudflare.api.account." + acctC: "*"}},
		map[string]any{"effect": "allow", "permission_groups": []any{
			map[string]any{"id": fleetPermDNSWrite}, map[string]any{"id": fleetPermZoneWAFWrite}, map[string]any{"id": fleetPermZoneRead}},
			"resources": map[string]any{"com.cloudflare.api.account.zone." + zoneC: "*"}},
	}
	if !reflect.DeepEqual(m.body["policies"], wantPolicies) {
		t.Errorf("policies = %v", m.body["policies"])
	}
	if name, _ := m.body["name"].(string); !strings.Contains(name, "ha-fleet") || !strings.Contains(name, "client.test") {
		t.Errorf("token name = %q", name)
	}
	if !reflect.DeepEqual(w.apis.oauth.revoked, []string{fakeAccess}) {
		t.Errorf("revoked = %v", w.apis.oauth.revoked)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// With a current Connection and no Site on it, Connect saves the next one
// and promotes it in the same run.
func TestFleetConnectSwitchesTheFleet(t *testing.T) {
	w := connectWorld(t)
	seedConnections(w, false)
	if err := fleetConnect(w.env, connectOpts("", "")); err != nil {
		t.Fatalf("connect: %v\nstderr:\n%s", err, w.stderr)
	}
	a, b := w.kv.data[fleetCFPrefix+"a"], w.kv.data[fleetCFPrefix+"b"]
	if b["state"] != "current" || b["domain"] != "client.test" || b["api_token"] != w.apis.minted[0].value {
		t.Errorf("slot b = %v", b)
	}
	if a["state"] != "empty" {
		t.Errorf("slot a = %v", a)
	}
	if applies(w.hl.calls) != 1 {
		t.Errorf("want one apply (the promote), calls %v", w.hl.calls)
	}
	if !strings.Contains(w.stdout.String(), "client.test (slot b) is current") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// With a Site on the current Connection, Connect moves it before promoting.
func TestFleetConnectMovesEverySite(t *testing.T) {
	w := connectWorld(t)
	seedConnections(w, false)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	if err := fleetConnect(w.env, connectOpts("", "")); err != nil {
		t.Fatalf("connect: %v\nstderr:\n%s", err, w.stderr)
	}
	site := w.kv.sites(t)["a1"]
	if site.live().Slot != "b" || len(site.Tunnels) != 1 {
		t.Errorf("a1 tunnels = %v", site.Tunnels)
	}
	if w.kv.data[fleetCFPrefix+"b"]["state"] != "current" || w.kv.data[fleetCFPrefix+"a"]["state"] != "empty" {
		t.Errorf("slots a %v b %v", w.kv.data[fleetCFPrefix+"a"], w.kv.data[fleetCFPrefix+"b"])
	}
	if got := w.kv.data[fleetVaultPrefix+"a1"]["hostname"]; got != "a1.client.test" {
		t.Errorf("hostname = %s", got)
	}
}

// Connecting the account of the current Connection again replaces its token.
func TestFleetConnectAgainReplacesTheToken(t *testing.T) {
	w := connectWorld(t)
	w.kv.set(fleetCFPrefix+"a", map[string]string{"state": "current", "domain": "client.test", "host_prefix": "",
		"account_id": acctC, "zone_id": zoneC, "api_token": "SECRET-old-token-0123456789"})
	w.kv.set(fleetCFPrefix+"b", map[string]string{"state": "empty", "domain": "", "host_prefix": "",
		"account_id": acctC, "zone_id": zoneC, "api_token": "SECRET-old-token-0123456789"})
	if err := fleetConnect(w.env, connectOpts("", "")); err != nil {
		t.Fatalf("connect: %v\nstderr:\n%s", err, w.stderr)
	}
	minted := w.apis.minted[0].value
	for _, slot := range []string{"a", "b"} {
		if got := w.kv.data[fleetCFPrefix+slot]["api_token"]; got != minted {
			t.Errorf("slot %s token not replaced", slot)
		}
	}
	if w.kv.data[fleetCFPrefix+"a"]["state"] != "current" || w.kv.data[fleetCFPrefix+"b"]["state"] != "empty" {
		t.Error("states changed")
	}
	if applies(w.hl.calls) != 1 {
		t.Errorf("want one apply, calls %v", w.hl.calls)
	}
	if !strings.Contains(w.stdout.String(), "new token") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetConnectPicksTheZone(t *testing.T) {
	w := connectWorld(t)
	w.apis.cfZones["eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"] = fakeCFZone{name: "other.test", account: acctC}
	w.apis.zonesOf[fakeAccess] = []string{"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", zoneC}
	err := fleetConnect(w.env, connectOpts("", ""))
	if err == nil || !strings.Contains(err.Error(), "client.test") || !strings.Contains(err.Error(), "other.test") {
		t.Fatalf("want a list of both domains, got %v", err)
	}
	if len(w.apis.minted) != 0 || w.kv.data[fleetCFPrefix+"a"] != nil {
		t.Error("a token was minted or saved without a zone choice")
	}
	if len(w.apis.oauth.revoked) != 1 {
		t.Error("the sign-in was not revoked after the refusal")
	}
	assertNoSecrets(t, err.Error())

	w2 := connectWorld(t)
	w2.apis.cfZones["eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"] = fakeCFZone{name: "other.test", account: acctC}
	w2.apis.zonesOf[fakeAccess] = []string{"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee", zoneC}
	if err := fleetConnect(w2.env, connectOpts("ha-", "client.test")); err != nil {
		t.Fatalf("connect with --domain: %v", err)
	}
	if a := w2.kv.data[fleetCFPrefix+"a"]; a["zone_id"] != zoneC || a["host_prefix"] != "ha-" {
		t.Errorf("slot a = %v", a)
	}
}

func TestFleetConnectRefusals(t *testing.T) {
	cases := map[string]struct {
		setup func(w *fleetWorld)
		want  string
	}{
		"no app saved": {func(w *fleetWorld) { delete(w.kv.data, fleetCFAppPath) }, "Cloudflare app"},
		"code used up": {func(w *fleetWorld) { w.apis.oauth.code = "SECRET-other-code-0123" }, "invalid_grant"},
		"wrong secret": {func(w *fleetWorld) { w.apis.oauth.secret = "SECRET-aaaaaaaaaaaaaaaaaaaa" }, "invalid_client"},
		"no zone":      {func(w *fleetWorld) { w.apis.zonesOf[fakeAccess] = []string{} }, "no domain"},
		"zone rate-limit taken": {func(w *fleetWorld) {
			w.apis.cfZones[zoneC] = fakeCFZone{name: "client.test", account: acctC, ruleset: "theirs"}
		}, "rate-limit"},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			w := connectWorld(t)
			c.setup(w)
			err := fleetConnect(w.env, connectOpts("", ""))
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("want %q, got %v", c.want, err)
			}
			if w.kv.data[fleetCFPrefix+"a"] != nil {
				t.Error("a connection was saved")
			}
			assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
		})
	}
}
