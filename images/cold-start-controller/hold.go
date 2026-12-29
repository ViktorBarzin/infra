package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"time"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes"
)

// holdValue is GoKubeDownscaler 1.4.4's force-downtime format: "until "
// and an RFC 3339 time (parseDirectionalTimeSpan in the operator). Past
// that time it restores every workload it holds there, so a Hold ends with
// the controller stopped (hold.expiry).
func holdValue(until time.Time) string { return "until " + stampOf(until).String() }

func scalePatch(record string, spec map[string]any) []byte {
	b, _ := json.Marshal(map[string]any{
		"metadata": map[string]any{"annotations": map[string]string{annOriginalReplicas: record}},
		"spec":     spec,
	})
	return b
}

// applyHold holds the target namespaces until the given time (hold.apply).
// It annotates every namespace first, so the operator keeps a scaled
// workload down, then scales each Deployment and StatefulSet above 0 to 0
// and suspends each running CronJob, writing the record in the operator's
// own format in the same patch. A workload at 0 with no record, such as a
// Sablier-parked app, stays as it is and stays parked after the Release.
// A failed namespace annotation is an error, so the caller tries again; a
// failed scale is only logged, because the operator scales an annotated
// namespace down by itself on its next scan.
func applyHold(ctx context.Context, kube kubernetes.Interface, targets []string, until time.Time, logf func(string, ...any)) error {
	value := holdValue(until)
	set := map[string]bool{}
	var errs []error
	sorted := append([]string(nil), targets...)
	sort.Strings(sorted)
	for _, ns := range sorted {
		err := patchNamespaceAnnotation(ctx, kube, ns, annForceDowntime, &value)
		if apierrors.IsNotFound(err) {
			continue // deleted since it was listed: nothing to hold
		}
		if err != nil {
			errs = append(errs, fmt.Errorf("annotate %s: %w", ns, err))
			continue
		}
		set[ns] = true
	}
	if len(set) == 0 {
		return errors.Join(errs...)
	}
	opts := metav1.PatchOptions{}
	if deps, err := kube.AppsV1().Deployments("").List(ctx, metav1.ListOptions{}); err != nil {
		logf("list deployments", "err", err)
	} else {
		for _, d := range deps.Items {
			if n := desired(d.Spec.Replicas); set[d.Namespace] && n > 0 {
				p := scalePatch(strconv.Itoa(int(n)), map[string]any{"replicas": 0})
				if _, err := kube.AppsV1().Deployments(d.Namespace).Patch(ctx, d.Name, types.MergePatchType, p, opts); err != nil {
					logf("scale deployment", "namespace", d.Namespace, "name", d.Name, "err", err)
				}
			}
		}
	}
	if sts, err := kube.AppsV1().StatefulSets("").List(ctx, metav1.ListOptions{}); err != nil {
		logf("list statefulsets", "err", err)
	} else {
		for _, s := range sts.Items {
			if n := desired(s.Spec.Replicas); set[s.Namespace] && n > 0 {
				p := scalePatch(strconv.Itoa(int(n)), map[string]any{"replicas": 0})
				if _, err := kube.AppsV1().StatefulSets(s.Namespace).Patch(ctx, s.Name, types.MergePatchType, p, opts); err != nil {
					logf("scale statefulset", "namespace", s.Namespace, "name", s.Name, "err", err)
				}
			}
		}
	}
	if cjs, err := kube.BatchV1().CronJobs("").List(ctx, metav1.ListOptions{}); err != nil {
		logf("list cronjobs", "err", err)
	} else {
		for _, cj := range cjs.Items {
			if set[cj.Namespace] && (cj.Spec.Suspend == nil || !*cj.Spec.Suspend) {
				// The operator records a CronJob's previous suspend flag as a bool.
				p := scalePatch(strconv.FormatBool(false), map[string]any{"suspend": true})
				if _, err := kube.BatchV1().CronJobs(cj.Namespace).Patch(ctx, cj.Name, types.MergePatchType, p, opts); err != nil {
					logf("suspend cronjob", "namespace", cj.Namespace, "name", cj.Name, "err", err)
				}
			}
		}
	}
	return errors.Join(errs...)
}

// releaseNamespace removes the Hold annotation only; GoKubeDownscaler
// restores the workloads within one scan (release.remove).
// A namespace deleted since the Hold counts as released.
func releaseNamespace(ctx context.Context, kube kubernetes.Interface, ns string) error {
	err := patchNamespaceAnnotation(ctx, kube, ns, annForceDowntime, nil)
	if apierrors.IsNotFound(err) {
		return nil
	}
	return err
}
