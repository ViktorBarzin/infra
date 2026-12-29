package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

// graphFixturePath is the shared contract fixture every service-graph
// component tests against (specs/009-service-graph/contracts).
var graphFixturePath = filepath.Join("..", "specs", "009-service-graph", "contracts", "graph.example.json")

func loadGraphFixture(t *testing.T) serviceGraph {
	t.Helper()
	raw, err := os.ReadFile(graphFixturePath)
	if err != nil {
		t.Fatal(err)
	}
	g, err := parseServiceGraph(raw)
	if err != nil {
		t.Fatal(err)
	}
	return g
}

func dependentNames(ds []dependent) []string {
	out := make([]string, 0, len(ds))
	for _, d := range ds {
		out = append(out, d.Service)
	}
	return out
}

// cli.dependents: the walk over the contract fixture, one table row per
// (target, hops) case, as the contract README spells the answers out.
func TestDependentsWalk(t *testing.T) {
	g := loadGraphFixture(t)
	cases := []struct {
		name    string
		target  string
		hops    int
		want    []string
		wantHop map[string]int
	}{
		{"cli.dependents: hop 1 of dbaas", "dbaas", 1,
			[]string{"authentik", "forgejo", "immich", "monitoring", "nextcloud", "p-fleet-boot", "vault"},
			map[string]int{"vault": 1}},
		{"cli.dependents: --hops 2 adds second-hop Dependents marked with their hop", "dbaas", 2,
			[]string{"authentik", "forgejo", "immich", "monitoring", "nextcloud", "p-fleet-boot", "vault", "redis", "traefik"},
			map[string]int{"authentik": 1, "redis": 2, "traefik": 2}},
		{"cli.dependents: a cycle does not loop and the target is never its own Dependent", "dbaas", 3,
			[]string{"authentik", "forgejo", "immich", "monitoring", "nextcloud", "p-fleet-boot", "vault", "redis", "traefik"},
			map[string]int{"traefik": 2}},
		{"cli.dependents: an outside dependency by its service key", "nfs:192.168.1.13", 1,
			[]string{"navidrome"}, nil},
		{"cli.dependents: no Dependents gives an empty list", "traefik", 3, []string{}, nil},
		{"cli.dependents: an unknown Service gives an empty list", "no-such-ns", 1, []string{}, nil},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got := dependentsOf(g.Edges, c.target, c.hops)
			if names := dependentNames(got); !reflect.DeepEqual(names, c.want) {
				t.Fatalf("dependentsOf(%s, %d) = %v, want %v", c.target, c.hops, names, c.want)
			}
			for _, d := range got {
				if want, ok := c.wantHop[d.Service]; ok && d.Hop != want {
					t.Errorf("%s: hop %d, want %d", d.Service, d.Hop, want)
				}
			}
		})
	}
}

// cli.dependents: a Dependent reached by several edge kinds is listed once,
// with every kind and every via.
func TestDependentsCarryAllKinds(t *testing.T) {
	g := loadGraphFixture(t)
	byName := map[string]dependent{}
	for _, d := range dependentsOf(g.Edges, "dbaas", 2) {
		if _, dup := byName[d.Service]; dup {
			t.Fatalf("%s listed twice", d.Service)
		}
		byName[d.Service] = d
	}
	cases := []struct {
		svc   string
		kinds []string
		via   []string
	}{
		{"forgejo", []string{"declared", "live", "observed"}, []string{"database"}},
		{"immich", []string{"observed"}, []string{}},
		{"vault", []string{"observed"}, []string{}},
		{"authentik", []string{"observed"}, []string{}},
		// traefik reaches dbaas's hop-1 Dependents through authentik, vault
		// (declared, live, observed) and immich, forgejo, nextcloud (observed).
		{"traefik", []string{"declared", "live", "observed"}, []string{"authentik", "vault"}},
		// redis -> vault is declared and live through vault.
		{"redis", []string{"declared", "live"}, []string{"vault"}},
	}
	for _, c := range cases {
		d := byName[c.svc]
		if !reflect.DeepEqual(d.Kinds, c.kinds) || !reflect.DeepEqual(d.Via, c.via) {
			t.Errorf("%s: kinds %v via %v, want kinds %v via %v", c.svc, d.Kinds, d.Via, c.kinds, c.via)
		}
	}
}

// cli.dependents: table output is SERVICE HOP KINDS VIA, one row per Dependent.
func TestRenderDependentsTable(t *testing.T) {
	g := loadGraphFixture(t)
	out := renderDependentsTable(dependentsOf(g.Edges, "dbaas", 2))
	lines := strings.Split(strings.TrimRight(out, "\n"), "\n")
	if f := strings.Fields(lines[0]); !reflect.DeepEqual(f, []string{"SERVICE", "HOP", "KINDS", "VIA"}) {
		t.Fatalf("header %q", lines[0])
	}
	if len(lines) != 1+9 {
		t.Fatalf("want 9 rows, got %d:\n%s", len(lines)-1, out)
	}
	wantRows := map[string][]string{
		"forgejo": {"forgejo", "1", "declared,live,observed", "database"},
		"immich":  {"immich", "1", "observed", "-"},
		"traefik": {"traefik", "2", "declared,live,observed", "authentik,vault"},
	}
	for _, l := range lines[1:] {
		f := strings.Fields(l)
		if want, ok := wantRows[f[0]]; ok && !reflect.DeepEqual(f, want) {
			t.Errorf("row %q, want %v", l, want)
		}
	}
}

// cli.dependents: --json prints the same rows as JSON.
func TestRenderDependentsJSON(t *testing.T) {
	g := loadGraphFixture(t)
	deps := dependentsOf(g.Edges, "dbaas", 2)
	raw, err := renderDependentsJSON("dbaas", 2, g, deps)
	if err != nil {
		t.Fatal(err)
	}
	var got struct {
		Service     string      `json:"service"`
		Hops        int         `json:"hops"`
		GeneratedAt string      `json:"generated_at"`
		Dependents  []dependent `json:"dependents"`
	}
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatalf("%v: %s", err, raw)
	}
	if got.Service != "dbaas" || got.Hops != 2 || got.GeneratedAt != "2026-12-27T12:16:00Z" {
		t.Errorf("header fields: %+v", got)
	}
	if !reflect.DeepEqual(got.Dependents, deps) {
		t.Errorf("json dependents %+v, want %+v", got.Dependents, deps)
	}
	// An observed-only Dependent prints via as [], never null.
	if !strings.Contains(string(raw), `"service":"immich","hop":1,"kinds":["observed"],"via":[]`) {
		t.Errorf("immich row not as expected in %s", raw)
	}
}

// cli.dependents: the flags. --dependents and --hops parse; the psql
// filters cannot combine with --dependents.
func TestParseEdgesArgsDependents(t *testing.T) {
	ok := []struct {
		name string
		args []string
		want edgesOpts
	}{
		{"dependents", []string{"--dependents", "dbaas"}, edgesOpts{dependents: "dbaas", limit: 200}},
		{"dependents hops json", []string{"--dependents=dbaas", "--hops", "3", "--json"},
			edgesOpts{dependents: "dbaas", hops: 3, asJSON: true, limit: 200}},
	}
	for _, c := range ok {
		t.Run(c.name, func(t *testing.T) {
			got, err := parseEdgesArgs(c.args)
			if err != nil {
				t.Fatal(err)
			}
			if got != c.want {
				t.Fatalf("got %+v, want %+v", got, c.want)
			}
		})
	}
	bad := []struct {
		args   []string
		errHas string
	}{
		{[]string{"--dependents", "dbaas", "--ns", "immich"}, "--ns"},
		{[]string{"--dependents", "dbaas", "--peers-of", "x"}, "--peers-of"},
		{[]string{"--src", "a", "--dependents", "dbaas"}, "--src"},
		{[]string{"--dependents", "dbaas", "--denied"}, "--denied"},
		{[]string{"--dependents", "dbaas", "--limit", "5"}, "--limit"},
		{[]string{"--dependents", "dbaas", "--new-since", "24h"}, "--new-since"},
		{[]string{"--dependents", "dbaas", "--hops", "0"}, "1 to 3"},
		{[]string{"--dependents", "dbaas", "--hops", "4"}, "1 to 3"},
		{[]string{"--dependents", "dbaas", "--hops", "x"}, "1 to 3"},
		{[]string{"--hops", "2"}, "--dependents"},
		{[]string{"--dependents", "Bad Name!"}, "invalid"},
	}
	for _, c := range bad {
		_, err := parseEdgesArgs(c.args)
		if err == nil || !strings.Contains(err.Error(), c.errHas) {
			t.Errorf("parseEdgesArgs(%v) = %v, want an error naming %q", c.args, err, c.errHas)
		}
	}
}

// cli.dependents: the graph comes over HTTP from the endpoint, with a timeout.
func TestFetchServiceGraph(t *testing.T) {
	raw, err := os.ReadFile(graphFixturePath)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/graph" {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write(raw)
	}))
	defer srv.Close()

	g, err := fetchServiceGraph(srv.URL+"/v1/graph", time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if len(g.Edges) != 34 || g.GeneratedAt != "2026-12-27T12:16:00Z" {
		t.Errorf("got %d edges, generated_at %q", len(g.Edges), g.GeneratedAt)
	}

	if _, err := fetchServiceGraph(srv.URL+"/nope", time.Second); err == nil || !strings.Contains(err.Error(), "404") {
		t.Errorf("a 404 should fail with its status, got %v", err)
	}

	slow := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(300 * time.Millisecond)
	}))
	defer slow.Close()
	if _, err := fetchServiceGraph(slow.URL, 50*time.Millisecond); err == nil {
		t.Error("a slow endpoint should time out")
	}
}

// docs.how: an agent asking what depends on a Service is routed to
// homelab edges --dependents.
func TestHowRoutesBlastRadiusToDependents(t *testing.T) {
	for _, task := range []string{
		"what depends on dbaas",
		"what depends on postgres",
		"blast radius of restarting redis",
		"blast radius of taking down vault",
		"dependents of nfs",
	} {
		if got := topUse(task); !strings.HasPrefix(got, "homelab edges --dependents") {
			t.Errorf("homelab how %q: top hit %q, want homelab edges --dependents", task, got)
		}
	}
}

// cli.dependents: a name the graph does not hold is an error, never an empty
// blast radius. "nfs" is the natural guess for the key nfs:<server>.
func TestDependentsRejectsUnknownService(t *testing.T) {
	g := loadGraphFixture(t)
	err := checkServiceInGraph(g.Edges, "nfs")
	if err == nil {
		t.Fatal(`"nfs" is not a key in the graph and should be an error`)
	}
	for _, want := range []string{"nfs:192.168.1.127", "nfs:192.168.1.13"} {
		if !strings.Contains(err.Error(), want) {
			t.Errorf("error %q should suggest %s", err, want)
		}
	}
	if err := checkServiceInGraph(g.Edges, "vaultt"); err == nil {
		t.Error(`a typo ("vaultt") should be an error`)
	}
	// navidrome is a src with no Dependents: known, so "No Dependents" is true.
	for _, known := range []string{"navidrome", "dbaas", "nfs:192.168.1.127"} {
		if err := checkServiceInGraph(g.Edges, known); err != nil {
			t.Errorf("%s is in the graph, got %v", known, err)
		}
	}
}
