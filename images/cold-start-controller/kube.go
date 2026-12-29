package main

import (
	"context"
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	appsv1 "k8s.io/api/apps/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
)

// nsInfo is one live namespace.
type nsInfo struct {
	Name        string
	Group       string
	Labelled    string // the raw restart-group label, "" when absent
	Annotations map[string]string
}

func listNamespaces(ctx context.Context, kube kubernetes.Interface) (map[string]nsInfo, error) {
	list, err := kube.CoreV1().Namespaces().List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list namespaces: %w", err)
	}
	out := make(map[string]nsInfo, len(list.Items))
	for _, ns := range list.Items {
		out[ns.Name] = nsInfo{
			Name:        ns.Name,
			Group:       groupOf(ns.Labels),
			Labelled:    ns.Labels[labelGroup],
			Annotations: ns.Annotations,
		}
	}
	return out, nil
}

// cloudPrefix starts every namespace Cloud owns. The live operator runs with
// EXCLUDE_NAMESPACES=...,^p-, so it never restores a p-* workload: a Hold
// there would leave it at 0 for good.
const cloudPrefix = "p-"

// heldTargets is every namespace labelled 2-user-facing or 3-nice-to-have,
// never a critical, unlabelled or Cloud (p-*) one (hold.targets, hold.cloud).
func heldTargets(nss map[string]nsInfo) map[string]string {
	out := map[string]string{}
	for name, ns := range nss {
		if held(ns.Labelled) && !strings.HasPrefix(name, cloudPrefix) {
			out[name] = ns.Labelled
		}
	}
	return out
}

func desired(r *int32) int32 {
	if r == nil {
		return 1
	}
	return *r
}

// readiness is the set of namespaces that are not Ready. A namespace is Ready
// when each Deployment and StatefulSet has as many Ready replicas as it asks
// for (release.deps) and none still carries GoKubeDownscaler's record, which
// means the operator has not restored it yet.
type readiness map[string]bool

func (r readiness) ready(ns string) bool { return !r[ns] }

func readReadiness(ctx context.Context, kube kubernetes.Interface) (readiness, error) {
	notReady := readiness{}
	deps, err := kube.AppsV1().Deployments("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list deployments: %w", err)
	}
	for _, d := range deps.Items {
		if _, rec := d.Annotations[annOriginalReplicas]; rec || d.Status.ReadyReplicas < desired(d.Spec.Replicas) {
			notReady[d.Namespace] = true
		}
	}
	sts, err := kube.AppsV1().StatefulSets("").List(ctx, metav1.ListOptions{})
	if err != nil {
		return nil, fmt.Errorf("list statefulsets: %w", err)
	}
	for _, s := range sts.Items {
		if _, rec := s.Annotations[annOriginalReplicas]; rec || s.Status.ReadyReplicas < desired(s.Spec.Replicas) {
			notReady[s.Namespace] = true
		}
	}
	return notReady, nil
}

// twins lists the Deployments labelled island-twin=true: a maintenance
// window is open while there are any (rehearsal.window).
func twins(deps []appsv1.Deployment) []string {
	var out []string
	for _, d := range deps {
		if d.Labels[labelIslandTwin] == "true" {
			out = append(out, d.Namespace+"/"+d.Name)
		}
	}
	sort.Strings(out)
	return out
}

// patchNamespaceAnnotation sets an annotation, or removes it when value is nil,
// with a JSON merge patch that touches nothing else.
func patchNamespaceAnnotation(ctx context.Context, kube kubernetes.Interface, ns, key string, value *string) error {
	body := map[string]any{"metadata": map[string]any{"annotations": map[string]any{key: value}}}
	b, _ := json.Marshal(body)
	_, err := kube.CoreV1().Namespaces().Patch(ctx, ns, types.MergePatchType, b, metav1.PatchOptions{})
	return err
}
