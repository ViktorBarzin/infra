package main

import (
	"reflect"
	"strings"
	"testing"
)

// ---- fleet exempt ------------------------------------------------------------------

func TestParseFleetExemptArgs(t *testing.T) {
	for _, c := range []struct {
		args   []string
		addr   string
		remove bool
	}{
		{[]string{"a1", "192.168.1.50"}, "192.168.1.50", false},
		{[]string{"a1", "10.0.0.1", "--remove"}, "10.0.0.1", true},
		{[]string{"--remove", "a1", "172.16.4.2"}, "172.16.4.2", true},
		{[]string{"a1", "fd00:1::/64"}, "fd00:1::/64", false},
		// An address inside the /64 names the /64, in its short form.
		{[]string{"a1", "FD00:0001:0:0:1c2d:3e4f:5a6b:7c8d/64"}, "fd00:1::/64", false},
		{[]string{"a1", "2001:db8:5:6::/64"}, "2001:db8:5:6::/64", false},
	} {
		got, err := parseFleetExemptArgs(c.args)
		if err != nil {
			t.Errorf("%q: %v", c.args, err)
			continue
		}
		if got.Slug != "a1" || got.Addr != c.addr || got.Remove != c.remove {
			t.Errorf("%q = %+v, want %s remove=%v", c.args, got, c.addr, c.remove)
		}
	}
	for _, args := range [][]string{
		{"a1"},
		{"a1", "192.168.1.50", "10.0.0.1"},
		{"Bad", "192.168.1.50"},
		{"a1", "192.168.1.50", "--force"},
		{"a1", "192.168.1.50", "--remove=yes"},
		{"a1", "192.168.1.0/24"},
		{"a1", "192.168.1.50/32"},
		{"a1", "192.168.001.050"},
		{"a1", "fd00:1::5"},
		{"a1", "fd00:1::/48"},
		{"a1", "fd00:1::/128"},
		{"a1", "::ffff:192.168.1.50"},
		{"a1", "ha.example.test"},
		{"a1", "0.0.0.0"},
		{"a1", "127.0.0.1"},
		{"a1", "224.0.0.251"},
		{"a1", "255.255.255.255"},
		{"a1", "169.254.10.10"},
		{"a1", "fe80::/64"},
		{"a1", "ff02::/64"},
		{"a1", "::/64"},
	} {
		if got, err := parseFleetExemptArgs(args); err == nil {
			t.Errorf("%q parsed as %+v", args, got)
		}
	}
}

func TestFleetExemptAddsAndRemovesAnAddress(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")
	before := w.kv.sites(t)

	for _, addr := range []string{"192.168.1.50", "fd00:1::/64", "10.0.0.9"} {
		if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: addr}); err != nil {
			t.Fatalf("exempt %s: %v", addr, err)
		}
	}
	sites := w.kv.sites(t)
	if got := sites["a1"].Exempt; !reflect.DeepEqual(got, []string{"10.0.0.9", "192.168.1.50", "fd00:1::/64"}) {
		t.Errorf("a1 exempt = %v", got)
	}
	// Nothing else of the site, and no other site, changed.
	a1 := sites["a1"]
	a1.Exempt = nil
	if !a1.equal(before["a1"]) || !sites["b2"].equal(before["b2"]) || len(sites["b2"].Exempt) != 0 {
		t.Errorf("sites = %+v, before %+v", sites, before)
	}
	if applies(w.hl.calls) != 3 {
		t.Errorf("homelab calls = %q, want one apply per change", w.hl.calls)
	}
	if out := w.stdout.String(); !strings.Contains(out, "a1: exempt 10.0.0.9, 192.168.1.50, fd00:1::/64") {
		t.Errorf("stdout:\n%s", out)
	}

	w.stdout.Reset()
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50", Remove: true}); err != nil {
		t.Fatal(err)
	}
	if got := w.kv.sites(t)["a1"].Exempt; !reflect.DeepEqual(got, []string{"10.0.0.9", "fd00:1::/64"}) {
		t.Errorf("a1 exempt after remove = %v", got)
	}
	for _, addr := range []string{"10.0.0.9", "fd00:1::/64"} {
		if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: addr, Remove: true}); err != nil {
			t.Fatal(err)
		}
	}
	// An empty list leaves the site entry as a site with no exemptions was.
	if raw := w.kv.data[fleetSitesPath]["sites"]; strings.Contains(raw, "exempt") {
		t.Errorf("an empty exempt list stays in _sites: %s", raw)
	}
	if !strings.Contains(w.stdout.String(), "a1: no exempt devices") {
		t.Errorf("stdout:\n%s", w.stdout)
	}
}

// A rerun writes nothing and applies again, so a run whose apply failed is
// finished by running it again.
func TestFleetExemptIsIdempotent(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50"}); err != nil {
		t.Fatal(err)
	}
	puts := len(w.kv.puts)
	w.hl.calls = nil
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50"}); err != nil {
		t.Fatal(err)
	}
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "10.9.9.9", Remove: true}); err != nil {
		t.Fatal(err)
	}
	if len(w.kv.puts) != puts {
		t.Errorf("a no-op exempt wrote the site list: %v", w.kv.puts[puts:])
	}
	if applies(w.hl.calls) != 2 {
		t.Errorf("homelab calls = %q, want an apply on each run", w.hl.calls)
	}
	if !strings.Contains(w.stderr.String(), "already") {
		t.Errorf("stderr:\n%s", w.stderr)
	}
}

func TestFleetExemptResumesAfterAFailedApply(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.hl.applyErr = errFleetNotFound
	err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50"})
	if err == nil || !strings.Contains(err.Error(), "again") {
		t.Fatalf("want an apply error that says to rerun, got %v", err)
	}
	w.hl.applyErr = nil
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50"}); err != nil {
		t.Fatal(err)
	}
	if got := w.kv.sites(t)["a1"].Exempt; !reflect.DeepEqual(got, []string{"192.168.1.50"}) {
		t.Errorf("a1 exempt = %v", got)
	}
}

func TestFleetExemptRefusesAnUnknownSiteBeforeAnyWrite(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	puts := len(w.kv.puts)
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "zz", Addr: "192.168.1.50"}); err == nil || !strings.Contains(err.Error(), "zz") {
		t.Fatalf("want an error naming zz, got %v", err)
	}
	if len(w.kv.puts) != puts || len(w.hl.calls) != 0 {
		t.Errorf("a refused exempt wrote %v or ran %q", w.kv.puts[puts:], w.hl.calls)
	}
}

func TestFleetExemptStopsWhenTheSiteListChangesUnderIt(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.kv.beforePut = func(string) {
		w.kv.beforePut = nil
		sites := w.kv.sites(t)
		s := sites["a1"]
		s.Location = "changed by another writer"
		sites["a1"] = s
		if err := writeFleetSites(w.kv, sites, w.kv.version[fleetSitesPath]); err != nil {
			t.Fatal(err)
		}
	}
	err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50"})
	if err == nil || !strings.Contains(err.Error(), "again") {
		t.Fatalf("want a check-and-set error telling the caller to rerun, got %v", err)
	}
	if got := w.kv.sites(t)["a1"]; got.Location != "changed by another writer" || len(got.Exempt) != 0 {
		t.Errorf("a1 = %+v", got)
	}
	if len(w.hl.calls) != 0 {
		t.Error("applied after a failed site-list write")
	}
}

// Every other site edit keeps the exempt list.
func TestFleetSiteEditsKeepTheExemptList(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	if err := fleetExempt(w.env, fleetExemptOpts{Slug: "a1", Addr: "192.168.1.50"}); err != nil {
		t.Fatal(err)
	}
	o := addOpts("a1", "ABC1234", "sim-qemu")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil { // a re-arm with a new profile
		t.Fatal(err)
	}
	if err := fleetTunnelRotate(w.env, "a1"); err != nil {
		t.Fatal(err)
	}
	if got := w.kv.sites(t)["a1"]; got.Profile != "sim-qemu" || !reflect.DeepEqual(got.Exempt, []string{"192.168.1.50"}) {
		t.Errorf("a1 = %+v, want profile sim-qemu and the exempt list kept", got)
	}
}

func TestReadFleetSitesRefusesABadExemptEntry(t *testing.T) {
	for _, bad := range []string{`["192.168.1.0/24"]`, `["fd00:1::5/64"]`, `["fd00:1::1"]`, `[""]`, `["10.0.0.1","10.0.0.1"]`} {
		kv := newFleetFakeKV()
		kv.set(fleetSitesPath, map[string]string{"sites": `{"a1":{"serial":"ABC1234","profile":"wyse-5070","location":"","timezone":"Europe/Sofia","tunnels":` + fakeTunnelsJSON + `,"exempt":` + bad + `}}`})
		if _, _, err := readFleetSites(kv); err == nil || !strings.Contains(err.Error(), "exempt") {
			t.Errorf("%s: want an error about exempt, got %v", bad, err)
		}
	}
}
