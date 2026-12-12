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

	if err := fleetStatus(w.env, fleetStatusOpts{JSON: true}); err != nil {
		t.Fatalf("status: %v", err)
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, w.stdout)
	}
	if len(rows) != 5 {
		t.Fatalf("want 5 rows, got %d", len(rows))
	}
	wantKeys := []string{"blocked", "domain", "error", "events", "follows_default", "history_cursor", "history_gap", "host_prefix", "hostname", "last_seen", "online", "run", "serial", "slug", "store_id"}
	for _, r := range rows {
		if keys := sortedKeys(r); !reflect.DeepEqual(keys, wantKeys) {
			t.Fatalf("row keys = %v, want %v", keys, wantKeys)
		}
	}
	a1 := rows[0]
	if a1["slug"] != "a1" || a1["online"] != true || a1["error"] != nil || a1["hostname"] != "fleet-a1.example.test" ||
		a1["domain"] != "example.test" || a1["host_prefix"] != "fleet-" || a1["follows_default"] != true || a1["last_seen"] != "2026-12-09T11:59:30Z" {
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

// A reinstall joins the VPN as a new node and leaves the old one behind.
// Status deletes a site's offline nodes that are older than an online node
// of the same site, and never a node that may still come back.
func TestFleetStatusDeletesNodesAReinstallLeftBehind(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")
	runningSite(t, w, "c3", "CCC3333", "100.64.0.23", "23")
	at := func(n fakeNode, created string, online bool) fakeNode {
		n.CreatedAt, n.Online = created, online
		return n
	}
	w.apis.nodes = []fakeNode{
		// a1: reinstalled; the old node is stale.
		at(boxNode("11", "a1", "100.64.0.11", false), "2026-12-01T10:00:00Z", false),
		at(boxNode("21", "a1", "100.64.0.21", true), "2026-12-09T10:00:00Z", true),
		// b2: an online node older than an offline one: the offline one may be
		// a box that is only switched off, so both stay.
		at(boxNode("22", "b2", "100.64.0.22", true), "2026-12-01T10:00:00Z", true),
		at(boxNode("32", "b2", "100.64.0.32", false), "2026-12-09T10:00:00Z", false),
		// c3: switched off, nothing online.
		at(boxNode("13", "c3", "100.64.0.13", false), "2026-12-01T10:00:00Z", false),
		at(boxNode("23", "c3", "100.64.0.23", false), "2026-12-09T10:00:00Z", false),
	}
	w.apis.nodes[3].GivenName = "fleet-b2-1"

	if err := fleetStatus(w.env, fleetStatusOpts{JSON: true}); err != nil {
		t.Fatalf("status: %v", err)
	}
	if !reflect.DeepEqual(w.apis.nodeDels, []string{"11"}) {
		t.Errorf("node DELETEs = %v, want [11]", w.apis.nodeDels)
	}
	if !strings.Contains(w.stderr.String(), "11") {
		t.Errorf("stderr does not name the deleted node:\n%s", w.stderr)
	}
	var rows []map[string]any
	if err := json.Unmarshal(w.stdout.Bytes(), &rows); err != nil {
		t.Fatalf("not JSON: %v\n%s", err, w.stdout)
	}
	if rows[0]["online"] != true || rows[0]["error"] != nil {
		t.Errorf("a1 = %v", rows[0])
	}
}

func TestFleetStatusGoesOnWhenADeleteFails(t *testing.T) {
	w := newFleetWorld(t)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	old := boxNode("11", "a1", "100.64.0.11", false)
	old.CreatedAt = "2026-12-01T10:00:00Z"
	w.apis.nodes = append(w.apis.nodes, old)
	w.apis.failNodeDelete = true

	if err := fleetStatus(w.env, fleetStatusOpts{JSON: true}); err != nil {
		t.Fatalf("status failed on a node delete: %v", err)
	}
	if !strings.Contains(w.stderr.String(), "11") {
		t.Errorf("stderr does not report the failed delete:\n%s", w.stderr)
	}
}
