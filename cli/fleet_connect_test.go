package main

import (
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

const (
	cfSeedToken = "SECRET-cf-seed-0123456789abcdef"
	zoneC       = "cccccccccccccccccccccccccccccccc"
	acctC       = "dddddddddddddddddddddddddddddddd"
	zoneO       = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
	zoneP       = "ffffffffffffffffffffffffffffffff"
)

// seedWorld is a fleet world with the fleet's one Cloudflare token in
// _cf_seed. The token reaches the client's zone (client.test, active), a
// zone still waiting for its nameservers (pending.test) and one whose name
// Cloudflare returns in mixed case.
func seedWorld(t *testing.T) *fleetWorld {
	t.Helper()
	w := newFleetWorld(t)
	w.kv.set(fleetCFSeedPath, map[string]string{"api_token": cfSeedToken})
	w.apis.cfTokens[cfSeedToken] = true
	w.apis.cfZones[zoneC] = fakeCFZone{name: "client.test", account: acctC}
	w.apis.cfZones[zoneO] = fakeCFZone{name: "Other.Test", account: acctC}
	w.apis.cfZones[zoneP] = fakeCFZone{name: "pending.test", account: acctC, status: "pending"}
	return w
}

func useDomain(w *fleetWorld, domain, prefix string) error {
	return fleetConnectionUse(w.env, fleetUseOpts{Domain: domain, HostPrefix: prefix})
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
		{"client.test", "--redirect-uri=https://x.test/cb"},
	} {
		if _, err := parseFleetUseArgs(args); err == nil {
			t.Errorf("%v: want an error", args)
		}
	}
}

// ---- connection domains -----------------------------------------------------------

// domains --json is one array, sorted by domain, lower case, with Cloudflare's
// status. A zone the fleet cannot use (a bad id or name) is left out.
func TestFleetDomainsJSON(t *testing.T) {
	w := seedWorld(t)
	w.apis.cfZones["not-a-zone-id"] = fakeCFZone{name: "bad-id.test", account: acctC}
	w.apis.cfZones[strings.Repeat("9", 32)] = fakeCFZone{name: "localhost", account: acctC}
	if err := fleetConnectionDomains(w.env, true); err != nil {
		t.Fatal(err)
	}
	if n := strings.Count(strings.TrimSpace(w.stdout.String()), "\n"); n != 0 {
		t.Errorf("want one line of JSON, got:\n%s", w.stdout)
	}
	var got []map[string]string
	if err := json.Unmarshal(w.stdout.Bytes(), &got); err != nil {
		t.Fatalf("%v:\n%s", err, w.stdout)
	}
	want := []map[string]string{
		{"domain": "client.test", "status": "active", "account_id": acctC, "zone_id": zoneC},
		{"domain": "other.test", "status": "active", "account_id": acctC, "zone_id": zoneO},
		{"domain": "pending.test", "status": "pending", "account_id": acctC, "zone_id": zoneP},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("domains\n got %v\nwant %v", got, want)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// More zones than one page holds: every page is read.
func TestFleetDomainsReadsEveryPage(t *testing.T) {
	w := seedWorld(t)
	for i := 0; i < 120; i++ {
		w.apis.cfZones[fmt.Sprintf("%032x", i+1)] = fakeCFZone{name: fmt.Sprintf("z%03d.test", i), account: acctC}
	}
	if err := fleetConnectionDomains(w.env, true); err != nil {
		t.Fatal(err)
	}
	var got []fleetDomain
	if err := json.Unmarshal(w.stdout.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if len(got) != 123 || got[0].Domain != "client.test" || got[len(got)-1].Domain != "z119.test" {
		t.Errorf("got %d domains, first %v, last %v", len(got), got[0], got[len(got)-1])
	}
	if w.apis.zonePages != 3 {
		t.Errorf("read %d pages, want 3", w.apis.zonePages)
	}
}

func TestFleetDomainsTableAndEmpty(t *testing.T) {
	w := seedWorld(t)
	if err := fleetConnectionDomains(w.env, false); err != nil {
		t.Fatal(err)
	}
	out := w.stdout.String()
	for _, s := range []string{"DOMAIN", "STATUS", "client.test", "pending", zoneC} {
		if !strings.Contains(out, s) {
			t.Errorf("table lacks %q:\n%s", s, out)
		}
	}
	w = newFleetWorld(t)
	w.kv.set(fleetCFSeedPath, map[string]string{"api_token": cfSeedToken})
	w.apis.cfTokens[cfSeedToken] = true
	if err := fleetConnectionDomains(w.env, true); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != "[]" {
		t.Errorf("no zones: %q, want []", got)
	}
}

func TestFleetDomainsWithoutTheSeedToken(t *testing.T) {
	w := newFleetWorld(t)
	err := fleetConnectionDomains(w.env, true)
	if err == nil || err.Error() != "no fleet Cloudflare token in secret/ha-fleet/_cf_seed; apply stacks/cloudflared" {
		t.Errorf("got %v", err)
	}
	if err := useDomain(w, "client.test", ""); err == nil || !strings.Contains(err.Error(), "_cf_seed") {
		t.Errorf("use: got %v", err)
	}
}

// ---- connection use ---------------------------------------------------------------

// The first connection ever: the seed token goes into slot a as current.
func TestFleetUseFirstConnection(t *testing.T) {
	w := seedWorld(t)
	if err := useDomain(w, "client.test", "ha-"); err != nil {
		t.Fatalf("use: %v\nstderr:\n%s", err, w.stderr)
	}
	a := w.kv.data[fleetCFPrefix+"a"]
	want := map[string]string{"state": "current", "domain": "client.test", "host_prefix": "ha-",
		"account_id": acctC, "zone_id": zoneC, "api_token": cfSeedToken}
	if !reflect.DeepEqual(a, want) {
		t.Errorf("slot a = %v", a)
	}
	if b := w.kv.data[fleetCFPrefix+"b"]; b["state"] != "empty" || b["zone_id"] != zoneC {
		t.Errorf("slot b = %v", b)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// With a site on the current connection, use saves the next one with the
// seed token, moves the site and promotes.
func TestFleetUseSwitchesTheFleet(t *testing.T) {
	w := seedWorld(t)
	seedConnections(w, false)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	if err := useDomain(w, "client.test", ""); err != nil {
		t.Fatalf("use: %v\nstderr:\n%s", err, w.stderr)
	}
	a, b := w.kv.data[fleetCFPrefix+"a"], w.kv.data[fleetCFPrefix+"b"]
	wantB := map[string]string{"state": "current", "domain": "client.test", "host_prefix": "",
		"account_id": acctC, "zone_id": zoneC, "api_token": cfSeedToken}
	if !reflect.DeepEqual(b, wantB) {
		t.Errorf("slot b = %v", b)
	}
	if a["state"] != "empty" || a["api_token"] != cfSeedToken {
		t.Errorf("slot a = %v", a)
	}
	site := w.kv.sites(t)["a1"]
	if site.live().Slot != "b" || len(site.Tunnels) != 1 {
		t.Errorf("a1 tunnels = %v", site.Tunnels)
	}
	if got := w.kv.data[fleetVaultPrefix+"a1"]["hostname"]; got != "a1.client.test" {
		t.Errorf("hostname = %s", got)
	}
	if !strings.Contains(w.stdout.String(), "client.test (slot b) is current") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// The current zone with another host prefix is a switch too.
func TestFleetUseAnotherPrefixOfTheCurrentZone(t *testing.T) {
	w := seedWorld(t)
	if err := useDomain(w, "client.test", ""); err != nil {
		t.Fatal(err)
	}
	if err := useDomain(w, "client.test", "ha-"); err != nil {
		t.Fatalf("use: %v", err)
	}
	if b := w.kv.data[fleetCFPrefix+"b"]; b["state"] != "current" || b["host_prefix"] != "ha-" {
		t.Errorf("slot b = %v", b)
	}
}

// The same zone and prefix as the current connection changes nothing.
func TestFleetUseTheCurrentConnectionIsANoOp(t *testing.T) {
	w := seedWorld(t)
	if err := useDomain(w, "client.test", "ha-"); err != nil {
		t.Fatal(err)
	}
	w.stdout.Reset()
	puts, calls := len(w.kv.puts), len(w.hl.calls)
	if err := useDomain(w, "client.test", "ha-"); err != nil {
		t.Fatalf("use again: %v", err)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != "the fleet already uses ha-<site>.client.test" {
		t.Errorf("stdout = %q", got)
	}
	if len(w.kv.puts) != puts || len(w.hl.calls) != calls {
		t.Errorf("wrote %v, ran %v", w.kv.puts[puts:], w.hl.calls[calls:])
	}
}

// A refused use saves no connection and applies nothing.
func TestFleetUseRefusals(t *testing.T) {
	cases := map[string]struct {
		setup  func(w *fleetWorld)
		domain string
		want   []string
	}{
		"unknown domain": {domain: "nope.test",
			want: []string{"nope.test", "client.test, other.test, pending.test", "invite", "Administrator"}},
		"subdomain of a zone": {domain: "fleet.client.test",
			want: []string{"fleet.client.test", "invite"}},
		"pending domain": {domain: "pending.test",
			want: []string{"pending.test is not active in Cloudflare yet (status pending): its nameservers must point at Cloudflare first"}},
		"zone rate-limit taken": {domain: "client.test", setup: func(w *fleetWorld) {
			w.apis.cfZones[zoneC] = fakeCFZone{name: "client.test", account: acctC, ruleset: "theirs"}
		}, want: []string{"rate-limit"}},
		"seed token refused": {domain: "client.test", setup: func(w *fleetWorld) { delete(w.apis.cfTokens, cfSeedToken) },
			want: []string{"HTTP 403"}},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			w := seedWorld(t)
			if c.setup != nil {
				c.setup(w)
			}
			err := useDomain(w, c.domain, "")
			if err == nil {
				t.Fatalf("want %q, got no error", c.want)
			}
			for _, s := range c.want {
				if !strings.Contains(err.Error(), s) {
					t.Errorf("want %q in %v", s, err)
				}
			}
			if len(w.kv.puts) != 0 || len(w.hl.calls) != 0 {
				t.Errorf("wrote %v, ran %v", w.kv.puts, w.hl.calls)
			}
			assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
		})
	}
}
