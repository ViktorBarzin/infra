package main

import (
	"bytes"
	"context"
	"encoding/json"
	"slices"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// quotaKube serves a namespace's ResourceQuotas, LimitRanges and Sofia
// Deployments over the fake world.
type quotaKube struct {
	mtKube
	lists map[string]any
}

func (k quotaKube) List(ctx context.Context, ns, resource, selector string) ([]byte, error) {
	if v, ok := k.lists[ns+"/"+resource]; ok && selector == "" {
		return json.Marshal(v)
	}
	return k.mtKube.List(ctx, ns, resource, selector)
}

// learnQuota gives the learn Twin a container with no limit, and namespace
// learn a 4-aux tier-quota with usedMemory of its 16Gi limits.memory in
// use, a LimitRange whose default limit is 1Gi, and the Sofia Deployment
// learn, whose pod takes that default.
func learnQuota(w *wfWorld, env mtWindowEnv, usedMemory string) mtWindowEnv {
	q := resource.MustParse
	tw := w.twins["learn/learn"]
	tw.Deployment.Spec.Template.Spec.Containers = []corev1.Container{{Name: "learn"}}
	w.twins["learn/learn"] = tw
	rq := corev1.ResourceQuota{ObjectMeta: metav1.ObjectMeta{Name: "tier-quota", Namespace: "learn"}, Status: corev1.ResourceQuotaStatus{
		Hard: corev1.ResourceList{"limits.memory": q("16Gi"), "pods": q("20"), "requests.cpu": q("2"), "requests.memory": q("3Gi")},
		Used: corev1.ResourceList{"limits.memory": q(usedMemory), "pods": q("5"), "requests.cpu": q("500m"), "requests.memory": q("1Gi")},
	}}
	lr := corev1.LimitRange{ObjectMeta: metav1.ObjectMeta{Name: "tier-defaults", Namespace: "learn"}, Spec: corev1.LimitRangeSpec{Limits: []corev1.LimitRangeItem{{
		Type: corev1.LimitTypeContainer, Default: corev1.ResourceList{corev1.ResourceMemory: q("1Gi")}, DefaultRequest: corev1.ResourceList{corev1.ResourceMemory: q("64Mi")},
	}}}}
	dep := appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "learn", Namespace: "learn"}, Spec: appsv1.DeploymentSpec{
		Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "learn"}}}},
	}}
	env.Kube = quotaKube{mtKube: env.Kube, lists: map[string]any{
		"learn/resourcequotas": mtObjList[corev1.ResourceQuota]{Items: []corev1.ResourceQuota{rq}},
		"learn/limitranges":    mtObjList[corev1.LimitRange]{Items: []corev1.LimitRange{lr}},
		"learn/deployments":    mtObjList[appsv1.Deployment]{Items: []appsv1.Deployment{dep}},
	}}
	return env
}

// drill.trial: an app whose namespace quota cannot hold its trial Twin and
// one more pod of its Sofia app sits the trial out, so the quota never
// refuses a Sofia pod while the trial runs; the other apps go on.
func TestDrillTrial_QuotaWithoutRoomSitsOut(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := wfDrill(t, learnQuota(w, w.env(&out), "15Gi"), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	wfNone(t, w.log, "apply Deployment learn/learn-twin")
	wfAssertOrder(t, w.log, "apply Deployment tatkovagradina/tatkovagradina-twin")
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillPass || !slices.Contains(r.Skipped, "learn/learn") {
		t.Fatalf("record %+v", r)
	}
	if !strings.Contains(out.String(), "limits.memory") {
		t.Fatalf("the skip does not name the quota:\n%s", out.String())
	}
}

// drill.trial: with room for the trial Twin and one more Sofia pod, the
// app has its trial.
func TestDrillTrial_QuotaWithRoomRuns(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := wfDrill(t, learnQuota(w, w.env(&out), "13Gi"), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	wfAssertOrder(t, w.log, "apply Deployment learn/learn-twin")
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillPass || slices.Contains(r.Skipped, "learn/learn") {
		t.Fatalf("record %+v", r)
	}
}

// drill.trial: a Deployment that Sablier parks at 0 replicas keeps its room
// in the quota, because a visit wakes it while the trial runs; a trial that
// would take that room sits out.
func TestDrillTrial_QuotaKeepsRoomForSablierWake(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	env := learnQuota(w, w.env(&out), "13Gi")
	qk := env.Kube.(quotaKube)
	zero := int32(0)
	parked := appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: "parked", Namespace: "learn", Labels: map[string]string{mtSablierEnable: "true"}}, Spec: appsv1.DeploymentSpec{
		Replicas: &zero,
		Template: corev1.PodTemplateSpec{Spec: corev1.PodSpec{Containers: []corev1.Container{{Name: "parked", Resources: corev1.ResourceRequirements{
			Limits: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("3Gi")}}}}}},
	}}
	deps := qk.lists["learn/deployments"].(mtObjList[appsv1.Deployment])
	deps.Items = append(deps.Items, parked)
	qk.lists["learn/deployments"] = deps
	if err := wfDrill(t, env, "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	wfNone(t, w.log, "apply Deployment learn/learn-twin")
	if r := w.drills[mtDrillTrial]; !slices.Contains(r.Skipped, "learn/learn") {
		t.Fatalf("record %+v", r)
	}
}
