package main

import (
	"errors"
	"reflect"
	"strings"
	"testing"
)

var (
	acctA, zoneA = strings.Repeat("a", 32), strings.Repeat("1", 32)
	acctB, zoneB = strings.Repeat("b", 32), strings.Repeat("2", 32)
)

const (
	cfTokenA = "SECRET-cf-token-a-0123456789"
	cfTokenB = "SECRET-cf-token-b-0123456789"
)

// seedConnections writes slot a as the current connection (example.test,
// prefix fleet-) and, with next, slot b as the next one (next.example.test
// in another account, prefix fleetb-). Cloudflare knows both zones.
func seedConnections(w *fleetWorld, next bool) {
	w.kv.set(fleetCFPrefix+"a", map[string]string{"state": "current", "domain": "example.test", "host_prefix": "fleet-",
		"account_id": acctA, "zone_id": zoneA, "api_token": cfTokenA})
	w.apis.cfTokens[cfTokenA] = true
	w.apis.cfZones[zoneA] = fakeCFZone{name: "example.test", account: acctA, ruleset: fleetRateLimitRuleset}
	w.apis.cfTokens[cfTokenB] = true
	w.apis.cfZones[zoneB] = fakeCFZone{name: "next.example.test", account: acctB}
	b := map[string]string{"state": "empty", "domain": "", "host_prefix": "",
		"account_id": acctA, "zone_id": zoneA, "api_token": cfTokenA}
	if next {
		b = map[string]string{"state": "next", "domain": "next.example.test", "host_prefix": "fleetb-",
			"account_id": acctB, "zone_id": zoneB, "api_token": cfTokenB}
	}
	w.kv.set(fleetCFPrefix+"b", b)
}

// runningSite adds a site whose box installed, is online at ip and has one
// connector ("client-old") on its tunnel.
func runningSite(t *testing.T, w *fleetWorld, slug, serial, ip, nodeID string) *fakeBox {
	t.Helper()
	o := addOpts(slug, serial, "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatalf("add %s: %v\nstderr:\n%s", slug, err, w.stderr)
	}
	w.apis.entries[serial]["state"] = "ready"
	w.apis.nodes = append(w.apis.nodes, boxNode(nodeID, slug, ip, true))
	w.apis.connectors[fakeTunnelID(slug, "a")] = []string{"client-old-" + slug}
	box := &fakeBox{status: `{"result":"ok","rc":0,"finished_at":"2026-12-09T11:30:00Z","release":null,"ha_version":null}`, connects: true}
	w.ssh.boxes[ip] = box
	w.hl.calls = nil
	w.stdout.Reset()
	w.stderr.Reset()
	return box
}

func applies(calls [][]string) int {
	n := 0
	for _, c := range calls {
		if len(c) >= 2 && c[0] == "tf" && c[1] == "apply" {
			n++
		}
	}
	return n
}

// ---- tunnel rotate ----------------------------------------------------------------

func TestFleetTunnelRotateOnARunningBox(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	tid := fakeTunnelID("a1", "a")

	if err := fleetTunnelRotate(w.env, "a1"); err != nil {
		t.Fatalf("rotate: %v\nstderr:\n%s", err, w.stderr)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{{Slot: "a", Gen: 2}}) {
		t.Errorf("tunnels = %v, want a at generation 2", got)
	}
	if applies(w.hl.calls) != 1 {
		t.Errorf("homelab calls = %q, want one apply", w.hl.calls)
	}
	if !reflect.DeepEqual(box.tokens, []string{"SECRET-tunnel-a1-a-g2"}) {
		t.Errorf("tokens pushed = %v, want the generation 2 token", box.tokens)
	}
	// Only the connector that ran before the switch is dropped.
	if !reflect.DeepEqual(w.apis.cfDeletes, []string{tid + "?client_id=client-old-a1"}) {
		t.Errorf("Cloudflare deletes = %v", w.apis.cfDeletes)
	}
	if got := w.apis.connectors[tid]; len(got) != 1 || !strings.HasPrefix(got[0], "client-new-") {
		t.Errorf("connectors left = %v, want the new one", got)
	}
	if len(w.apis.puts) != 1 {
		t.Errorf("a box that claimed its bundle got a new one: %d PUTs", len(w.apis.puts))
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())
}

func TestFleetTunnelRotateRebuildsAnUnclaimedBundle(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	if err := fleetTunnelRotate(w.env, "a1"); err != nil {
		t.Fatalf("rotate: %v", err)
	}
	if len(w.apis.puts) != 2 {
		t.Fatalf("want a second boot PUT, got %d", len(w.apis.puts))
	}
	put := w.apis.puts[1]
	if b := put["bundle"].(map[string]any); b["tunnel_token"] != "SECRET-tunnel-a1-a-g2" {
		t.Errorf("new bundle token = %v", b["tunnel_token"])
	}
	// The entry expires 2027-01-08T00:00Z; 29.5 days are left at 2026-12-09T12:00Z.
	if put["expires_in_days"] != float64(30) {
		t.Errorf("expires_in_days = %v, want the rest of the window, 30", put["expires_in_days"])
	}
	if len(w.ssh.deadline) != 0 || len(w.apis.cfDeletes) != 0 {
		t.Error("an unclaimed box was reached over SSH or its connections touched")
	}
}

func TestFleetTunnelRotateRefusesAnUnreachableBoxBeforeAnyWrite(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.apis.nodes[0].Online = false
	puts := len(w.kv.puts)
	err := fleetTunnelRotate(w.env, "a1")
	if err == nil || !strings.Contains(err.Error(), "neither online") {
		t.Fatalf("want a not-reachable error, got %v", err)
	}
	if len(w.kv.puts) != puts || len(w.hl.calls) != 0 {
		t.Error("a refused rotate wrote or applied")
	}
}

func TestFleetTunnelRotateSaysToRerunWhenTheBoxRefuses(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, false)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.tunnelErr = errors.New("exit status 1")
	err := fleetTunnelRotate(w.env, "a1")
	if err == nil || !strings.Contains(err.Error(), "run the same tunnel rotate again") {
		t.Fatalf("want a rerun hint, got %v", err)
	}
	if len(w.apis.cfDeletes) != 0 {
		t.Error("dropped the old connector although the box kept the old token")
	}
	box.tunnelErr = nil
	if err := fleetTunnelRotate(w.env, "a1"); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	if w.kv.sites(t)["a1"].live().Gen != 3 || box.tokens[len(box.tokens)-1] != "SECRET-tunnel-a1-a-g3" {
		t.Errorf("rerun: gen %d, tokens %v", w.kv.sites(t)["a1"].live().Gen, box.tokens)
	}
}

// ---- tunnel move ------------------------------------------------------------------

func TestFleetTunnelMoveSwitchesARunningBox(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	oldID, newID := fakeTunnelID("a1", "a"), fakeTunnelID("a1", "b")

	if err := fleetTunnelMove(w.env, "a1", false, "next.example.test"); err != nil {
		t.Fatalf("move: %v\nstderr:\n%s", err, w.stderr)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{{Slot: "b", Gen: 1}}) {
		t.Errorf("tunnels = %v, want only b", got)
	}
	if applies(w.hl.calls) != 2 {
		t.Errorf("want two applies, got %q", w.hl.calls)
	}
	if !reflect.DeepEqual(box.tokens, []string{"SECRET-tunnel-a1-b-g1"}) {
		t.Errorf("tokens pushed = %v", box.tokens)
	}
	if !reflect.DeepEqual(w.apis.cfDeletes, []string{oldID}) {
		t.Errorf("Cloudflare deletes = %v, want all of the old tunnel's", w.apis.cfDeletes)
	}
	if len(w.apis.connectors[newID]) != 1 {
		t.Errorf("new tunnel connectors = %v", w.apis.connectors[newID])
	}
	if d := w.kv.data[fleetVaultPrefix+"a1"]; d["hostname"] != "fleetb-a1.next.example.test" || d["tunnel_id_a"] != "" {
		t.Errorf("site secret after the move: hostname %q, tunnel_id_a %q", d["hostname"], d["tunnel_id_a"])
	}
	if !strings.Contains(w.stdout.String(), "a1: moved to fleetb-a1.next.example.test") {
		t.Errorf("output:\n%s", w.stdout)
	}
	assertNoSecrets(t, w.stdout.String(), w.stderr.String())

	// A second move has nothing to do.
	w.hl.calls = nil
	w.stdout.Reset()
	if err := fleetTunnelMove(w.env, "a1", false, "next.example.test"); err != nil {
		t.Fatal(err)
	}
	if len(w.hl.calls) != 0 || !strings.Contains(w.stdout.String(), "already on") {
		t.Errorf("second move: calls %q, output %s", w.hl.calls, w.stdout)
	}
}

func TestFleetTunnelMoveKeepsTheOldTunnelWhenTheBoxDoesNotConnect(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	box.connects = false

	err := fleetTunnelMove(w.env, "a1", false, "next.example.test")
	if err == nil || !strings.Contains(err.Error(), "did not move") {
		t.Fatalf("want a failed move, got %v", err)
	}
	if !strings.Contains(w.stdout.String(), "no connection on the new tunnel") {
		t.Errorf("output:\n%s", w.stdout)
	}
	// Two polls confirm the new hostname is routed, then about 3 minutes of
	// 10 s polls wait for the connection.
	if w.sleeps < 20 || w.sleeps > 21 {
		t.Errorf("polled %d times; want 2 for routing and about 3 minutes of 10 s polls", w.sleeps)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{{Slot: "a", Gen: 1}, {Slot: "b", Gen: 1}}) {
		t.Errorf("tunnels = %v, want both while the box has not switched", got)
	}
	if applies(w.hl.calls) != 1 || len(w.apis.cfDeletes) != 0 {
		t.Errorf("removed the old tunnel of a box that did not switch: calls %q, deletes %v", w.hl.calls, w.apis.cfDeletes)
	}

	// The rerun finishes the move without adding a third tunnel.
	box.connects = true
	w.hl.calls = nil
	if err := fleetTunnelMove(w.env, "a1", false, "next.example.test"); err != nil {
		t.Fatalf("rerun: %v", err)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{{Slot: "b", Gen: 1}}) {
		t.Errorf("tunnels after the rerun = %v", got)
	}
}

func TestFleetTunnelMoveAllSkipsAnOfflineBoxAndMovesTheRest(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	runningSite(t, w, "b2", "BBB2222", "100.64.0.22", "22")
	w.apis.nodes[1].Online = false

	err := fleetTunnelMove(w.env, "", true, "next.example.test")
	if err == nil || !strings.Contains(err.Error(), "1 of 2") {
		t.Fatalf("want 1 of 2 failed, got %v", err)
	}
	sites := w.kv.sites(t)
	if sites["a1"].live().Slot != "b" || len(sites["a1"].Tunnels) != 1 {
		t.Errorf("a1 tunnels = %v", sites["a1"].Tunnels)
	}
	if sites["b2"].usesSlot("b") {
		t.Errorf("the offline b2 got a tunnel in b: %v", sites["b2"].Tunnels)
	}
}

func TestFleetTunnelMoveRebuildsAnUnclaimedBundle(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	o := addOpts("a1", "ABC1234", "wyse-5070")
	o.NoVaultwarden = true
	if err := fleetAdd(w.env, o); err != nil {
		t.Fatal(err)
	}
	if err := fleetTunnelMove(w.env, "a1", false, "next.example.test"); err != nil {
		t.Fatalf("move: %v", err)
	}
	b := w.apis.puts[len(w.apis.puts)-1]["bundle"].(map[string]any)
	if b["tunnel_token"] != "SECRET-tunnel-a1-b-g1" || b["hostname"] != "fleetb-a1.next.example.test" {
		t.Errorf("rebuilt bundle: token %v, hostname %v", b["tunnel_token"], b["hostname"])
	}
	if w.sleeps != 0 || len(w.ssh.deadline) != 0 {
		t.Error("waited for or reached an unclaimed box")
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{{Slot: "b", Gen: 1}}) {
		t.Errorf("tunnels = %v", got)
	}
}

func TestFleetTunnelMoveRefusesAnythingButTheNextDomain(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	for domain, want := range map[string]string{"example.test": "current connection", "other.test": "not the next connection"} {
		err := fleetTunnelMove(w.env, "a1", false, domain)
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Errorf("%s: want %q, got %v", domain, want, err)
		}
	}
	if len(w.hl.calls) != 0 {
		t.Error("a refused move applied")
	}
}

func TestParseFleetMoveArgs(t *testing.T) {
	slug, all, d, err := parseFleetMoveArgs([]string{"a1", "Next.Example.test"})
	if err != nil || slug != "a1" || all || d != "next.example.test" {
		t.Fatalf("got %q %v %q %v", slug, all, d, err)
	}
	if _, all, _, err := parseFleetMoveArgs([]string{"--all", "next.example.test"}); err != nil || !all {
		t.Fatalf("--all: %v %v", all, err)
	}
	for _, args := range [][]string{{"a1"}, {"--all"}, {"a1", "b2", "x.test"}, {"--all", "a1", "x.test"}, {"a1", "not a domain"}, {"A1", "x.test"}} {
		if _, _, _, err := parseFleetMoveArgs(args); err == nil {
			t.Errorf("%v parsed", args)
		}
	}
}

func TestFleetTunnelMoveSwitchesTheBoxOnlyOnceTheNewHostnameIsRouted(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	// The zone's wildcard answers 404 three times, then the edge knows the
	// tunnel (530, no connector yet), then the box serves. Routed takes three
	// answers in a row (530, 200, 200), and so does serving (200 three times).
	w.public["fleetb-a1.next.example.test"] = []int{404, 404, 404, 530, 200}

	if err := fleetTunnelMove(w.env, "a1", false, "next.example.test"); err != nil {
		t.Fatalf("move: %v\nstderr:\n%s", err, w.stderr)
	}
	if n := len(w.served); n != 9 {
		t.Errorf("checked the new hostname %d times, want 9", n)
	}
	if !reflect.DeepEqual(box.tokens, []string{"SECRET-tunnel-a1-b-g1"}) {
		t.Errorf("tokens pushed = %v", box.tokens)
	}
	if applies(w.hl.calls) != 2 {
		t.Errorf("want two applies, got %q", w.hl.calls)
	}
}

func TestFleetTunnelMoveLeavesTheBoxAloneWhileTheEdgeStillFlaps(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	// One edge node knows the tunnel (530) before the rest; the next request
	// lands on one that still answers with the wildcard.
	w.public["fleetb-a1.next.example.test"] = []int{404, 530, 404}

	err := fleetTunnelMove(w.env, "a1", false, "next.example.test")
	if err == nil || !strings.Contains(err.Error(), "did not move") {
		t.Fatalf("want a failed move, got %v", err)
	}
	if len(box.tokens) != 0 {
		t.Errorf("switched the box on one routed answer: %v", box.tokens)
	}
}

func TestFleetTunnelMoveLeavesTheBoxAloneWhileTheNewHostnameIsNotRouted(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	box := runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.public["fleetb-a1.next.example.test"] = []int{404}

	err := fleetTunnelMove(w.env, "a1", false, "next.example.test")
	if err == nil || !strings.Contains(err.Error(), "did not move") {
		t.Fatalf("want a failed move, got %v", err)
	}
	if !strings.Contains(w.stdout.String(), "fleetb-a1.next.example.test is not routed") {
		t.Errorf("output:\n%s", w.stdout)
	}
	if len(box.tokens) != 0 {
		t.Errorf("switched the box before the new hostname was routed: %v", box.tokens)
	}
	if got := w.kv.sites(t)["a1"].Tunnels; !reflect.DeepEqual(got, []fleetTunnel{{Slot: "a", Gen: 1}, {Slot: "b", Gen: 1}}) {
		t.Errorf("tunnels = %v, want both", got)
	}
	if applies(w.hl.calls) != 1 || len(w.apis.cfDeletes) != 0 {
		t.Errorf("removed the old tunnel: calls %q, deletes %v", w.hl.calls, w.apis.cfDeletes)
	}
}

func TestFleetTunnelMoveKeepsTheOldTunnelWhenTheNewHostnameNeverServes(t *testing.T) {
	w := newFleetWorld(t)
	seedConnections(w, true)
	runningSite(t, w, "a1", "ABC1234", "100.64.0.21", "21")
	w.public["fleetb-a1.next.example.test"] = []int{530}

	err := fleetTunnelMove(w.env, "a1", false, "next.example.test")
	if err == nil || !strings.Contains(err.Error(), "did not move") {
		t.Fatalf("want a failed move, got %v", err)
	}
	if !strings.Contains(w.stdout.String(), "fleetb-a1.next.example.test does not serve") {
		t.Errorf("output:\n%s", w.stdout)
	}
	if applies(w.hl.calls) != 1 || len(w.apis.cfDeletes) != 0 {
		t.Errorf("removed the old tunnel before the new hostname served: calls %q, deletes %v", w.hl.calls, w.apis.cfDeletes)
	}
}
