package main

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

// graph.wait-for: each <service>.<namespace>:<port> entry is an edge to
// <namespace>; same-namespace and single-label hosts are not.
func TestParseWaitFor(t *testing.T) {
	cases := map[string][]string{
		"pg-cluster-rw.dbaas.svc.cluster.local:5432":     {"dbaas"},
		"postgresql.dbaas:5432, redis-master.redis:6379": {"dbaas", "redis"},
		"immich-server.immich:2283":                      nil, // the workload's own namespace
		"localsvc:80":                                    nil,
		"mysql.dbaas:3306,mysql.dbaas:3306":              {"dbaas"},
		"":                                               nil,
	}
	for v, want := range cases {
		if got := parseWaitFor("immich", v); !reflect.DeepEqual(got, want) {
			t.Errorf("parseWaitFor(%q) = %v, want %v", v, got, want)
		}
	}
}

func withWaitFor(d *appsv1.Deployment, v string) *appsv1.Deployment {
	d.Spec.Template.Annotations = map[string]string{annWaitFor: v}
	return d
}

// graph.cache: the copy keeps the declared and live edges and the Wait-for
// edges between live namespaces, drops self-edges, observed-only edges and
// outside nodes, and is refreshed every hour.
func TestGraphCopy(t *testing.T) {
	cj := cronjob("broker-sync", "sync", nil)
	cj.Spec.JobTemplate.Spec.Template.Annotations = map[string]string{annWaitFor: "wealthfolio.wealthfolio:80"}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-30*24*time.Hour)), []runtime.Object{
		namespace("tv", groupUserFacing), namespace("servarr", groupNiceToHave),
		namespace("immich", groupUserFacing), namespace("immich-memories", groupNiceToHave),
		namespace("dbaas", groupCritical), namespace("broker-sync", groupNiceToHave), namespace("wealthfolio", groupNiceToHave),
		withWaitFor(deploy("immich-memories", "app", 1, 1), "immich-server.immich:2283"),
		withWaitFor(deploy("immich", "server", 1, 1), "immich-server.immich:2283,pg-cluster-rw.dbaas.svc.cluster.local:5432"),
		cj,
	})...)
	e.graph.g = &SourceGraph{GeneratedAt: "2026-12-29T09:55:00Z", Edges: []Edge{
		{Src: "immich", Dst: "dbaas", Kinds: []string{"declared", "live", "observed"}},
		{Src: "tv", Dst: "servarr", Kinds: []string{"observed"}},
		{Src: "immich", Dst: "nfs:192.168.1.127", Kinds: []string{"declared"}},
		{Src: "freshrss", Dst: "dbaas", Kinds: []string{"declared"}},
		{Src: "vault", Dst: "vault", Kinds: []string{"live"}},
	}}
	e.start()
	e.tick()

	want := []Edge{
		{Src: "broker-sync", Dst: "wealthfolio", Kinds: []string{"wait-for"}},
		{Src: "immich", Dst: "dbaas", Kinds: []string{"declared", "live", "wait-for"}},
		{Src: "immich-memories", Dst: "immich", Kinds: []string{"wait-for"}},
	}
	if e.c.graph == nil || !reflect.DeepEqual(e.c.graph.Edges, want) {
		t.Fatalf("edges = %+v", e.c.graph)
	}
	cm, err := loadGraph(e.ctx, e.kube, ctrlNS)
	if err != nil || cm == nil || cm.SourceGeneratedAt != "2026-12-29T09:55:00Z" || cm.GeneratedAt.String() != t0.Format(time.RFC3339) {
		t.Fatalf("saved copy = %+v, %v", cm, err)
	}
	var raw []map[string]any
	data, _ := e.kube.Tracker().Get(corev1.SchemeGroupVersion.WithResource("configmaps"), ctrlNS, cmGraph)
	if err := json.Unmarshal([]byte(data.(*corev1.ConfigMap).Data["edges"]), &raw); err != nil || raw[0]["src"] != "broker-sync" {
		t.Fatalf("edges key = %v, %v", raw, err)
	}

	e.advance(30 * time.Minute)
	if e.graph.calls != 1 {
		t.Fatalf("fetched %d times in 30 min", e.graph.calls)
	}
	e.advance(30 * time.Minute)
	if e.graph.calls != 2 {
		t.Fatalf("not refreshed after an hour: %d fetches", e.graph.calls)
	}
}

// graph.cache: a failed fetch keeps the old copy and its age, so the
// stale alert can fire.
func TestGraphFetchFailureKeepsCopy(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-30*24*time.Hour)), []runtime.Object{
		namespace("tv", groupUserFacing), namespace("servarr", groupNiceToHave), graphCopy("tv", "servarr"),
	})...)
	e.start()
	e.tick()
	if e.c.graph == nil || len(e.c.graph.Edges) != 1 {
		t.Fatal("copy lost")
	}
	if age := e.clock.Unix() - e.c.metrics.graphAt.Load(); age != 3600 {
		t.Fatalf("graph age = %d, want 3600", age)
	}
}

func TestSCCs(t *testing.T) {
	g := indexGraph(&Graph{Edges: []Edge{
		{Src: "a", Dst: "b"}, {Src: "b", Dst: "c"}, {Src: "c", Dst: "a"}, {Src: "c", Dst: "d"},
	}})
	got := g.sccs([]string{"e"})
	want := map[string]bool{"a b c": true, "d": true, "e": true}
	if len(got) != 3 {
		t.Fatalf("sccs = %v", got)
	}
	for _, c := range got {
		if !want[strings.Join(c, " ")] {
			t.Fatalf("sccs = %v", got)
		}
	}
	if g.dependents("d") != 3 || g.dependents("a") != 2 {
		t.Fatalf("dependents d=%d a=%d", g.dependents("d"), g.dependents("a"))
	}
}
