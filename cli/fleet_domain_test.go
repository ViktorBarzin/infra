package main

import (
	"encoding/json"
	"fmt"
	"reflect"
	"strings"
	"testing"
)

func setDomain(w *fleetWorld, slug, domain, prefix string) error {
	return fleetDomainSet(w.env, fleetSetOpts{Slug: slug, Pick: fleetPick{Domain: domain, HostPrefix: prefix}})
}

func setDefault(w *fleetWorld, slug string) error {
	return fleetDomainSet(w.env, fleetSetOpts{Slug: slug, Default: true})
}

func defaultDomain(w *fleetWorld, domain, prefix string) error {
	return fleetDomainDefault(w.env, fleetPick{Domain: domain, HostPrefix: prefix})
}

func withPrefix(p fleetPlace, prefix string) fleetPlace {
	p.HostPrefix = prefix
	return p
}

func tunnelAt(gen int, p fleetPlace) fleetTunnel {
	return fleetTunnel{Gen: gen, fleetPlace: p}
}

// ---- arguments ----------------------------------------------------------------

func TestParseFleetDomainArgs(t *testing.T) {
	for _, args := range [][]string{
		{"Example.Test", "--host-prefix=Fleet-"},
		{"example.test", "--host-prefix", "fleet-"},
	} {
		got, err := parseFleetDomainDefaultArgs(args)
		if err != nil || got != (fleetPick{Domain: "example.test", HostPrefix: "fleet-"}) {
			t.Errorf("%v: %+v, %v", args, got, err)
		}
	}
	for _, args := range [][]string{{"example.test"}, {"example.test", "--host-prefix="}, {"example.test", "--host-prefix", ""}} {
		if got, err := parseFleetDomainDefaultArgs(args); err != nil || got != (fleetPick{Domain: "example.test"}) {
			t.Errorf("%v: %+v, %v", args, got, err)
		}
	}
	for _, args := range [][]string{{}, {"nodot"}, {"a.test", "b.test"}, {"a.test", "--host-prefix=a.b"}, {"a.test", "--host-prefix"}, {"a.test", "--default"}} {
		if _, err := parseFleetDomainDefaultArgs(args); err == nil {
			t.Errorf("default %v parsed", args)
		}
	}

	set, err := parseFleetDomainSetArgs([]string{"a1", "client.test", "--host-prefix=ha-"})
	if err != nil || set != (fleetSetOpts{Slug: "a1", Pick: fleetPick{Domain: "client.test", HostPrefix: "ha-"}}) {
		t.Errorf("set: %+v, %v", set, err)
	}
	set, err = parseFleetDomainSetArgs([]string{"a1", "--default"})
	if err != nil || set != (fleetSetOpts{Slug: "a1", Default: true}) {
		t.Errorf("set --default: %+v, %v", set, err)
	}
	for _, args := range [][]string{{"a1"}, {"a1", "client.test", "--default"}, {"a1", "--default", "--host-prefix=x-"}, {"A1", "client.test"}, {"a1", "client.test", "x.test"}} {
		if _, err := parseFleetDomainSetArgs(args); err == nil {
			t.Errorf("set %v parsed", args)
		}
	}

	add, err := parseFleetAddArgs([]string{"a1", "ABC1234", "--profile=wyse-5070", "--domain=Client.Test", "--host-prefix=ha-"})
	if err != nil || add.Domain != "client.test" || add.HostPrefix != "ha-" || add.Profile != "wyse-5070" {
		t.Errorf("add: %+v, %v", add, err)
	}
	if _, err := parseFleetAddArgs([]string{"a1", "ABC1234", "--profile", "x", "--host-prefix", "ha-"}); err == nil ||
		!strings.Contains(err.Error(), "--domain") {
		t.Errorf("add --host-prefix without --domain: %v", err)
	}
}

// ---- domain list ----------------------------------------------------------------

// --json is one object: the default, and every zone the token sees sorted
// by domain, lower case, with Cloudflare's status. A zone the fleet cannot
// use (a bad id or name) is left out.
func TestFleetDomainListJSON(t *testing.T) {
	w := newFleetWorld(t)
	w.apis.cfZones[strings.Repeat("e", 32)] = fakeCFZone{name: "Other.Test", account: acctC}
	w.apis.cfZones["not-a-zone-id"] = fakeCFZone{name: "bad-id.test", account: acctC}
	w.apis.cfZones[strings.Repeat("9", 32)] = fakeCFZone{name: "localhost", account: acctC}
	if err := fleetDomainList(w.env, true); err != nil {
		t.Fatal(err)
	}
	var got map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &got); err != nil {
		t.Fatalf("%v:\n%s", err, w.stdout)
	}
	want := map[string]any{
		"default": map[string]any{"domain": "example.test", "host_prefix": "fleet-", "account_id": acctA, "zone_id": zoneA},
		"available": []any{
			map[string]any{"domain": "client.test", "status": "active", "account_id": acctC, "zone_id": zoneC},
			map[string]any{"domain": "example.test", "status": "active", "account_id": acctA, "zone_id": zoneA},
			map[string]any{"domain": "other.test", "status": "active", "account_id": acctC, "zone_id": strings.Repeat("e", 32)},
			map[string]any{"domain": "pending.test", "status": "pending", "account_id": acctC, "zone_id": zoneP},
		},
	}
	if !reflect.DeepEqual(got, want) {
		t.Errorf("domain list\n got %v\nwant %v", got, want)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetDomainListWithNoDefaultAndNoZones(t *testing.T) {
	w := newFleetWorld(t)
	delete(w.kv.data, fleetDefaultPath)
	w.apis.cfZones = map[string]fakeCFZone{}
	if err := fleetDomainList(w.env, true); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != `{"default":null,"available":[]}` {
		t.Errorf("got %s", got)
	}
}

// More zones than one page holds: every page is read.
func TestFleetDomainListReadsEveryPage(t *testing.T) {
	w := newFleetWorld(t)
	for i := 0; i < 120; i++ {
		w.apis.cfZones[fmt.Sprintf("%032x", i+1)] = fakeCFZone{name: fmt.Sprintf("z%03d.test", i), account: acctC}
	}
	if err := fleetDomainList(w.env, true); err != nil {
		t.Fatal(err)
	}
	var got struct{ Available []fleetDomain }
	if err := json.Unmarshal(w.stdout.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if len(got.Available) != 123 || got.Available[0].Domain != "client.test" || got.Available[122].Domain != "z119.test" {
		t.Errorf("got %d domains", len(got.Available))
	}
	if w.apis.zonePages != 3 {
		t.Errorf("read %d pages, want 3", w.apis.zonePages)
	}
}

func TestFleetDomainListTable(t *testing.T) {
	w := newFleetWorld(t)
	if err := fleetDomainList(w.env, false); err != nil {
		t.Fatal(err)
	}
	out := w.stdout.String()
	for _, s := range []string{"fleet-<box>.example.test", "DOMAIN", "STATUS", "client.test", "pending", zoneC} {
		if !strings.Contains(out, s) {
			t.Errorf("table lacks %q:\n%s", s, out)
		}
	}
}

func TestFleetDomainVerbsWithoutTheSeedToken(t *testing.T) {
	w := newFleetWorld(t)
	delete(w.kv.data, fleetCFSeedPath)
	want := "no fleet Cloudflare token in secret/ha-fleet/_cf_seed; apply stacks/cloudflared"
	if err := fleetDomainList(w.env, true); err == nil || err.Error() != want {
		t.Errorf("list: %v", err)
	}
	if err := defaultDomain(w, "client.test", ""); err == nil || err.Error() != want {
		t.Errorf("default: %v", err)
	}
}

// ---- domain default --------------------------------------------------------------

// A new default moves the boxes that follow the default, and only them.
func TestFleetDomainDefaultMovesOnlyTheFollowers(t *testing.T) {
	w := newFleetWorld(t)
	f1 := runningSite(t, w, "f1", "FFF1111", "100.64.0.21", "21")
	own := runningSite(t, w, "o1", "OOO1111", "100.64.0.22", "22")
	if err := setDomain(w, "o1", "client.test", ""); err != nil {
		t.Fatal(err)
	}
	ownTunnels := w.kv.sites(t)["o1"].Tunnels
	own.tokens = nil
	w.apis.cfDeletes = nil
	w.hl.calls = nil
	w.stdout.Reset()

	if err := defaultDomain(w, "client.test", "ha-"); err != nil {
		t.Fatalf("default: %v\nstderr:\n%s", err, w.stderr)
	}
	if got := w.kv.data[fleetDefaultPath]; !reflect.DeepEqual(got, withPrefix(placeC, "ha-").data()) {
		t.Errorf("default record = %v", got)
	}
	sites := w.kv.sites(t)
	if got := sites["f1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{tunnelAt(2, withPrefix(placeC, "ha-"))}) {
		t.Errorf("f1 tunnels = %v", got)
	}
	if got := sites["o1"].Tunnels; !reflect.DeepEqual(got, ownTunnels) {
		t.Errorf("o1 has its own domain but its tunnels changed: %v", got)
	}
	if !reflect.DeepEqual(f1.tokens, []string{"SECRET-tunnel-f1-g2-r0"}) || len(own.tokens) != 0 {
		t.Errorf("tokens pushed: f1 %v, o1 %v", f1.tokens, own.tokens)
	}
	if applies(w.hl.calls) != 2 {
		t.Errorf("want two applies, got %q", w.hl.calls)
	}
	if !reflect.DeepEqual(w.apis.cfDeletes, []string{fakeTunnelID("f1", 1)}) {
		t.Errorf("Cloudflare deletes = %v", w.apis.cfDeletes)
	}
	if w.kv.data[fleetVaultPrefix+"f1"]["hostname"] != "ha-f1.client.test" {
		t.Errorf("f1 hostname = %s", w.kv.data[fleetVaultPrefix+"f1"]["hostname"])
	}
	out := w.stdout.String()
	for _, s := range []string{"the fleet default is now ha-<box>.client.test", "f1: moved to ha-f1.client.test"} {
		if !strings.Contains(out, s) {
			t.Errorf("output lacks %q:\n%s", s, out)
		}
	}
	if strings.Contains(out, "o1") {
		t.Errorf("a box with its own domain is in the output:\n%s", out)
	}
	assertNoSecrets(t, out, w.stderr.String())
}

// The same domain and prefix as the default changes nothing.
func TestFleetDomainDefaultTheSameIsANoOp(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	puts := len(w.kv.puts)
	if err := defaultDomain(w, "example.test", "fleet-"); err != nil {
		t.Fatal(err)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != "the fleet default is already fleet-<box>.example.test" {
		t.Errorf("stdout = %q", got)
	}
	if len(w.kv.puts) != puts || len(w.hl.calls) != 0 {
		t.Errorf("wrote %v, ran %q", w.kv.puts[puts:], w.hl.calls)
	}
}

// The first default, with no record yet.
func TestFleetDomainDefaultFirstTime(t *testing.T) {
	w := newFleetWorld(t)
	delete(w.kv.data, fleetDefaultPath)
	if err := defaultDomain(w, "example.test", "fleet-"); err != nil {
		t.Fatal(err)
	}
	if got := w.kv.data[fleetDefaultPath]; !reflect.DeepEqual(got, placeA.data()) {
		t.Errorf("default = %v", got)
	}
	if !strings.Contains(w.stdout.String(), "the fleet default is now fleet-<box>.example.test") || len(w.hl.calls) != 0 {
		t.Errorf("stdout %q, calls %q", w.stdout, w.hl.calls)
	}
}

// A follower whose box does not switch keeps its old tunnel; the same
// command again finishes the move.
func TestFleetDomainDefaultRerunFinishesAFailedMove(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.connects = false

	err := defaultDomain(w, "client.test", "")
	if err == nil || !strings.Contains(err.Error(), "1 of 1") {
		t.Fatalf("want a failed move, got %v", err)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{tunnelAt(1, placeA), tunnelAt(2, placeC)}) {
		t.Errorf("tunnels = %v, want the old one kept", got)
	}
	if applies(w.hl.calls) != 1 || len(w.apis.cfDeletes) != 0 {
		t.Errorf("removed the old tunnel of a box that did not switch: calls %q, deletes %v", w.hl.calls, w.apis.cfDeletes)
	}
	if !strings.Contains(w.stdout.String(), "a1: failed: Cloudflare lists no connection on the new tunnel") {
		t.Errorf("output:\n%s", w.stdout)
	}

	box.connects = true
	w.hl.calls = nil
	w.stdout.Reset()
	if err := defaultDomain(w, "client.test", ""); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{tunnelAt(2, placeC)}) {
		t.Errorf("tunnels after the rerun = %v", got)
	}
	out := w.stdout.String()
	if !strings.Contains(out, "the fleet default is already <box>.client.test") || !strings.Contains(out, "a1: moved to a1.client.test") {
		t.Errorf("rerun output:\n%s", out)
	}

	// Once everything is there, a third run changes nothing.
	w.hl.calls = nil
	w.stdout.Reset()
	if err := defaultDomain(w, "client.test", ""); err != nil || len(w.hl.calls) != 0 {
		t.Errorf("third run: %v, calls %q", err, w.hl.calls)
	}
}

// A refused pick writes nothing and applies nothing.
func TestFleetDomainPickRefusals(t *testing.T) {
	cases := map[string]struct {
		setup  func(w *fleetWorld)
		domain string
		want   []string
	}{
		"unknown domain": {domain: "nope.test",
			want: []string{"nope.test", "client.test, example.test, pending.test", "invite", "Administrator"}},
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
	verbs := map[string]func(w *fleetWorld, domain string) error{
		"default": func(w *fleetWorld, d string) error { return defaultDomain(w, d, "") },
		"set":     func(w *fleetWorld, d string) error { return setDomain(w, "a1", d, "") },
		"add": func(w *fleetWorld, d string) error {
			o := addOpts("n1", "NNN1111", "wyse-5070")
			o.Domain, o.NoVaultwarden = d, true
			return fleetAdd(w.env, o)
		},
	}
	for name, c := range cases {
		for verb, run := range verbs {
			t.Run(verb+"/"+name, func(t *testing.T) {
				w := newFleetWorld(t)
				runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
				if c.setup != nil {
					c.setup(w)
				}
				puts, deflt := len(w.kv.puts), w.kv.data[fleetDefaultPath]
				err := run(w, c.domain)
				if err == nil {
					t.Fatalf("want %q, got no error", c.want)
				}
				for _, s := range c.want {
					if !strings.Contains(err.Error(), s) {
						t.Errorf("want %q in %v", s, err)
					}
				}
				if len(w.kv.puts) != puts || len(w.hl.calls) != 0 || !reflect.DeepEqual(w.kv.data[fleetDefaultPath], deflt) {
					t.Errorf("wrote %v, ran %q", w.kv.puts[puts:], w.hl.calls)
				}
				assertNoSecrets(t, err.Error(), w.stdout.String(), w.stderr.String())
			})
		}
	}
}

// ---- domain set ---------------------------------------------------------------------

// A box's own domain moves that box only.
func TestFleetDomainSetMovesOneBox(t *testing.T) {
	w := newFleetWorld(t)
	a1 := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	b2 := runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")

	if err := setDomain(w, "a1", "client.test", "ha-"); err != nil {
		t.Fatalf("set: %v\nstderr:\n%s", err, w.stderr)
	}
	sites := w.kv.sites(t)
	if own := sites["a1"].Own; own == nil || *own != withPrefix(placeC, "ha-") {
		t.Errorf("a1 own domain = %v", own)
	}
	if got := sites["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{tunnelAt(2, withPrefix(placeC, "ha-"))}) {
		t.Errorf("a1 tunnels = %v", got)
	}
	if sites["b2"].Own != nil || !reflect.DeepEqual(sites["b2"].Tunnels, []fleetTunnel{tunnelAt(1, placeA)}) {
		t.Errorf("b2 changed: %+v", sites["b2"])
	}
	if len(a1.tokens) != 1 || len(b2.tokens) != 0 {
		t.Errorf("tokens pushed: a1 %v, b2 %v", a1.tokens, b2.tokens)
	}
	if got := strings.TrimSpace(w.stdout.String()); got != "a1: moved to ha-a1.client.test" {
		t.Errorf("stdout = %q", got)
	}
	if !reflect.DeepEqual(w.kv.data[fleetDefaultPath], placeA.data()) {
		t.Error("set changed the default")
	}

	// And back to the fleet default.
	w.stdout.Reset()
	a1.tokens = nil
	if err := setDefault(w, "a1"); err != nil {
		t.Fatalf("set --default: %v", err)
	}
	sites = w.kv.sites(t)
	if sites["a1"].Own != nil || !reflect.DeepEqual(sites["a1"].Tunnels, []fleetTunnel{tunnelAt(3, placeA)}) {
		t.Errorf("a1 after --default: %+v", sites["a1"])
	}
	if got := strings.TrimSpace(w.stdout.String()); got != "a1: moved to fleet-a1.example.test" {
		t.Errorf("stdout = %q", got)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

// Naming the domain and prefix a box already has records the choice and
// moves nothing.
func TestFleetDomainSetWithTheSameHostnameMovesNothing(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	if err := setDomain(w, "a1", "example.test", "fleet-"); err != nil {
		t.Fatal(err)
	}
	site := w.kv.sites(t)["a1"]
	if site.Own == nil || *site.Own != placeA || !reflect.DeepEqual(site.Tunnels, []fleetTunnel{tunnelAt(1, placeA)}) {
		t.Errorf("site = %+v", site)
	}
	if len(w.hl.calls) != 0 || strings.TrimSpace(w.stdout.String()) != "a1: already at fleet-a1.example.test" {
		t.Errorf("calls %q, stdout %q", w.hl.calls, w.stdout)
	}

	// --default on a box whose own domain is the default moves nothing
	// either, and a second --default writes nothing.
	if err := setDefault(w, "a1"); err != nil {
		t.Fatal(err)
	}
	puts := len(w.kv.puts)
	if err := setDefault(w, "a1"); err != nil {
		t.Fatal(err)
	}
	if w.kv.sites(t)["a1"].Own != nil || len(w.kv.puts) != puts || len(w.hl.calls) != 0 {
		t.Errorf("own %v, puts %v, calls %q", w.kv.sites(t)["a1"].Own, w.kv.puts[puts:], w.hl.calls)
	}
}

func TestFleetDomainSetRefusesAnUnreachableBoxBeforeAnyWrite(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.apis.nodes[0].Online = false
	puts := len(w.kv.puts)
	err := setDomain(w, "a1", "client.test", "")
	if err == nil || !strings.Contains(err.Error(), "neither online") {
		t.Fatalf("want a not-reachable error, got %v", err)
	}
	if len(w.kv.puts) != puts || len(w.hl.calls) != 0 {
		t.Error("a refused set wrote or applied")
	}
}

func TestFleetDomainSetRefusals(t *testing.T) {
	w := newFleetWorld(t)
	if err := setDomain(w, "zz", "client.test", ""); err == nil || !strings.Contains(err.Error(), "not in the site list") {
		t.Errorf("unknown site: %v", err)
	}
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	if err := setDomain(w, "a1", "client.test", ""); err != nil {
		t.Fatal(err)
	}
	delete(w.kv.data, fleetDefaultPath)
	puts := len(w.kv.puts)
	if err := setDefault(w, "a1"); err == nil || !strings.Contains(err.Error(), "no fleet default") {
		t.Errorf("--default with no default: %v", err)
	}
	if len(w.kv.puts) != puts {
		t.Error("a refused --default wrote")
	}
}

// A move that failed and is then pointed back at the old place goes back to
// the old tunnel, which the box still runs, instead of making a third one.
func TestFleetDomainSetBackAfterAFailedMoveReusesTheOldTunnel(t *testing.T) {
	w := newFleetWorld(t)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.connects = false
	if err := setDomain(w, "a1", "client.test", ""); err == nil {
		t.Fatal("want a failed move")
	}
	box.connects = true
	box.tokens = nil
	if err := setDefault(w, "a1"); err != nil {
		t.Fatalf("back to the default: %v\nstdout:\n%s", err, w.stdout)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{tunnelAt(1, placeA)}) {
		t.Errorf("tunnels = %v, want the first one only", got)
	}
	if !reflect.DeepEqual(box.tokens, []string{"SECRET-tunnel-a1-g1-r0"}) {
		t.Errorf("tokens pushed = %v", box.tokens)
	}
}

// ---- fleet add -------------------------------------------------------------------

func TestFleetAddFollowsTheDefaultOrTakesItsOwnDomain(t *testing.T) {
	w := newFleetWorld(t)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	if s := w.kv.sites(t)["a1"]; s.Own != nil || !reflect.DeepEqual(s.Tunnels, []fleetTunnel{tunnelAt(1, placeA)}) {
		t.Errorf("a1 = %+v", s)
	}

	c := addOpts("c1", "CCC1111", "wyse-5070")
	c.Domain, c.HostPrefix, c.NoVaultwarden = "client.test", "ha-", true
	w.stdout.Reset()
	if err := fleetAdd(w.env, c); err != nil {
		t.Fatal(err)
	}
	want := withPrefix(placeC, "ha-")
	if s := w.kv.sites(t)["c1"]; s.Own == nil || *s.Own != want || !reflect.DeepEqual(s.Tunnels, []fleetTunnel{tunnelAt(1, want)}) {
		t.Errorf("c1 = %+v", s)
	}
	if !strings.Contains(w.stdout.String(), "https://ha-c1.client.test") {
		t.Errorf("output:\n%s", w.stdout)
	}

	// A re-arm keeps the box where it is; another domain is a domain set.
	if err := fleetAdd(w.env, c); err != nil {
		t.Fatalf("re-arm: %v", err)
	}
	c.Domain, c.HostPrefix = "example.test", ""
	if err := fleetAdd(w.env, c); err == nil || !strings.Contains(err.Error(), "homelab fleet domain set") {
		t.Errorf("re-arm with another domain: %v", err)
	}
}

func TestFleetAddRefusesWithoutADefaultOrADomain(t *testing.T) {
	w := newFleetWorld(t)
	delete(w.kv.data, fleetDefaultPath)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	err := fleetAdd(w.env, o)
	if err == nil || !strings.Contains(err.Error(), "homelab fleet domain default") {
		t.Fatalf("want a no-default refusal, got %v", err)
	}
	if len(w.kv.puts) != 0 || len(w.hl.calls) != 0 {
		t.Errorf("wrote %v, ran %q", w.kv.puts, w.hl.calls)
	}
	o.Domain, o.NoVaultwarden = "client.test", true
	if err := fleetAdd(w.env, o); err != nil {
		t.Errorf("add with --domain and no default: %v", err)
	}
}

// ---- the site list --------------------------------------------------------------

func TestFleetSiteListIsChecked(t *testing.T) {
	good := `{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia","tunnels":[` +
		`{"gen":1,"rotation":0,"domain":"example.test","host_prefix":"fleet-","account_id":"` + acctA + `","zone_id":"` + zoneA + `"}]}`
	sites, err := parseFleetSites(`{"a1":` + good + `}`)
	if err != nil || sites["a1"].live() != tunnelAt(1, placeA) {
		t.Fatalf("good: %v %v", sites, err)
	}
	for name, raw := range map[string]string{
		"no tunnels":   `{"a1":{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia"}}`,
		"repeated gen": `{"a1":{"serial":"ABC1234","profile":"p","tunnels":[{"gen":1,"domain":"example.test","account_id":"` + acctA + `","zone_id":"` + zoneA + `"},{"gen":1,"domain":"example.test","account_id":"` + acctA + `","zone_id":"` + zoneA + `"}]}}`,
		"bad zone":     `{"a1":{"serial":"ABC1234","profile":"p","tunnels":[{"gen":1,"domain":"example.test","account_id":"` + acctA + `","zone_id":"x"}]}}`,
		"old slots":    `{"a1":{"serial":"ABC1234","profile":"p","tunnels":[{"slot":"a","gen":1}]}}`,
	} {
		if _, err := parseFleetSites(raw); err == nil {
			t.Errorf("%s parsed", name)
		}
	}
}
