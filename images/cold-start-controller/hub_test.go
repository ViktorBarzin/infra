package main

import (
	"fmt"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
	"k8s.io/apimachinery/pkg/runtime"
)

// hubCluster has vault with n dependents and redis with 2.
func hubCluster(n int) []runtime.Object {
	objs := baseObjects(t0.Add(-30 * 24 * time.Hour))
	objs = append(objs, namespace("redis", groupCritical), namespace("web", groupNiceToHave))
	var pairs []string
	for i := range n {
		name := fmt.Sprintf("app%02d", i)
		objs = append(objs, namespace(name, groupNiceToHave))
		pairs = append(pairs, name, "vault")
	}
	pairs = append(pairs, "web", "redis", "app00", "redis")
	objs = append(objs, graphCopy(pairs...))
	return objs
}

func (e *env) annotateHub(names ...string) {
	e.t.Helper()
	v := "true"
	for _, name := range names {
		if err := patchNamespaceAnnotation(e.ctx, e.kube, name, annHub, &v); err != nil {
			e.t.Fatal(err)
		}
	}
}

func (e *env) namespacePatches() int {
	n := 0
	for _, a := range e.kube.Actions() {
		if a.GetVerb() == "patch" && a.GetResource().Resource == "namespaces" {
			n++
		}
	}
	return n
}

// priority.hub, alert.hub-drift: a critical namespace with 20 or more
// transitive dependents and no hub annotation is drift with want=true; the
// controller reports it and writes no annotation.
func TestHubDriftWhenAnnotationMissing(t *testing.T) {
	e := newEnv(t, hubCluster(20)...)
	e.start()
	e.tick()
	m := e.c.metrics
	if got := testutil.ToFloat64(m.hubDrift.WithLabelValues("vault", "true")); got != 1 {
		t.Fatalf("cold_start_hub_drift{vault,true} = %v, want 1", got)
	}
	if n := testutil.CollectAndCount(m.hubDrift); n != 1 {
		t.Fatalf("%d drift series, want 1 (redis has 2 dependents)", n)
	}
	if n := e.namespacePatches(); n != 0 {
		t.Fatalf("controller patched namespaces %d times", n)
	}
	if _, has := e.ns("vault").Annotations[annHub]; has {
		t.Fatal("controller wrote the hub annotation")
	}
}

// priority.hub, alert.hub-drift: an annotated namespace below 20 dependents,
// or not critical, is drift with want=false; the annotation stays.
func TestHubDriftBelow20(t *testing.T) {
	e := newEnv(t, hubCluster(19)...)
	e.annotateHub("vault", "web")
	e.start()
	e.tick()
	m := e.c.metrics
	for _, name := range []string{"vault", "web"} {
		if got := testutil.ToFloat64(m.hubDrift.WithLabelValues(name, "false")); got != 1 {
			t.Errorf("cold_start_hub_drift{%s,false} = %v, want 1", name, got)
		}
		if got := e.ns(name).Annotations[annHub]; got != "true" {
			t.Errorf("%s hub annotation = %q, want it kept", name, got)
		}
	}
	if n := testutil.CollectAndCount(m.hubDrift); n != 2 {
		t.Fatalf("%d drift series, want 2", n)
	}
}

// priority.hub: no drift series while the annotations match.
func TestNoHubDriftWhenMatching(t *testing.T) {
	e := newEnv(t, hubCluster(20)...)
	e.annotateHub("vault")
	e.start()
	e.tick()
	if n := testutil.CollectAndCount(e.c.metrics.hubDrift); n != 0 {
		t.Fatalf("%d drift series with matching annotations, want 0", n)
	}
}
