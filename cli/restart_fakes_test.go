package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"sort"
	"strconv"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Fakes for the restart verbs. No test makes a live call or sleeps: the
// fake cluster owns the clock, and Sleep moves it forward. With operator
// on, the fake acts like GoKubeDownscaler 1.4.4 every 30 s of fake time:
// a held namespace's workloads go to 0 with a record, a CronJob is
// suspended with one, and once the hold is gone (or has ended) each
// recorded workload gets its count back and loses the record.

var rsT0 = time.Date(2026, 12, 23, 22, 0, 0, 0, time.UTC)

type fakeRsWorkload struct {
	kind        rsKind
	ns, name    string
	replicas    int32
	current     int32
	ready       int32
	suspended   bool
	annotations map[string]string
	labels      map[string]string
	readyAt     time.Time
	// stuckStop: the operator cannot take it to 0. stuckReady: its pods
	// never become Ready.
	stuckStop, stuckReady bool
}

type fakeRsCluster struct {
	t          *testing.T
	now        time.Time
	lastOp     time.Time
	operator   bool
	readyDelay time.Duration
	namespaces map[string]*corev1.Namespace
	workloads  map[string]*fakeRsWorkload // "kind/ns/name"
	objects    map[string][]byte          // Get answers for other kinds, "ns/resource/name"
	podLists   map[string][]corev1.Pod    // "ns/pods?selector"
	nodes      []corev1.Node
	nodeRun    map[string]*fakeRsNode // by IP
	calls      []string
	writes     []string
	claims     []string
	// onClear runs before ClearHold removes a hold, so a test can look at
	// the cluster at the moment a batch starts.
	onClear func(ns string)
	// readErr, while set, fails every Get and List, as an API server that
	// does not answer. clearFails[ns] fails that many more ClearHolds.
	readErr    error
	clearFails map[string]int
}

func newFakeRsCluster(t *testing.T) *fakeRsCluster {
	t.Helper()
	f := &fakeRsCluster{
		t:          t,
		now:        rsT0,
		lastOp:     rsT0,
		operator:   true,
		readyDelay: 20 * time.Second,
		namespaces: map[string]*corev1.Namespace{},
		workloads:  map[string]*fakeRsWorkload{},
		objects:    map[string][]byte{},
		podLists:   map[string][]corev1.Pod{},
		nodeRun:    map[string]*fakeRsNode{},
		clearFails: map[string]int{},
	}
	// A healthy group 1: the gate targets of plan.md, all Ready.
	f.ns("kube-system", "")
	f.ns("kube-downscaler", "1-critical")
	f.ns("vault", "1-critical")
	f.ns("dbaas", "1-critical")
	f.ns("technitium", "1-critical")
	f.ns("traefik", "1-critical")
	f.ns("authentik", "1-critical")
	f.deploy("kube-system", "coredns", 2)
	f.deploy("kube-downscaler", "go-kube-downscaler", 1)
	f.deploy("technitium", "technitium", 1)
	f.deploy("traefik", "traefik", 3)
	f.deploy("authentik", "goauthentik-server", 3)
	f.sts("dbaas", "mysql-v26", 1)
	f.sts("vault", "vault", 1)
	f.vaultActive(true)
	f.cnpg("Cluster in healthy state", "pg-cluster-v18-2", true)
	f.node("k8s-node1", "10.0.20.101")
	f.node("k8s-node2", "10.0.20.102")
	return f
}

// ---- building the cluster ---------------------------------------------------

func (f *fakeRsCluster) ns(name, group string) *corev1.Namespace {
	n := &corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{}, Annotations: map[string]string{}}}
	if group != "" {
		n.Labels[rsGroupLabel] = group
	}
	f.namespaces[name] = n
	return n
}

func (f *fakeRsCluster) add(kind rsKind, ns, name string, replicas int32) *fakeRsWorkload {
	w := &fakeRsWorkload{kind: kind, ns: ns, name: name, replicas: replicas, current: replicas, ready: replicas, annotations: map[string]string{}}
	f.workloads[string(kind)+"/"+ns+"/"+name] = w
	return w
}

func (f *fakeRsCluster) deploy(ns, name string, replicas int32) *fakeRsWorkload {
	return f.add(rsDeployment, ns, name, replicas)
}

func (f *fakeRsCluster) sts(ns, name string, replicas int32) *fakeRsWorkload {
	return f.add(rsStatefulSet, ns, name, replicas)
}

func (f *fakeRsCluster) cron(ns, name string, suspended bool) *fakeRsWorkload {
	w := f.add(rsCronJob, ns, name, 0)
	w.suspended = suspended
	return w
}

func (f *fakeRsCluster) w(kind rsKind, ns, name string) *fakeRsWorkload {
	f.t.Helper()
	w, ok := f.workloads[string(kind)+"/"+ns+"/"+name]
	if !ok {
		f.t.Fatalf("no fake %s %s/%s", kind, ns, name)
	}
	return w
}

// app adds a namespace in a group with n one-replica Deployments.
func (f *fakeRsCluster) app(name, group string, n int) {
	f.ns(name, group)
	for i := 0; i < n; i++ {
		f.deploy(name, fmt.Sprintf("%s-%d", name, i), 1)
	}
}

func (f *fakeRsCluster) vaultActive(ready bool) {
	f.podLists["vault/pods?vault-active=true"] = []corev1.Pod{rsFakePod("vault", "vault-0", ready)}
}

func (f *fakeRsCluster) cnpg(phase, primary string, primaryReady bool) {
	b, _ := json.Marshal(map[string]any{"status": map[string]string{"phase": phase, "currentPrimary": primary}})
	f.objects["dbaas/clusters.postgresql.cnpg.io/pg-cluster-v18"] = b
	pb, _ := json.Marshal(rsFakePod("dbaas", primary, primaryReady))
	f.objects["dbaas/pods/"+primary] = pb
}

func (f *fakeRsCluster) node(name, ip string) *fakeRsNode {
	f.nodes = append(f.nodes, corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Status: corev1.NodeStatus{Addresses: []corev1.NodeAddress{
			{Type: corev1.NodeInternalIP, Address: "2001:470:5a7f:20::1"},
			{Type: corev1.NodeInternalIP, Address: ip},
			{Type: corev1.NodeHostName, Address: name},
		}},
	})
	n := &fakeRsNode{answers: map[string]fakeRsAnswer{}}
	f.nodeRun[ip] = n
	return n
}

func rsFakePod(ns, name string, ready bool) corev1.Pod {
	st := corev1.ConditionFalse
	if ready {
		st = corev1.ConditionTrue
	}
	return corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns},
		Status:     corev1.PodStatus{Conditions: []corev1.PodCondition{{Type: corev1.PodReady, Status: st}}},
	}
}

// hold puts a hold on a namespace by hand, as an earlier `hold` would.
func (f *fakeRsCluster) hold(ns string, until time.Time) {
	f.namespaces[ns].Annotations[rsHoldKey] = rsHoldPrefix + until.UTC().Format(time.RFC3339)
}

// ---- the clock and the operator ---------------------------------------------

func (f *fakeRsCluster) sleep(ctx context.Context, d time.Duration) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	f.now = f.now.Add(d)
	if f.operator && f.now.Sub(f.lastOp) >= 30*time.Second {
		f.operate()
		f.lastOp = f.now
	}
	f.settle()
	return nil
}

// advance moves the clock in poll-sized steps, as a run would.
func (f *fakeRsCluster) advance(d time.Duration) {
	for end := f.now.Add(d); f.now.Before(end); {
		_ = f.sleep(context.Background(), rsPollEvery)
	}
}

func (f *fakeRsCluster) heldNow(ns string) bool {
	if ns == "kube-system" || ns == "kube-downscaler" || strings.HasPrefix(ns, "p-") {
		return false // the operator's excluded namespaces
	}
	v, ok := f.namespaces[ns].Annotations[rsHoldKey]
	if !ok {
		return false
	}
	until, err := time.Parse(time.RFC3339, strings.TrimPrefix(v, rsHoldPrefix))
	return err == nil && f.now.Before(until)
}

func (f *fakeRsCluster) operate() {
	for _, w := range f.workloads {
		if f.heldNow(w.ns) {
			switch {
			case w.kind == rsCronJob && !w.suspended:
				w.annotations[rsRecordKey] = "false"
				w.suspended = true
			case w.kind != rsCronJob && w.replicas > 0 && !w.stuckStop:
				w.annotations[rsRecordKey] = strconv.Itoa(int(w.replicas))
				w.replicas, w.current, w.ready = 0, 0, 0
			}
			continue
		}
		rec, ok := w.annotations[rsRecordKey]
		if !ok {
			continue
		}
		delete(w.annotations, rsRecordKey)
		if w.kind == rsCronJob {
			w.suspended = rec == "true"
			continue
		}
		n, _ := strconv.Atoi(rec)
		w.replicas = int32(n)
		w.readyAt = f.now.Add(f.readyDelay)
	}
}

// settle starts the pods of a scaled-up workload once its delay passed.
func (f *fakeRsCluster) settle() {
	for _, w := range f.workloads {
		if w.kind == rsCronJob || w.replicas == 0 || w.stuckReady || f.now.Before(w.readyAt) {
			continue
		}
		w.current, w.ready = w.replicas, w.replicas
	}
}

// ---- rsKube -----------------------------------------------------------------

func (f *fakeRsCluster) Get(_ context.Context, ns, resource, name string) ([]byte, error) {
	f.calls = append(f.calls, "get "+ns+"/"+resource+"/"+name)
	if f.readErr != nil {
		return nil, f.readErr
	}
	switch resource {
	case "deployments", "statefulsets":
		kind := rsDeployment
		if resource == "statefulsets" {
			kind = rsStatefulSet
		}
		if w, ok := f.workloads[string(kind)+"/"+ns+"/"+name]; ok {
			return json.Marshal(f.render(w))
		}
	default:
		if b, ok := f.objects[ns+"/"+resource+"/"+name]; ok {
			return b, nil
		}
	}
	return nil, fmt.Errorf("%s %s/%s (NotFound): %w", resource, ns, name, errMtNotFound)
}

func (f *fakeRsCluster) List(_ context.Context, ns, resource, selector string) ([]byte, error) {
	key := ns + "/" + resource
	if selector != "" {
		key += "?" + selector
	}
	f.calls = append(f.calls, "list "+key)
	if f.readErr != nil {
		return nil, f.readErr
	}
	var items []any
	switch resource {
	case "namespaces":
		for _, name := range sortedKeys(f.namespaces) {
			items = append(items, f.namespaces[name])
		}
	case "nodes":
		for _, n := range f.nodes {
			items = append(items, n)
		}
	case "deployments", "statefulsets", "cronjobs":
		kind := map[string]rsKind{"deployments": rsDeployment, "statefulsets": rsStatefulSet, "cronjobs": rsCronJob}[resource]
		for _, k := range sortedKeys(f.workloads) {
			if w := f.workloads[k]; w.kind == kind && (ns == "" || w.ns == ns) {
				items = append(items, f.render(w))
			}
		}
	case "pods":
		for _, p := range f.podLists[key] {
			items = append(items, p)
		}
	default:
		f.t.Fatalf("fake List: unexpected %s", key)
	}
	return json.Marshal(map[string]any{"apiVersion": "v1", "kind": "List", "items": items})
}

func (f *fakeRsCluster) Exec(context.Context, string, string, string, []string, io.Reader, io.Writer) error {
	f.t.Fatal("the restart verbs never exec")
	return nil
}

func (f *fakeRsCluster) SetHold(_ context.Context, ns, value string) error {
	f.calls = append(f.calls, "hold "+ns)
	f.writes = append(f.writes, "hold "+ns+" "+value)
	n, ok := f.namespaces[ns]
	if !ok {
		return fmt.Errorf("namespace %s (NotFound): %w", ns, errMtNotFound)
	}
	n.Annotations[rsHoldKey] = value
	return nil
}

func (f *fakeRsCluster) ClearHold(_ context.Context, ns string) error {
	if f.onClear != nil {
		f.onClear(ns)
	}
	f.calls = append(f.calls, "clear "+ns)
	if f.clearFails[ns] > 0 {
		f.clearFails[ns]--
		return fmt.Errorf("namespaces %q: context deadline exceeded", ns)
	}
	f.writes = append(f.writes, "clear "+ns)
	delete(f.namespaces[ns].Annotations, rsHoldKey)
	return nil
}

func (f *fakeRsCluster) render(w *fakeRsWorkload) any {
	meta := metav1.ObjectMeta{Name: w.name, Namespace: w.ns, Labels: w.labels, Annotations: map[string]string{}}
	for k, v := range w.annotations {
		meta.Annotations[k] = v
	}
	replicas := w.replicas
	switch w.kind {
	case rsDeployment:
		return appsv1.Deployment{ObjectMeta: meta, Spec: appsv1.DeploymentSpec{Replicas: &replicas},
			Status: appsv1.DeploymentStatus{Replicas: w.current, ReadyReplicas: w.ready}}
	case rsStatefulSet:
		return appsv1.StatefulSet{ObjectMeta: meta, Spec: appsv1.StatefulSetSpec{Replicas: &replicas},
			Status: appsv1.StatefulSetStatus{Replicas: w.current, ReadyReplicas: w.ready}}
	}
	suspend := w.suspended
	return batchv1.CronJob{ObjectMeta: meta, Spec: batchv1.CronJobSpec{Suspend: &suspend}}
}

// ---- nodes ------------------------------------------------------------------

type fakeRsAnswer struct {
	out string
	err error
}

// fakeRsNode answers a command on a node by its argv joined with spaces.
// A command with no answer fails as pgrep does when it finds nothing.
type fakeRsNode struct {
	answers map[string]fakeRsAnswer
	calls   []string
}

func (n *fakeRsNode) Run(_ context.Context, argv ...string) (string, error) {
	key := strings.Join(argv, " ")
	n.calls = append(n.calls, key)
	if a, ok := n.answers[key]; ok {
		return a.out, a.err
	}
	return "", fakeRsExit(1)
}

// fakeRsExit is a command that exited non-zero on the node.
type fakeRsExit int

func (e fakeRsExit) Error() string { return "exit status " + strconv.Itoa(int(e)) }
func (e fakeRsExit) ExitCode() int { return int(e) }

// ---- the env ----------------------------------------------------------------

func (f *fakeRsCluster) env(out io.Writer) rsEnv {
	return rsEnv{
		Kube: f,
		Node: func(ip string) mtNode {
			if n, ok := f.nodeRun[ip]; ok {
				return n
			}
			f.t.Fatalf("no fake node at %s", ip)
			return nil
		},
		Now:   func() time.Time { return f.now },
		Sleep: f.sleep,
		Out:   out,
		Claim: func(label, purpose string, ttl time.Duration) error {
			f.claims = append(f.claims, fmt.Sprintf("claim %s %s", label, ttl))
			return nil
		},
		Unclaim: func(label string) error { f.claims = append(f.claims, "release "+label); return nil },
		Reclaim: func(label, purpose string, ttl time.Duration) {},
	}
}

// writesOf are the namespaces a write verb ("hold" or "clear") touched, in order.
func (f *fakeRsCluster) writesOf(verb string) []string {
	var out []string
	for _, w := range f.writes {
		if rest, ok := strings.CutPrefix(w, verb+" "); ok {
			out = append(out, strings.Fields(rest)[0])
		}
	}
	return out
}

func rsSortedCopy(s []string) []string {
	out := append([]string(nil), s...)
	sort.Strings(out)
	return out
}
