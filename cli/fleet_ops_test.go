package main

import (
	"encoding/json"
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"
)

func TestFleetSSHArgs(t *testing.T) {
	got := fleetSSHArgs("100.64.0.21", "status", "/keys/fleet-ops", "tailscale nc %h %p", "/home/u/.config/homelab/fleet_known_hosts")
	for _, want := range []string{"BatchMode=yes", "StrictHostKeyChecking=accept-new", "ConnectTimeout=10",
		"UserKnownHostsFile=/home/u/.config/homelab/fleet_known_hosts", "ProxyCommand=tailscale nc %h %p", "IdentitiesOnly=yes"} {
		if !slices.Contains(got, want) {
			t.Errorf("ssh args lack %q: %q", want, got)
		}
	}
	if i := slices.Index(got, "-i"); i < 0 || got[i+1] != "/keys/fleet-ops" {
		t.Errorf("ssh args lack -i /keys/fleet-ops: %q", got)
	}
	tail := got[len(got)-2:]
	if !reflect.DeepEqual(tail, []string{"fleet@100.64.0.21", "sudo -n /usr/local/sbin/fleet-ops status"}) {
		t.Errorf("ssh destination and command = %q", tail)
	}
	plain := fleetSSHArgs("100.64.0.21", "run", "", "", "/k")
	for _, a := range plain {
		if a == "-i" || strings.HasPrefix(a, "ProxyCommand=") {
			t.Errorf("no key or proxy set, but ssh args carry %q", a)
		}
	}
}

func TestParseFleetRunState(t *testing.T) {
	good := `{"result":"ok","rc":0,"finished_at":"2026-12-09T11:30:00Z","release":"0123456789abcdef0123456789abcdef01234567","ha_version":"2026.12.1"}`
	var r fleetRunState
	if err := json.Unmarshal([]byte(good), &r); err != nil || r.check() != nil {
		t.Fatalf("good status refused: %v %v", err, r.check())
	}
	nulls := `{"result":"unknown","rc":null,"finished_at":null,"release":null,"ha_version":null}`
	r = fleetRunState{}
	if err := json.Unmarshal([]byte(nulls), &r); err != nil || r.check() != nil {
		t.Fatalf("all-null status refused: %v %v", err, r.check())
	}
	for _, bad := range []string{
		`{"result":"great","rc":0}`,
		`{"result":"ok","finished_at":"yesterday"}`,
		`{"result":"ok","release":"main"}`,
		`{"result":"ok","ha_version":"<script>"}`,
	} {
		r = fleetRunState{}
		if err := json.Unmarshal([]byte(bad), &r); err == nil && r.check() == nil {
			t.Errorf("accepted %s", bad)
		}
	}
}

func TestFleetStatusAsksEveryOnlineBox(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	b2 := runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")
	runningSite(t, w, "c3", "CCC3333", "100.64.0.23", "23")
	d4 := runningSite(t, w, "d4", "DDD4444", "100.64.0.24", "24")
	o := addOpts("e5", "EEE5555", "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil { // armed, never joined
		t.Fatal(err)
	}
	b2.err = errors.New("ssh: connect to host 100.64.0.22 port 22: Connection timed out")
	w.apis.nodes[2].Online = false // c3
	d4.status = `{"result":"ok","rc":0,"release":"not-a-sha"}`
	w.stdout.Reset()

	if err := fleetStatus(w.env, true); err != nil {
		t.Fatalf("status: %v", err)
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, w.stdout)
	}
	if len(rows) != 5 {
		t.Fatalf("want 5 rows, got %d", len(rows))
	}
	wantKeys := []string{"connection", "error", "hostname", "last_seen", "online", "run", "serial", "slug"}
	for _, r := range rows {
		if keys := sortedKeys(r); !reflect.DeepEqual(keys, wantKeys) {
			t.Fatalf("row keys = %v, want %v", keys, wantKeys)
		}
	}
	a1 := rows[0]
	if a1["slug"] != "a1" || a1["online"] != true || a1["error"] != nil || a1["hostname"] != "fleet-a1.example.test" ||
		a1["connection"] != "example.test" || a1["last_seen"] != "2026-12-09T11:59:30Z" {
		t.Errorf("a1 = %v", a1)
	}
	if run := a1["run"].(map[string]any); run["result"] != "ok" || run["rc"] != float64(0) || run["release"] != nil {
		t.Errorf("a1 run = %v", run)
	}
	for i, want := range map[int]string{1: "Connection timed out", 2: "offline", 3: "release", 4: "no Headscale node"} {
		r := rows[i]
		if r["run"] != nil || r["error"] == nil || !strings.Contains(r["error"].(string), want) {
			t.Errorf("%s: run %v, error %v, want an error with %q", r["slug"], r["run"], r["error"], want)
		}
	}
	if rows[4]["last_seen"] != nil || rows[4]["online"] != false {
		t.Errorf("e5 = %v", rows[4])
	}
	for _, d := range w.ssh.deadline {
		if d <= 0 || d > fleetStatusTimeout {
			t.Errorf("a status call ran with %s left, want at most %s", d, fleetStatusTimeout)
		}
	}
	assertNoSecrets(t, w.stdout.String())
}

func TestFleetRun(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	a1 := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")
	w.apis.nodes[1].Online = false

	if err := fleetRun(w.env, "a1", false); err != nil {
		t.Fatalf("run a1: %v", err)
	}
	if !reflect.DeepEqual(a1.verbs, []string{"run"}) {
		t.Errorf("a1 verbs = %v", a1.verbs)
	}
	if err := fleetRun(w.env, "b2", false); err == nil {
		t.Error("run on an offline box did not fail")
	}
	if err := fleetRun(w.env, "zz", false); err == nil {
		t.Error("run on an unknown site did not fail")
	}
	w.stdout.Reset()
	if err := fleetRun(w.env, "", true); err != nil {
		t.Fatalf("run --all with one offline box: %v", err)
	}
	if out := w.stdout.String(); !strings.Contains(out, "a1: fleet-pull started") || !strings.Contains(out, "b2: offline") {
		t.Errorf("output:\n%s", out)
	}
	a1.err = errors.New("exit status 2")
	if err := fleetRun(w.env, "", true); err == nil {
		t.Error("run --all with a failing online box did not fail")
	}
}

func TestParseFleetTargetArgs(t *testing.T) {
	if slug, all, _, err := parseFleetTargetArgs("run", []string{"a1"}, 0); err != nil || slug != "a1" || all {
		t.Fatalf("a1: %q %v %v", slug, all, err)
	}
	if _, all, _, err := parseFleetTargetArgs("run", []string{"--all"}, 0); err != nil || !all {
		t.Fatalf("--all: %v %v", all, err)
	}
	for _, args := range [][]string{{}, {"a1", "b2"}, {"--all", "a1"}, {"a1", "--force"}, {"Bad"}} {
		if _, _, _, err := parseFleetTargetArgs("run", args, 0); err == nil {
			t.Errorf("%v parsed", args)
		}
	}
}

func TestFleetRemoveRefusesAnOnlineBox(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	puts := len(w.kv.puts)
	err := fleetRemove(w.env, "a1")
	if err == nil || !strings.Contains(err.Error(), "online") {
		t.Fatalf("want an online refusal, got %v", err)
	}
	if len(w.apis.deletes) != 0 || len(w.apis.nodeDels) != 0 || len(w.kv.puts) != puts || len(w.hl.calls) != 0 {
		t.Errorf("a refused remove changed something: boot %v, nodes %v, kv %d->%d, homelab %q",
			w.apis.deletes, w.apis.nodeDels, puts, len(w.kv.puts), w.hl.calls)
	}
	w.apis.nodes[0].Online = false
	if err := fleetRemove(w.env, "a1"); err != nil {
		t.Fatalf("remove of an offline box: %v", err)
	}
}

func TestFleetAddWithoutVaultwarden(t *testing.T) {
	w := newFleetWorld(t)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	for _, c := range w.hl.calls {
		if c[0] == "vault" {
			t.Errorf("--no-vaultwarden still ran %q", c)
		}
	}
	if !strings.Contains(w.stdout.String(), "secret/ha-fleet-login/a1") {
		t.Errorf("output does not say where the login is:\n%s", w.stdout)
	}
	got, err := parseFleetAddArgs([]string{"a1", "ABC1234", "--profile", "x", "--no-vaultwarden"})
	if err != nil || !got.NoVaultwarden {
		t.Errorf("parse --no-vaultwarden: %+v %v", got, err)
	}
	if _, err := parseFleetAddArgs([]string{"a1", "ABC1234", "--profile", "x", "--no-vaultwarden=yes"}); err == nil {
		t.Error("--no-vaultwarden=yes parsed")
	}
}

func TestFleetAddPutsANewSiteInTheCurrentConnection(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	runningSite(t, w, "old1", "OLD1111", "100.64.0.21", "21")
	// The next connection becomes current once old1 is off slot a.
	w.apis.nodes[0].Online = false
	if err := fleetRemove(w.env, "old1"); err != nil {
		t.Fatal(err)
	}
	if err := fleetConnectionPromote(w.env); err != nil {
		t.Fatal(err)
	}
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	site := w.kv.sites(t)["a1"]
	if !reflect.DeepEqual(site.Tunnels, []fleetTunnel{{Slot: "b", Gen: 1}}) {
		t.Errorf("new site tunnels = %v, want slot b", site.Tunnels)
	}
	// A re-arm keeps the tunnels as they are.
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, site.Tunnels) {
		t.Errorf("re-arm changed the tunnels to %v", got)
	}
	if !strings.Contains(w.stdout.String(), "https://fleetb-a1.next.example.test") {
		t.Errorf("output:\n%s", w.stdout)
	}
}

func TestFleetSiteTunnelsDefaultToSlotA(t *testing.T) {
	var s fleetSite
	if err := json.Unmarshal([]byte(`{"serial":"ABC1234","profile":"p","location":"","timezone":"Europe/Sofia"}`), &s); err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(s.tunnels(), []fleetTunnel{{Slot: "a", Gen: 1}}) || s.live() != (fleetTunnel{Slot: "a", Gen: 1}) {
		t.Errorf("absent tunnels = %v", s.tunnels())
	}
	s.Tunnels = []fleetTunnel{{Slot: "a", Gen: 3}, {Slot: "b", Gen: 1}}
	if s.live() != (fleetTunnel{Slot: "b", Gen: 1}) || !s.usesSlot("a") {
		t.Errorf("live = %v", s.live())
	}
	raw, _ := json.Marshal(fleetSite{Serial: "X"})
	if strings.Contains(string(raw), "tunnels") {
		t.Errorf("an absent tunnel list is written: %s", raw)
	}
}
