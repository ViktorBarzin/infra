package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"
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
	zoneO         = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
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

// withOtherZone lets the session see a second zone, whose name Cloudflare
// returns in mixed case.
func withOtherZone(w *fleetWorld) {
	w.apis.cfZones[zoneO] = fakeCFZone{name: "Other.Test", account: acctC}
	w.apis.zonesOf[fakeAccess] = []string{zoneO, zoneC}
}

func connectOpts() fleetConnectOpts {
	return fleetConnectOpts{RedirectURI: fakeRedirect, Code: fakeCode, Verifier: fakeVerifier}
}

// signIn runs the first step, connect, which must succeed.
func signIn(t *testing.T, w *fleetWorld) {
	t.Helper()
	if err := fleetConnect(w.env, connectOpts()); err != nil {
		t.Fatalf("connect: %v\nstderr:\n%s", err, w.stderr)
	}
}

// connectAndUse signs in, then picks domain with prefix.
func connectAndUse(t *testing.T, w *fleetWorld, domain, prefix string) {
	t.Helper()
	signIn(t, w)
	if err := fleetConnectionUse(w.env, fleetUseOpts{Domain: domain, HostPrefix: prefix}); err != nil {
		t.Fatalf("use: %v\nstderr:\n%s", err, w.stderr)
	}
}

func TestFleetConnectionAppShow(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetConnectionAppShow(w.env, true); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != `{"client_id":null}` {
		t.Errorf("show with no app = %s", got)
	}
	w.stdout.Reset()
	w.kv.set(fleetCFAppPath, map[string]string{"client_id": fakeAppID, "client_secret": fakeAppSecret})
	if err := fleetConnectionAppShow(w.env, true); err != nil {
		t.Fatal(err)
	}
	var shown map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &shown); err != nil || shown["client_id"] != fakeAppID || len(shown) != 1 {
		t.Errorf("show = %s (%v)", w.stdout, err)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetConnectArgs(t *testing.T) {
	o, err := parseFleetConnectArgs([]string{"--redirect-uri=" + fakeRedirect})
	if err != nil || o.RedirectURI != fakeRedirect {
		t.Errorf("parse = %+v, %v", o, err)
	}
	for _, args := range [][]string{
		{},
		{"--redirect-uri=http://fleet.example.test/cb"},
		{"--redirect-uri=" + fakeRedirect, "--host-prefix="},
		{"--redirect-uri=" + fakeRedirect, "--domain=client.test"},
		{"--redirect-uri=" + fakeRedirect, "client.test"},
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

func TestFleetUseArgs(t *testing.T) {
	o, err := parseFleetUseArgs([]string{"Client.Test", "--host-prefix", "HA-"})
	if err != nil || o != (fleetUseOpts{Domain: "client.test", HostPrefix: "ha-"}) {
		t.Errorf("parse = %+v, %v", o, err)
	}
	o, err = parseFleetUseArgs([]string{"client.test"})
	if err != nil || o != (fleetUseOpts{Domain: "client.test"}) {
		t.Errorf("parse without a prefix = %+v, %v", o, err)
	}
	for _, args := range [][]string{
		{},
		{"nodot"},
		{"client.test", "other.test"},
		{"client.test", "--host-prefix=a.b"},
		{"client.test", "--host-prefix"},
		{"client.test", "--redirect-uri=" + fakeRedirect},
	} {
		if _, err := parseFleetUseArgs(args); err == nil {
			t.Errorf("%v: want an error", args)
		}
	}
}

// Connect keeps the session for the domain choice and prints the domains it
// sees, sorted and lower case, on the last line. It mints nothing.
func TestFleetConnectStoresTheSignIn(t *testing.T) {
	w := connectWorld(t)
	withOtherZone(w)
	signIn(t, w)
	if got := lastLine(w.stdout.String()); got != "domains: client.test other.test" {
		t.Errorf("last line = %q\nstdout:\n%s", got, w.stdout)
	}
	d := w.kv.data[fleetCFSigninPath]
	if d["session"] != fakeAccess || d["created_at"] != fleetTestNow.Format(time.RFC3339) || len(d) != 3 {
		t.Errorf("sign-in = %v", d)
	}
	var zones []map[string]string
	if err := json.Unmarshal([]byte(d["zones"]), &zones); err != nil {
		t.Fatalf("zones %q: %v", d["zones"], err)
	}
	want := []map[string]string{
		{"id": zoneO, "name": "other.test", "account_id": acctC},
		{"id": zoneC, "name": "client.test", "account_id": acctC},
	}
	if !reflect.DeepEqual(zones, want) {
		t.Errorf("zones = %v", zones)
	}
	if len(w.apis.minted) != 0 || len(w.apis.oauth.revoked) != 0 || w.kv.data[fleetCFPrefix+"a"] != nil {
		t.Errorf("minted %d, revoked %v, slot a %v", len(w.apis.minted), w.apis.oauth.revoked, w.kv.data[fleetCFPrefix+"a"])
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// A second sign-in ends the session of the one still waiting.
func TestFleetConnectReplacesAWaitingSignIn(t *testing.T) {
	w := connectWorld(t)
	old := "SECRET-old-session-0123456789"
	w.kv.set(fleetCFSigninPath, map[string]string{"session": old, "zones": "[]", "created_at": fleetTestNow.Format(time.RFC3339)})
	signIn(t, w)
	if !reflect.DeepEqual(w.apis.oauth.revoked, []string{old}) {
		t.Errorf("revoked = %v", w.apis.oauth.revoked)
	}
	if got := w.kv.data[fleetCFSigninPath]["session"]; got != fakeAccess {
		t.Error("the new session is not stored")
	}
}

func TestFleetConnectRefusals(t *testing.T) {
	cases := map[string]struct {
		setup  func(w *fleetWorld)
		want   string
		revoke bool // the new session was made, so it must be ended
	}{
		"no app saved": {func(w *fleetWorld) { delete(w.kv.data, fleetCFAppPath) }, "Cloudflare app", false},
		"code used up": {func(w *fleetWorld) { w.apis.oauth.code = "SECRET-other-code-0123" }, "invalid_grant", false},
		"wrong secret": {func(w *fleetWorld) { w.apis.oauth.secret = "SECRET-aaaaaaaaaaaaaaaaaaaa" }, "invalid_client", false},
		"no zone":      {func(w *fleetWorld) { w.apis.zonesOf[fakeAccess] = []string{} }, "sees no domain", true},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			w := connectWorld(t)
			c.setup(w)
			err := fleetConnect(w.env, connectOpts())
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("want %q, got %v", c.want, err)
			}
			if _, ok := w.kv.data[fleetCFSigninPath]; ok {
				t.Error("a sign-in was stored")
			}
			if got := len(w.apis.oauth.revoked) == 1; got != c.revoke {
				t.Errorf("revoked = %d tokens", len(w.apis.oauth.revoked))
			}
			assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
		})
	}
}

// The first Connection ever: the minted token goes into slot a as current.
func TestFleetUseFirstConnection(t *testing.T) {
	w := connectWorld(t)
	connectAndUse(t, w, "client.test", "")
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
	if _, ok := w.kv.data[fleetCFSigninPath]; ok || !reflect.DeepEqual(w.kv.deletes, []string{fleetCFSigninPath}) {
		t.Errorf("sign-in not deleted: deletes %v", w.kv.deletes)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// With two domains in the account, the one picked is used with its prefix.
func TestFleetUsePicksTheDomain(t *testing.T) {
	w := connectWorld(t)
	withOtherZone(w)
	connectAndUse(t, w, "client.test", "ha-")
	if a := w.kv.data[fleetCFPrefix+"a"]; a["zone_id"] != zoneC || a["domain"] != "client.test" || a["host_prefix"] != "ha-" {
		t.Errorf("slot a = %v", a)
	}
}

// With a current Connection and no Site on it, use saves the next one and
// promotes it in the same run.
func TestFleetUseSwitchesTheFleet(t *testing.T) {
	w := connectWorld(t)
	seedConnections(w, false)
	connectAndUse(t, w, "client.test", "")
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

// With a Site on the current Connection, use moves it before promoting.
func TestFleetUseMovesEverySite(t *testing.T) {
	w := connectWorld(t)
	seedConnections(w, false)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	connectAndUse(t, w, "client.test", "")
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
func TestFleetUseAgainReplacesTheToken(t *testing.T) {
	w := connectWorld(t)
	w.kv.set(fleetCFPrefix+"a", map[string]string{"state": "current", "domain": "client.test", "host_prefix": "",
		"account_id": acctC, "zone_id": zoneC, "api_token": "SECRET-old-token-0123456789"})
	w.kv.set(fleetCFPrefix+"b", map[string]string{"state": "empty", "domain": "", "host_prefix": "",
		"account_id": acctC, "zone_id": zoneC, "api_token": "SECRET-old-token-0123456789"})
	connectAndUse(t, w, "client.test", "")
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

// A refused use mints nothing and saves no connection. The sign-in stays
// for another pick unless it is gone or its session is dead.
func TestFleetUseRefusals(t *testing.T) {
	cases := map[string]struct {
		setup    func(w *fleetWorld) // before the sign-in
		after    func(w *fleetWorld) // after it
		domain   string
		want     []string
		keep     bool // the sign-in is still waiting
		revoked  bool // its session was ended
		noSignIn bool // run use with nothing waiting
	}{
		"nothing waiting": {noSignIn: true, domain: "client.test",
			want: []string{"no Cloudflare sign-in is waiting"}},
		"unknown domain": {domain: "nope.test", setup: withOtherZone,
			want: []string{"nope.test", "client.test, other.test"}, keep: true},
		"subdomain of a zone": {domain: "fleet.client.test",
			want: []string{"fleet.client.test"}, keep: true},
		"expired": {domain: "client.test", after: func(w *fleetWorld) { w.clock = w.clock.Add(fleetSigninTTL + time.Second) },
			want: []string{"older than 10 minutes"}, revoked: true},
		"zone rate-limit taken": {domain: "client.test", setup: func(w *fleetWorld) {
			w.apis.cfZones[zoneC] = fakeCFZone{name: "client.test", account: acctC, ruleset: "theirs"}
		}, want: []string{"rate-limit"}, keep: true},
		"session dead": {domain: "client.test", after: func(w *fleetWorld) { delete(w.apis.cfTokens, fakeAccess) },
			want: []string{"HTTP 403"}, revoked: true},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			w := connectWorld(t)
			if c.setup != nil {
				c.setup(w)
			}
			if !c.noSignIn {
				signIn(t, w)
			}
			if c.after != nil {
				c.after(w)
			}
			err := fleetConnectionUse(w.env, fleetUseOpts{Domain: c.domain})
			if err == nil {
				t.Fatalf("want %q, got no error", c.want)
			}
			for _, s := range c.want {
				if !strings.Contains(err.Error(), s) {
					t.Errorf("want %q in %v", s, err)
				}
			}
			if _, ok := w.kv.data[fleetCFSigninPath]; ok != c.keep {
				t.Errorf("sign-in waiting = %v, want %v", ok, c.keep)
			}
			if !c.keep && !c.noSignIn && !reflect.DeepEqual(w.kv.deletes, []string{fleetCFSigninPath}) {
				t.Errorf("deletes = %v", w.kv.deletes)
			}
			if got := len(w.apis.oauth.revoked) == 1; got != c.revoked {
				t.Errorf("revoked = %d tokens", len(w.apis.oauth.revoked))
			}
			if len(w.apis.minted) != 0 || w.kv.data[fleetCFPrefix+"a"] != nil {
				t.Error("a token was minted or a connection saved")
			}
			assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
		})
	}
}

// After an unknown domain, the same sign-in can pick again.
func TestFleetUseAgainAfterAWrongPick(t *testing.T) {
	w := connectWorld(t)
	signIn(t, w)
	if err := fleetConnectionUse(w.env, fleetUseOpts{Domain: "nope.test"}); err == nil {
		t.Fatal("want an error")
	}
	if err := fleetConnectionUse(w.env, fleetUseOpts{Domain: "client.test"}); err != nil {
		t.Fatalf("second pick: %v", err)
	}
	if w.kv.data[fleetCFPrefix+"a"]["domain"] != "client.test" {
		t.Errorf("slot a = %v", w.kv.data[fleetCFPrefix+"a"])
	}
}
