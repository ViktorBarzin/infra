package main

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

const (
	kindDeclared = "declared"
	kindLive     = "live"
	kindWaitFor  = "wait-for"
)

// Edge says Src depends on Dst. Both are namespace names.
type Edge struct {
	Src   string   `json:"src"`
	Dst   string   `json:"dst"`
	Kinds []string `json:"kinds"`
}

// Graph is the controller's copy, ConfigMap cold-start-graph (graph.cache).
type Graph struct {
	GeneratedAt       Stamp
	SourceGeneratedAt string
	Edges             []Edge
}

// SourceGraph is the part of the service graph's GET /v1/graph the controller
// reads (specs/009-service-graph/contracts). src and dst are namespace names,
// or "<kind>:<address>" for dependencies outside the cluster.
type SourceGraph struct {
	GeneratedAt string `json:"generated_at"`
	Edges       []Edge `json:"edges"`
}

// GraphSource fetches the service graph.
type GraphSource interface {
	Fetch(ctx context.Context) (*SourceGraph, error)
}

// parseWaitFor turns one dependency.kyverno.io/wait-for value, a
// comma-separated list of host:port, into the namespaces it waits for: the
// second dot label of each host (graph.wait-for). Same-namespace and
// single-label hosts give nothing.
func parseWaitFor(ns, value string) []string {
	var out []string
	for _, entry := range strings.Split(value, ",") {
		host := strings.TrimSpace(entry)
		if i := strings.LastIndex(host, ":"); i >= 0 {
			host = host[:i]
		}
		labels := strings.Split(host, ".")
		if len(labels) < 2 || labels[1] == "" || labels[1] == ns {
			continue
		}
		if !slices.Contains(out, labels[1]) {
			out = append(out, labels[1])
		}
	}
	return out
}

// waitForEdges reads the wait-for annotation of every Deployment,
// StatefulSet and CronJob pod template.
func waitForEdges(ctx context.Context, kube kubernetes.Interface) ([]Edge, error) {
	type tmpl struct {
		ns  string
		ann map[string]string
	}
	var tmpls []tmpl
	deps, err := kube.AppsV1().Deployments("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	for _, d := range deps.Items {
		tmpls = append(tmpls, tmpl{d.Namespace, d.Spec.Template.Annotations})
	}
	sts, err := kube.AppsV1().StatefulSets("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	for _, s := range sts.Items {
		tmpls = append(tmpls, tmpl{s.Namespace, s.Spec.Template.Annotations})
	}
	cjs, err := kube.BatchV1().CronJobs("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, err
	}
	for _, cj := range cjs.Items {
		tmpls = append(tmpls, tmpl{cj.Namespace, cj.Spec.JobTemplate.Spec.Template.Annotations})
	}
	var out []Edge
	for _, t := range tmpls {
		for _, dst := range parseWaitFor(t.ns, t.ann[annWaitFor]) {
			out = append(out, Edge{Src: t.ns, Dst: dst, Kinds: []string{kindWaitFor}})
		}
	}
	return out, nil
}

// buildGraph keeps the source's declared and live edges and the Wait-for
// edges whose two ends are live namespaces, drops self-edges, and merges
// the kinds of duplicate edges (graph.cache).
func buildGraph(src *SourceGraph, waitFor []Edge, live map[string]bool, now time.Time) Graph {
	type key struct{ src, dst string }
	kinds := map[key][]string{}
	add := func(e Edge, allowed func(string) bool) {
		if e.Src == e.Dst || !live[e.Src] || !live[e.Dst] {
			return
		}
		k := key{e.Src, e.Dst}
		for _, kind := range e.Kinds {
			if allowed(kind) && !slices.Contains(kinds[k], kind) {
				kinds[k] = append(kinds[k], kind)
			}
		}
	}
	for _, e := range src.Edges {
		add(e, func(k string) bool { return k == kindDeclared || k == kindLive })
	}
	for _, e := range waitFor {
		add(e, func(k string) bool { return k == kindWaitFor })
	}
	g := Graph{GeneratedAt: stampOf(now), SourceGeneratedAt: src.GeneratedAt, Edges: []Edge{}}
	for k, ks := range kinds {
		if len(ks) == 0 {
			continue
		}
		sort.Strings(ks)
		g.Edges = append(g.Edges, Edge{Src: k.src, Dst: k.dst, Kinds: ks})
	}
	sort.Slice(g.Edges, func(i, j int) bool {
		if g.Edges[i].Src != g.Edges[j].Src {
			return g.Edges[i].Src < g.Edges[j].Src
		}
		return g.Edges[i].Dst < g.Edges[j].Dst
	})
	return g
}

func loadGraph(ctx context.Context, kube kubernetes.Interface, namespace string) (*Graph, error) {
	cm, err := kube.CoreV1().ConfigMaps(namespace).Get(ctx, cmGraph, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	g := &Graph{GeneratedAt: parseStamp(cm.Data["generatedAt"]), SourceGeneratedAt: cm.Data["sourceGeneratedAt"]}
	if g.GeneratedAt.IsZero() {
		return nil, nil
	}
	if err := json.Unmarshal([]byte(cm.Data["edges"]), &g.Edges); err != nil {
		return nil, fmt.Errorf("graph copy edges: %w", err)
	}
	return g, nil
}

func saveGraph(ctx context.Context, kube kubernetes.Interface, namespace string, g Graph) error {
	data := map[string]string{
		"generatedAt":       g.GeneratedAt.String(),
		"sourceGeneratedAt": g.SourceGeneratedAt,
		"edges":             mustJSON(g.Edges),
	}
	cms := kube.CoreV1().ConfigMaps(namespace)
	cm, err := cms.Get(ctx, cmGraph, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		_, err = cms.Create(ctx, &corev1.ConfigMap{ObjectMeta: metav1.ObjectMeta{Name: cmGraph, Namespace: namespace}, Data: data}, metav1.CreateOptions{})
		return err
	}
	if err != nil {
		return err
	}
	cm.Data = data
	_, err = cms.Update(ctx, cm, metav1.UpdateOptions{})
	return err
}

// depGraph is a Graph indexed for the Release. A nil *Graph gives an empty
// depGraph: no edges, so no waits and no pull-forward (graph.missing).
type depGraph struct {
	deps  map[string][]string // src -> what it depends on
	rdeps map[string][]string // dst -> what depends on it
}

func indexGraph(g *Graph) depGraph {
	d := depGraph{deps: map[string][]string{}, rdeps: map[string][]string{}}
	if g == nil {
		return d
	}
	for _, e := range g.Edges {
		d.deps[e.Src] = append(d.deps[e.Src], e.Dst)
		d.rdeps[e.Dst] = append(d.rdeps[e.Dst], e.Src)
	}
	return d
}

func walk(adj map[string][]string, from []string) map[string]bool {
	seen := map[string]bool{}
	stack := append([]string(nil), from...)
	for len(stack) > 0 {
		n := stack[len(stack)-1]
		stack = stack[:len(stack)-1]
		for _, m := range adj[n] {
			if !seen[m] {
				seen[m] = true
				stack = append(stack, m)
			}
		}
	}
	return seen
}

// dependents counts the namespaces that depend on ns directly or through
// others (release.order, priority.hub).
func (d depGraph) dependents(ns string) int {
	r := walk(d.rdeps, []string{ns})
	delete(r, ns)
	return len(r)
}

// reach is every namespace the given ones depend on, directly or through others.
func (d depGraph) reach(from []string) map[string]bool { return walk(d.deps, from) }

// sccs returns the strongly connected components of the graph over the
// given extra nodes too (Tarjan), each sorted (release.cycles).
func (d depGraph) sccs(extra []string) [][]string {
	nodeSet := map[string]bool{}
	for _, n := range extra {
		nodeSet[n] = true
	}
	for s, ds := range d.deps {
		nodeSet[s] = true
		for _, t := range ds {
			nodeSet[t] = true
		}
	}
	nodes := make([]string, 0, len(nodeSet))
	for n := range nodeSet {
		nodes = append(nodes, n)
	}
	sort.Strings(nodes)

	index := map[string]int{}
	low := map[string]int{}
	onStack := map[string]bool{}
	var stack []string
	var out [][]string
	next := 0
	var connect func(v string)
	connect = func(v string) {
		index[v], low[v] = next, next
		next++
		stack = append(stack, v)
		onStack[v] = true
		for _, w := range d.deps[v] {
			if _, seen := index[w]; !seen {
				connect(w)
				low[v] = min(low[v], low[w])
			} else if onStack[w] {
				low[v] = min(low[v], index[w])
			}
		}
		if low[v] == index[v] {
			var comp []string
			for {
				w := stack[len(stack)-1]
				stack = stack[:len(stack)-1]
				onStack[w] = false
				comp = append(comp, w)
				if w == v {
					break
				}
			}
			sort.Strings(comp)
			out = append(out, comp)
		}
	}
	for _, n := range nodes {
		if _, seen := index[n]; !seen {
			connect(n)
		}
	}
	return out
}
