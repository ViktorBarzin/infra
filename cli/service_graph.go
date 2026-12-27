package main

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"sort"
	"strings"
	"text/tabwriter"
	"time"
)

// `homelab edges --dependents <svc>` (spec 009, cli.dependents): the Services
// that depend on <svc>, read from the service graph the Goldmane edge
// aggregator serves (ADR-0065). Edge shapes are in
// specs/009-service-graph/contracts/README.md.

const (
	defaultServiceGraphURL = "https://service-graph.viktorbarzin.me/v1/graph"
	serviceGraphTimeout    = 10 * time.Second
	maxDependentHops       = 3
)

// graphEdge is one (src, dst) pair of the graph: src depends on dst.
type graphEdge struct {
	Src   string   `json:"src"`
	Dst   string   `json:"dst"`
	Kinds []string `json:"kinds"`
	Via   []string `json:"via"`
}

// serviceGraph is the GET /v1/graph body, minus stack_namespaces, which this
// command does not read.
type serviceGraph struct {
	GeneratedAt string      `json:"generated_at"`
	Edges       []graphEdge `json:"edges"`
}

// dependent is one row of the answer: a Service that depends on the target,
// the hop it was reached at, and every edge kind and via that reached it.
type dependent struct {
	Service string   `json:"service"`
	Hop     int      `json:"hop"`
	Kinds   []string `json:"kinds"`
	Via     []string `json:"via"`
}

func parseServiceGraph(raw []byte) (serviceGraph, error) {
	var g serviceGraph
	if err := json.Unmarshal(raw, &g); err != nil {
		return g, fmt.Errorf("service graph is not valid JSON: %w", err)
	}
	return g, nil
}

func fetchServiceGraph(url string, timeout time.Duration) (serviceGraph, error) {
	client := &http.Client{Timeout: timeout}
	resp, err := client.Get(url)
	if err != nil {
		return serviceGraph{}, fmt.Errorf("fetching the service graph from %s: %w", url, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return serviceGraph{}, fmt.Errorf("fetching the service graph from %s: HTTP %d", url, resp.StatusCode)
	}
	raw, err := io.ReadAll(resp.Body)
	if err != nil {
		return serviceGraph{}, fmt.Errorf("reading the service graph from %s: %w", url, err)
	}
	return parseServiceGraph(raw)
}

// dependentsOf walks the reversed edges breadth-first from target, up to hops.
// A Dependent of X is the src of every edge whose dst is X. Each Service is
// listed once, at the first hop that reaches it, with the union of kinds and
// via over its edges into the previous hop. The target and Services already
// listed are never revisited, so a cycle does not loop. Rows are ordered by
// hop, then name.
func dependentsOf(edges []graphEdge, target string, hops int) []dependent {
	into := map[string][]graphEdge{} // dst -> edges pointing at it
	for _, e := range edges {
		into[e.Dst] = append(into[e.Dst], e)
	}
	seen := map[string]bool{target: true}
	frontier := []string{target}
	out := []dependent{}
	for hop := 1; hop <= hops && len(frontier) > 0; hop++ {
		kinds := map[string]map[string]bool{}
		via := map[string]map[string]bool{}
		for _, dst := range frontier {
			for _, e := range into[dst] {
				if seen[e.Src] {
					continue
				}
				if kinds[e.Src] == nil {
					kinds[e.Src], via[e.Src] = map[string]bool{}, map[string]bool{}
				}
				for _, k := range e.Kinds {
					kinds[e.Src][k] = true
				}
				for _, v := range e.Via {
					via[e.Src][v] = true
				}
			}
		}
		next := make([]string, 0, len(kinds))
		for svc := range kinds {
			next = append(next, svc)
		}
		sort.Strings(next)
		for _, svc := range next {
			seen[svc] = true
			out = append(out, dependent{Service: svc, Hop: hop, Kinds: sortedSet(kinds[svc]), Via: sortedSet(via[svc])})
		}
		frontier = next
	}
	return out
}

// checkServiceInGraph fails when target is neither a src nor a dst, so a typo
// or a guess such as "nfs" (the key is nfs:<server>) is not read as a blast
// radius of zero. The error lists the keys that start with target.
func checkServiceInGraph(edges []graphEdge, target string) error {
	near := map[string]bool{}
	for _, e := range edges {
		for _, k := range []string{e.Src, e.Dst} {
			if k == target {
				return nil
			}
			if strings.HasPrefix(k, target) {
				near[k] = true
			}
		}
	}
	if len(near) == 0 {
		return fmt.Errorf("%s is not in the service graph", target)
	}
	return fmt.Errorf("%s is not in the service graph; did you mean %s?", target, strings.Join(sortedSet(near), ", "))
}

// sortedSet lists a set in order, as [] rather than nil so JSON prints [].
func sortedSet(set map[string]bool) []string {
	out := make([]string, 0, len(set))
	for k := range set {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

func renderDependentsTable(deps []dependent) string {
	var b strings.Builder
	tw := tabwriter.NewWriter(&b, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "SERVICE\tHOP\tKINDS\tVIA")
	for _, d := range deps {
		via := strings.Join(d.Via, ",")
		if via == "" {
			via = "-"
		}
		fmt.Fprintf(tw, "%s\t%d\t%s\t%s\n", d.Service, d.Hop, strings.Join(d.Kinds, ","), via)
	}
	tw.Flush()
	return b.String()
}

func renderDependentsJSON(target string, hops int, g serviceGraph, deps []dependent) ([]byte, error) {
	return json.Marshal(struct {
		Service     string      `json:"service"`
		Hops        int         `json:"hops"`
		GeneratedAt string      `json:"generated_at"`
		Dependents  []dependent `json:"dependents"`
	}{target, hops, g.GeneratedAt, deps})
}

// dependentsRun is the I/O shell around dependentsOf: fetch, walk, print.
func dependentsRun(o edgesOpts) error {
	hops := o.hops
	if hops == 0 {
		hops = 1
	}
	url := os.Getenv("SERVICE_GRAPH_URL")
	if url == "" {
		url = defaultServiceGraphURL
	}
	g, err := fetchServiceGraph(url, serviceGraphTimeout)
	if err != nil {
		return err
	}
	if err := checkServiceInGraph(g.Edges, o.dependents); err != nil {
		return err
	}
	deps := dependentsOf(g.Edges, o.dependents, hops)
	if o.asJSON {
		raw, err := renderDependentsJSON(o.dependents, hops, g, deps)
		if err != nil {
			return err
		}
		fmt.Println(string(raw))
		return nil
	}
	if len(deps) == 0 {
		fmt.Printf("No Dependents of %s within %d hop(s). Graph generated %s.\n", o.dependents, hops, g.GeneratedAt)
		return nil
	}
	fmt.Print(renderDependentsTable(deps))
	fmt.Printf("\nGraph generated %s.\n", g.GeneratedAt)
	return nil
}
