package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

func connOpts(domain, prefix, account, zone, token string) fleetConnOpts {
	return fleetConnOpts{Domain: domain, HostPrefix: prefix, AccountID: account, ZoneID: zone, Token: token}
}

func TestFleetConnectionSaveFirstMakesACurrentAndBEmpty(t *testing.T) {
	w := newFleetWorld(t)
	w.apis.cfTokens[cfTokenA] = true
	w.apis.cfZones[zoneA] = fakeCFZone{name: "example.test", account: acctA}
	if err := fleetConnectionSave(w.env, connOpts("example.test", "fleet-", acctA, zoneA, cfTokenA)); err != nil {
		t.Fatalf("save: %v", err)
	}
	a, b := w.kv.data[fleetCFPrefix+"a"], w.kv.data[fleetCFPrefix+"b"]
	wantA := map[string]string{"state": "current", "domain": "example.test", "host_prefix": "fleet-",
		"account_id": acctA, "zone_id": zoneA, "api_token": cfTokenA}
	wantB := map[string]string{"state": "empty", "domain": "", "host_prefix": "",
		"account_id": acctA, "zone_id": zoneA, "api_token": cfTokenA}
	if !reflect.DeepEqual(a, wantA) || !reflect.DeepEqual(b, wantB) {
		t.Errorf("slots\n a %v\n b %v", a, b)
	}
	if w.apis.cfCalls != 2 {
		t.Errorf("want the zone and ruleset checks, got %d Cloudflare calls", w.apis.cfCalls)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetConnectionSaveNext(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	if err := fleetConnectionSave(w.env, connOpts("next.example.test", "fleetb-", acctB, zoneB, cfTokenB)); err != nil {
		t.Fatalf("save: %v", err)
	}
	b := w.kv.data[fleetCFPrefix+"b"]
	if b["state"] != "next" || b["domain"] != "next.example.test" || b["api_token"] != cfTokenB || b["account_id"] != acctB {
		t.Errorf("slot b = %v", b)
	}
	if w.kv.data[fleetCFPrefix+"a"]["state"] != "current" {
		t.Error("slot a changed")
	}
	if !strings.Contains(w.stdout.String(), "tunnel move") {
		t.Errorf("output:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String())
}

func TestFleetConnectionSaveRefusals(t *testing.T) {
	cases := map[string]struct {
		setup func(w *fleetWorld)
		opts  fleetConnOpts
		want  string
	}{
		"zone in another account": {
			opts: connOpts("next.example.test", "fleetb-", acctA, zoneB, cfTokenB), want: "is in account",
		},
		"domain outside the zone": {
			opts: connOpts("other.test", "fleetb-", acctB, zoneB, cfTokenB), want: "not in zone",
		},
		"foreign rate-limit ruleset": {
			setup: func(w *fleetWorld) {
				z := w.apis.cfZones[zoneB]
				z.ruleset = "client's own rules"
				w.apis.cfZones[zoneB] = z
			},
			opts: connOpts("next.example.test", "fleetb-", acctB, zoneB, cfTokenB), want: "rate-limit rules",
		},
		"token Cloudflare refuses": {
			opts: connOpts("next.example.test", "fleetb-", acctB, zoneB, "SECRET-wrong-token-000000"), want: "HTTP 403",
		},
		"same names as the current connection": {
			opts: connOpts("example.test", "fleet-", acctA, zoneA, cfTokenA), want: "is the current connection",
		},
		"a site still uses the slot": {
			setup: func(w *fleetWorld) {
				w.kv.set(fleetSitesPath, map[string]string{"sites": `{"a1":{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia","tunnels":[{"slot":"a","gen":1},{"slot":"b","gen":1}]}}`})
			},
			opts: connOpts("third.example.test", "", acctB, zoneB, cfTokenB), want: "still carries the tunnels of a1",
		},
	}
	for name, c := range cases {
		t.Run(name, func(t *testing.T) {
			w := newFleetWorld(t)
			seedConnections(w, false)
			if c.setup != nil {
				c.setup(w)
			}
			before := w.kv.data[fleetCFPrefix+"b"]
			err := fleetConnectionSave(w.env, c.opts)
			if err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("want an error with %q, got %v", c.want, err)
			}
			if !reflect.DeepEqual(w.kv.data[fleetCFPrefix+"b"], before) {
				t.Error("a refused save wrote slot b")
			}
			assertNoSecrets(t, err.Error())
		})
	}
}

func TestFleetConnectionPromote(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	w.kv.set(fleetSitesPath, map[string]string{"sites": `{"a1":{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia"}}`})

	// a1 has no tunnel list, so it is in slot a: refused.
	err := fleetConnectionPromote(w.env)
	if err == nil || !strings.Contains(err.Error(), "a1") || !strings.Contains(err.Error(), "tunnel move --all next.example.test") {
		t.Fatalf("want a refusal naming a1, got %v", err)
	}
	if len(w.hl.calls) != 0 {
		t.Error("a refused promote applied")
	}

	w.kv.set(fleetSitesPath, map[string]string{"sites": `{"a1":{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia","tunnels":[{"slot":"b","gen":1}]}}`})
	if err := fleetConnectionPromote(w.env); err != nil {
		t.Fatalf("promote: %v", err)
	}
	a, b := w.kv.data[fleetCFPrefix+"a"], w.kv.data[fleetCFPrefix+"b"]
	if a["state"] != "empty" || a["domain"] != "" || a["host_prefix"] != "" || a["account_id"] != acctB || a["api_token"] != cfTokenB {
		t.Errorf("slot a = %v, want empty with b's account and token", a)
	}
	if b["state"] != "current" || b["domain"] != "next.example.test" {
		t.Errorf("slot b = %v", b)
	}
	if applies(w.hl.calls) != 1 {
		t.Errorf("homelab calls = %q", w.hl.calls)
	}
	if err := fleetConnectionPromote(w.env); err == nil {
		t.Error("a second promote with no next connection did not fail")
	}
}

func TestFleetConnectionPromoteFinishesAHalfDoneOne(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	// The first write of a promote landed; the second did not.
	w.kv.set(fleetCFPrefix+"a", map[string]string{"state": "empty", "domain": "", "host_prefix": "",
		"account_id": acctB, "zone_id": zoneB, "api_token": cfTokenB})
	if err := fleetConnectionSave(w.env, connOpts("x.example.test", "", acctB, zoneB, cfTokenB)); err == nil ||
		!strings.Contains(err.Error(), "promote") {
		t.Errorf("save with no current slot: want a promote hint, got %v", err)
	}
	if err := fleetConnectionPromote(w.env); err != nil {
		t.Fatalf("promote: %v", err)
	}
	if w.kv.data[fleetCFPrefix+"b"]["state"] != "current" || w.kv.data[fleetCFPrefix+"a"]["state"] != "empty" {
		t.Errorf("slots a %v, b %v", w.kv.data[fleetCFPrefix+"a"], w.kv.data[fleetCFPrefix+"b"])
	}
}

func TestFleetConnectionListNeverShowsTheToken(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetConnectionList(w.env, true); err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(w.stdout.String()) != "[]" {
		t.Errorf("no slots: %q, want []", w.stdout)
	}
	seedConnections(w, true)
	w.stdout.Reset()
	if err := fleetConnectionList(w.env, true); err != nil {
		t.Fatal(err)
	}
	var rows []map[string]string
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatal(err)
	}
	want := []map[string]string{
		{"slot": "a", "state": "current", "domain": "example.test", "host_prefix": "fleet-", "account_id": acctA, "zone_id": zoneA},
		{"slot": "b", "state": "next", "domain": "next.example.test", "host_prefix": "fleetb-", "account_id": acctB, "zone_id": zoneB},
	}
	if !reflect.DeepEqual(rows, want) {
		t.Errorf("rows\n got %v\nwant %v", rows, want)
	}
	if err := fleetConnectionList(w.env, false); err != nil {
		t.Fatal(err)
	}
	assertNoSecrets(t, w.stdout.String())
}

func TestFleetSlotRecordIsChecked(t *testing.T) {
	w := newFleetWorld(t)
	w.kv.set(fleetCFPrefix+"a", map[string]string{"state": "current", "domain": "example.test", "host_prefix": "",
		"account_id": acctA, "zone_id": zoneA, "api_token": cfTokenA, "note": "x"})
	if _, err := readFleetSlots(w.kv); err == nil || !strings.Contains(err.Error(), `"note"`) {
		t.Errorf("unknown key: %v", err)
	}
	w.kv.set(fleetCFPrefix+"a", map[string]string{"state": "live", "domain": "example.test", "host_prefix": "",
		"account_id": acctA, "zone_id": zoneA, "api_token": cfTokenA})
	if _, err := readFleetSlots(w.kv); err == nil {
		t.Error("state live accepted")
	}
}

func TestParseFleetConnSaveArgs(t *testing.T) {
	o, err := parseFleetConnSaveArgs([]string{"--domain", "Example.test", "--host-prefix=", "--account-id", acctA, "--zone-id=" + strings.ToUpper(zoneA)})
	if err != nil || o.Domain != "example.test" || o.HostPrefix != "" || o.ZoneID != zoneA {
		t.Fatalf("got %+v %v", o, err)
	}
	base := []string{"--domain", "example.test", "--host-prefix", "fleet-", "--account-id", acctA, "--zone-id", zoneA}
	bad := map[string][]string{
		"missing prefix":   {"--domain", "example.test", "--account-id", acctA, "--zone-id", zoneA},
		"dot in prefix":    {"--domain", "example.test", "--host-prefix", "fleet.", "--account-id", acctA, "--zone-id", zoneA},
		"short account":    {"--domain", "example.test", "--host-prefix", "", "--account-id", "abc", "--zone-id", zoneA},
		"bad domain":       {"--domain", "example", "--host-prefix", "", "--account-id", acctA, "--zone-id", zoneA},
		"token in argv":    append(base, "SECRET-token"),
		"unknown flag":     append(base, "--api-token", "x"),
		"valueless domain": {"--domain"},
	}
	for name, args := range bad {
		if _, err := parseFleetConnSaveArgs(args); err == nil {
			t.Errorf("%s: %v parsed", name, args)
		}
	}
	if tok, err := checkFleetToken("  " + cfTokenA + "\n"); err != nil || tok != cfTokenA {
		t.Errorf("token: %q %v", tok, err)
	}
	for _, bad := range []string{"", "short", "two words in a line here", "a\nb-0123456789012345678"} {
		if _, err := checkFleetToken(bad); err == nil {
			t.Errorf("token %q accepted", bad)
		}
	}
}
