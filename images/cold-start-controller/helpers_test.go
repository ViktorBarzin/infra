package main

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"strconv"
	"testing"
	"time"

	dto "github.com/prometheus/client_model/go"
	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/fake"
)

const ctrlNS = "cold-start-controller"

var t0 = time.Date(2026, 12, 29, 10, 0, 0, 0, time.UTC)

type fakeVMs struct {
	vms []VM
	err error
}

func (f *fakeVMs) VMs(context.Context) ([]VM, error) { return f.vms, f.err }

// fakeMetrics serves Prometheus text; empty text reads as unreachable.
type fakeMetrics struct{ text string }

func (f *fakeMetrics) Read(context.Context) (map[string]*dto.MetricFamily, error) {
	if f.text == "" {
		return nil, errors.New("unreachable")
	}
	return parseMetrics(f.text)
}

type fakeGraph struct {
	g     *SourceGraph
	err   error
	calls int
}

func (f *fakeGraph) Fetch(context.Context) (*SourceGraph, error) {
	f.calls++
	if f.g == nil && f.err == nil {
		return nil, errors.New("service graph held")
	}
	return f.g, f.err
}

type env struct {
	t     *testing.T
	ctx   context.Context
	kube  *fake.Clientset
	vms   *fakeVMs
	etcd  *fakeMetrics
	host  *fakeMetrics
	graph *fakeGraph
	clock time.Time
	c     *Controller
}

func ptr[T any](v T) *T { return &v }

func namespace(name, group string) *corev1.Namespace {
	ns := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{}}}
	if group != "" {
		ns.Labels[labelGroup] = group
	}
	return ns
}

func deploy(ns, name string, replicas, ready int32) *appsv1.Deployment {
	return &appsv1.Deployment{
		ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name},
		Spec:       appsv1.DeploymentSpec{Replicas: ptr(replicas)},
		Status:     appsv1.DeploymentStatus{ReadyReplicas: ready},
	}
}

func statefulset(ns, name string, replicas *int32, ready int32) *appsv1.StatefulSet {
	return &appsv1.StatefulSet{
		ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name},
		Spec:       appsv1.StatefulSetSpec{Replicas: replicas},
		Status:     appsv1.StatefulSetStatus{ReadyReplicas: ready},
	}
}

func cronjob(ns, name string, suspend *bool) *batchv1.CronJob {
	return &batchv1.CronJob{
		ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name},
		Spec:       batchv1.CronJobSpec{Schedule: "0 * * * *", Suspend: suspend},
	}
}

func node(name string, opportunistic bool) *corev1.Node {
	n := &corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: name}}
	if opportunistic {
		n.Spec.Taints = []corev1.Taint{{Key: taintOpportunistic, Value: "true", Effect: corev1.TaintEffectNoSchedule}}
	}
	return n
}

func apiPod(start time.Time) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Namespace: apiServerNamespace, Name: apiServerPod},
		Status:     corev1.PodStatus{StartTime: &metav1.Time{Time: start}},
	}
}

// baseObjects is a small cluster: two boot nodes and an opportunistic one,
// the API server pod, and critical, unlabelled and Cloud namespaces.
func baseObjects(apiStart time.Time) []runtime.Object {
	return []runtime.Object{
		node("k8s-master", false), node("k8s-node1", false), node("dell-worker", true),
		apiPod(apiStart),
		namespace(ctrlNS, groupCritical),
		namespace("vault", groupCritical), deploy("vault", "vault", 1, 1),
		namespace("kube-system", ""),
		namespace("p-guest", ""),
	}
}

func youngVMs(uptime time.Duration) []VM {
	return []VM{
		{Name: "k8s-master", Status: "running", Uptime: uptime},
		{Name: "k8s-node1", Status: "running", Uptime: uptime},
	}
}

// newEnv builds a controller whose VMs have been up for an hour: no Cold
// start, so tests that do not set up one get none.
func newEnv(t *testing.T, objs ...runtime.Object) *env {
	t.Helper()
	e := &env{
		t:     t,
		ctx:   context.Background(),
		kube:  fake.NewClientset(objs...),
		vms:   &fakeVMs{vms: youngVMs(time.Hour)},
		etcd:  &fakeMetrics{},
		host:  &fakeMetrics{},
		graph: &fakeGraph{},
		clock: t0,
	}
	e.c = e.newController()
	return e
}

func (e *env) newController() *Controller {
	return &Controller{
		kube:      e.kube,
		pve:       e.vms,
		etcd:      e.etcd,
		host:      e.host,
		graphSrc:  e.graph,
		namespace: ctrlNS,
		now:       func() time.Time { return e.clock },
		log:       slog.New(slog.NewTextHandler(io.Discard, nil)),
		metrics:   newMetrics(func() int64 { return e.clock.Unix() }),
	}
}

func (e *env) start() {
	e.t.Helper()
	if err := e.c.Init(e.ctx); err != nil {
		e.t.Fatal(err)
	}
}

// restart replaces the controller with a fresh process on the same cluster.
func (e *env) restart() {
	e.c = e.newController()
	e.start()
}

func (e *env) tick() { e.c.Tick(e.ctx) }

func (e *env) advance(d time.Duration) {
	e.clock = e.clock.Add(d)
	e.tick()
}

func (e *env) ns(name string) *corev1.Namespace {
	e.t.Helper()
	ns, err := e.kube.CoreV1().Namespaces().Get(e.ctx, name, metav1.GetOptions{})
	if err != nil {
		e.t.Fatal(err)
	}
	return ns
}

func (e *env) holdOf(name string) string { return e.ns(name).Annotations[annForceDowntime] }

func (e *env) deployment(ns, name string) *appsv1.Deployment {
	e.t.Helper()
	d, err := e.kube.AppsV1().Deployments(ns).Get(e.ctx, name, metav1.GetOptions{})
	if err != nil {
		e.t.Fatal(err)
	}
	return d
}

func (e *env) setReady(ns, name string, ready int32) {
	e.t.Helper()
	d := e.deployment(ns, name)
	d.Status.ReadyReplicas = ready
	if _, err := e.kube.AppsV1().Deployments(ns).Update(e.ctx, d, metav1.UpdateOptions{}); err != nil {
		e.t.Fatal(err)
	}
}

// operator does what GoKubeDownscaler's scan does in a namespace without a
// Hold: restore each Deployment from its record and delete the record. With
// ready set, the restored pods are Ready at once.
func (e *env) operator(ready bool) {
	e.t.Helper()
	deps, _ := e.kube.AppsV1().Deployments("").List(e.ctx, metav1.ListOptions{})
	for _, d := range deps.Items {
		rec, ok := d.Annotations[annOriginalReplicas]
		if !ok || e.holdOf(d.Namespace) != "" {
			continue
		}
		n, _ := strconv.Atoi(rec)
		d.Spec.Replicas = ptr(int32(n))
		delete(d.Annotations, annOriginalReplicas)
		if ready {
			d.Status.ReadyReplicas = int32(n)
		}
		if _, err := e.kube.AppsV1().Deployments(d.Namespace).Update(e.ctx, &d, metav1.UpdateOptions{}); err != nil {
			e.t.Fatal(err)
		}
	}
}

func (e *env) stateData() map[string]string {
	e.t.Helper()
	cm, err := e.kube.CoreV1().ConfigMaps(ctrlNS).Get(e.ctx, cmState, metav1.GetOptions{})
	if err != nil {
		e.t.Fatal(err)
	}
	return cm.Data
}

func (e *env) released(ns string) bool {
	st := e.c.state.Namespaces[ns]
	return st != nil && !st.ReleasedAt.IsZero()
}

func (e *env) createTrigger(namespaces string) {
	e.t.Helper()
	_, err := e.kube.CoreV1().ConfigMaps(ctrlNS).Create(e.ctx, &corev1.ConfigMap{
		// The API server gives every object a UID; the fake does not.
		ObjectMeta: metav1.ObjectMeta{Name: cmRehearsal, Namespace: ctrlNS, UID: types.UID("trigger-" + strconv.FormatInt(e.clock.UnixNano(), 10))},
		Data:       map[string]string{"namespaces": namespaces},
	}, metav1.CreateOptions{})
	if err != nil {
		e.t.Fatal(err)
	}
}

func (e *env) triggerExists() bool {
	_, err := e.kube.CoreV1().ConfigMaps(ctrlNS).Get(e.ctx, cmRehearsal, metav1.GetOptions{})
	return err == nil
}

func edges(pairs ...string) *SourceGraph {
	g := &SourceGraph{GeneratedAt: "2026-12-29T09:00:00Z"}
	for i := 0; i+1 < len(pairs); i += 2 {
		g.Edges = append(g.Edges, Edge{Src: pairs[i], Dst: pairs[i+1], Kinds: []string{kindDeclared, kindLive}})
	}
	return g
}

func joinObjs(groups ...[]runtime.Object) []runtime.Object {
	var out []runtime.Object
	for _, g := range groups {
		out = append(out, g...)
	}
	return out
}

// graphCopy is a ConfigMap cold-start-graph copied an hour before t0, with
// src->dst pairs of kind declared.
func graphCopy(pairs ...string) *corev1.ConfigMap {
	var es []Edge
	for i := 0; i+1 < len(pairs); i += 2 {
		es = append(es, Edge{Src: pairs[i], Dst: pairs[i+1], Kinds: []string{kindDeclared}})
	}
	return &corev1.ConfigMap{
		ObjectMeta: metav1.ObjectMeta{Name: cmGraph, Namespace: ctrlNS},
		Data: map[string]string{
			"generatedAt":       t0.Add(-time.Hour).Format(time.RFC3339),
			"sourceGeneratedAt": t0.Add(-time.Hour).Format(time.RFC3339),
			"edges":             mustJSON(es),
		},
	}
}

// coldStart starts the controller on a Cold start: young VMs and a fresh
// API server. The first tick applies the Hold.
func (e *env) coldStart() {
	e.vms.vms = youngVMs(2 * time.Minute)
	e.start()
	e.tick()
}

// heldApps adds one namespace per name=group pair, each with a Deployment
// of one replica that is Ready until the Hold stops it.
func heldApps(pairs ...string) []runtime.Object {
	var out []runtime.Object
	for i := 0; i+1 < len(pairs); i += 2 {
		out = append(out, namespace(pairs[i], pairs[i+1]), deploy(pairs[i], "app", 1, 1))
	}
	return out
}

var podGVR = corev1.SchemeGroupVersion.WithResource("pods")
