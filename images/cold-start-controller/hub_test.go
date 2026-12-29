package main

import (
	"fmt"
	"testing"
	"time"

	schedulingv1 "k8s.io/api/scheduling/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
)

// hubCluster has vault with n dependents and redis with 2.
func hubCluster(n int, withClass bool) []runtime.Object {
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
	if withClass {
		objs = append(objs, &schedulingv1.PriorityClass{ObjectMeta: metav1.ObjectMeta{Name: priorityClassHub}, Value: 1100000})
	}
	return objs
}

// priority.hub: a critical namespace with 20 or more transitive dependents
// gets the hub annotation; one with fewer does not.
func TestHubAnnotation(t *testing.T) {
	e := newEnv(t, hubCluster(20, true)...)
	e.start()
	e.tick()
	if got := e.ns("vault").Annotations[annHub]; got != "true" {
		t.Fatalf("vault hub = %q, want true", got)
	}
	if _, has := e.ns("redis").Annotations[annHub]; has {
		t.Fatal("redis with 2 dependents marked as a hub")
	}
}

// priority.hub: the annotation is removed, not set to false, when the
// namespace falls below 20, and never put on a non-critical namespace.
func TestHubAnnotationRemovedBelow20(t *testing.T) {
	e := newEnv(t, hubCluster(19, true)...)
	for _, name := range []string{"vault", "web"} {
		v := "true"
		if err := patchNamespaceAnnotation(e.ctx, e.kube, name, annHub, &v); err != nil {
			t.Fatal(err)
		}
	}
	e.start()
	e.tick()
	for _, name := range []string{"vault", "web"} {
		if _, has := e.ns(name).Annotations[annHub]; has {
			t.Errorf("%s keeps the hub annotation", name)
		}
	}
}

// priority.hub: without PriorityClass critical-hub the controller adds no
// annotation, since Kyverno would then name a class that does not exist.
func TestNoHubAnnotationWithoutPriorityClass(t *testing.T) {
	e := newEnv(t, hubCluster(25, false)...)
	e.start()
	e.tick()
	if _, has := e.ns("vault").Annotations[annHub]; has {
		t.Fatal("hub annotation added without the PriorityClass")
	}
}
