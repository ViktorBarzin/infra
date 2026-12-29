package main

import (
	"context"
	"sort"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes"
)

// reconcileHubs gives each namespace labelled 1-critical with at least 20
// transitive dependents the hub annotation, and removes it from every other
// namespace (priority.hub). Kyverno then gives new pods there the class
// critical-hub. The controller adds the annotation only while that
// PriorityClass exists: a pod that names a missing class is refused.
func reconcileHubs(ctx context.Context, kube kubernetes.Interface, nss map[string]nsInfo, d depGraph, logf func(string, ...any)) {
	names := make([]string, 0, len(nss))
	for n := range nss {
		names = append(names, n)
	}
	sort.Strings(names)
	classChecked, classExists := false, false
	value := "true"
	for _, name := range names {
		ns := nss[name]
		want := ns.Labelled == groupCritical && d.dependents(name) >= hubThreshold
		current, has := ns.Annotations[annHub]
		switch {
		case want && current != value:
			if !classChecked {
				_, err := kube.SchedulingV1().PriorityClasses().Get(ctx, priorityClassHub, metav1.GetOptions{})
				classChecked, classExists = true, err == nil
				if err != nil {
					logf("PriorityClass critical-hub missing, no hub annotation added", "err", err)
				}
			}
			if !classExists {
				continue
			}
			if err := patchNamespaceAnnotation(ctx, kube, name, annHub, &value); err != nil {
				logf("set hub annotation", "namespace", name, "err", err)
			}
		case !want && has:
			if err := patchNamespaceAnnotation(ctx, kube, name, annHub, nil); err != nil {
				logf("remove hub annotation", "namespace", name, "err", err)
			}
		}
	}
}
