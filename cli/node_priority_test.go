package main

import (
	"compress/gzip"
	"encoding/json"
	"io"
	"os"
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	schedulingv1 "k8s.io/api/scheduling/v1"
)

func tPrio(p corev1.Pod, prio int32, never bool) corev1.Pod {
	p.Spec.Priority = &prio
	if never {
		n := corev1.PreemptNever
		p.Spec.PreemptionPolicy = &n
	}
	return p
}

// A critical pod evicted from node4 fits on node2 by preempting a
// nice-to-have pod; the nice-to-have pod then has nowhere to go, is listed
// as Pending, and does not stop the drain (Viktor, 2026-12-27).
func TestPlanDrainPreemptsLowerPriority(t *testing.T) {
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 4)},
		Pods: []corev1.Pod{
			tPrio(tPod("dbaas", "mysql-0", "node4", "StatefulSet", 2048), 1000000, false),
			tPrio(tPod("trading", "bot", "node2", "ReplicaSet", 3072), 100000, true),
		},
		Groups: map[string]string{"dbaas": "1-critical", "trading": "3-nice-to-have"},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Moves) != 1 || plan.Moves[0].Node != "node2" || len(plan.Moves[0].Preempts) != 1 || plan.Moves[0].Preempts[0] != "trading/bot" {
		t.Fatalf("moves = %+v, want mysql on node2 preempting trading/bot", plan.Moves)
	}
	if len(plan.Pending) != 1 || plan.Pending[0].Pod != "trading/bot" || plan.Pending[0].Group != "3-nice-to-have" {
		t.Fatalf("pending = %+v, want the preempted trading/bot", plan.Pending)
	}
	if msg := plan.refusal(false, false); msg != "" {
		t.Errorf("a nice-to-have pod going Pending refused the drain:\n%s", msg)
	}
	if !strings.Contains(plan.summary(), "trading/bot") {
		t.Errorf("summary does not list the Pending pod: %s", plan.summary())
	}
}

// ClickHouse runs with preemptionPolicy Never: it may not evict anyone, so
// with no free room it goes Pending even above lower-priority pods.
func TestPlanDrainNeverDoesNotPreempt(t *testing.T) {
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 4)},
		Pods: []corev1.Pod{
			tPrio(tPod("claude-sessions", "clickhouse-0", "node4", "StatefulSet", 2048), 200000, true),
			tPrio(tPod("trading", "bot", "node2", "ReplicaSet", 3072), 100000, true),
		},
		Groups: map[string]string{"claude-sessions": "2-user-facing", "trading": "3-nice-to-have"},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Moves) != 0 || len(plan.Pending) != 1 || plan.Pending[0].Pod != "claude-sessions/clickhouse-0" {
		t.Fatalf("moves=%+v pending=%+v, want clickhouse Pending", plan.Moves, plan.Pending)
	}
	if msg := plan.refusal(false, false); !strings.Contains(msg, "clickhouse-0") || !strings.Contains(msg, "2-user-facing") {
		t.Errorf("a user-facing pod with nowhere to go must refuse:\n%s", msg)
	}
}

// Equal priority never preempts, and a namespace with no group label that
// the restart verbs count as group 1 (kube-system) refuses.
func TestPlanDrainEqualPriorityAndImplicitCritical(t *testing.T) {
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 4)},
		Pods: []corev1.Pod{
			tPrio(tPod("kube-system", "coredns", "node4", "ReplicaSet", 2048), 600000, false),
			tPrio(tPod("web", "blog", "node2", "ReplicaSet", 3072), 600000, false),
		},
		Groups: map[string]string{"web": "2-user-facing"},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Pending) != 1 || plan.Pending[0].Pod != "kube-system/coredns" || plan.Pending[0].Group != "1-critical" {
		t.Fatalf("pending = %+v", plan.Pending)
	}
	if plan.refusal(false, false) == "" {
		t.Error("a kube-system pod with nowhere to go must refuse")
	}
}

func readGz(t *testing.T, name string, v any) {
	t.Helper()
	f, err := os.Open("testdata/node/" + name)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	r, err := gzip.NewReader(f)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.NewDecoder(r).Decode(v); err != nil {
		t.Fatal(err)
	}
}

func readJSON(t *testing.T, name string, v any) {
	t.Helper()
	raw, err := os.ReadFile("testdata/node/" + name)
	if err != nil {
		t.Fatal(err)
	}
	if err := json.Unmarshal(raw, v); err != nil {
		t.Fatal(err)
	}
}

// The cluster as it was on 2026-12-27 21:07 UTC (trimmed to the fields the
// check reads): workers at 91-96% of memory requests.
func recordedInput(t *testing.T) ndInput {
	var nodes corev1.NodeList
	var pods corev1.PodList
	var pvs corev1.PersistentVolumeList
	var pdbs policyv1.PodDisruptionBudgetList
	var nss corev1.NamespaceList
	readJSON(t, "nodes.json", &nodes)
	readGz(t, "pods.json.gz", &pods)
	readJSON(t, "pvs.json", &pvs)
	readJSON(t, "pdbs.json", &pdbs)
	readJSON(t, "namespaces.json", &nss)
	var pcs schedulingv1.PriorityClassList
	readJSON(t, "priorityclasses.json", &pcs)
	f, err := os.Open("testdata/node/templates.json.gz")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	zr, err := gzip.NewReader(f)
	if err != nil {
		t.Fatal(err)
	}
	raw, err := io.ReadAll(zr)
	if err != nil {
		t.Fatal(err)
	}
	tc := map[string]string{}
	if err := ndParseTemplates("", raw, tc); err != nil {
		t.Fatal(err)
	}
	return ndInput{Nodes: nodes.Items, Pods: pods.Items, PDBs: pdbs.Items,
		Pinned: ndPinnedVolumes(pvs.Items), Groups: ndNamespaceGroups(nss.Items),
		TemplateClass: tc, Classes: ndClasses(pcs.Items)}
}

// On the recorded cluster, for every node: no pod with preemptionPolicy
// Never preempts, every preemptor outranks each of its victims, and every
// pod that ends Pending is named with its group.
func TestPlanDrainRecordedClusterInvariants(t *testing.T) {
	in := recordedInput(t)
	prio := map[string]int32{}
	never := map[string]bool{}
	cur := map[string]int32{}
	for _, p := range in.Pods {
		prio[ndPodName(p)], never[ndPodName(p)] = ndRecreatedPriority(in, p)
		never[ndPodName(p)] = !never[ndPodName(p)]
		cur[ndPodName(p)] = ndPriority(p)
	}
	for _, n := range in.Nodes {
		plan := ndPlanDrain(n.Name, in)
		for _, m := range plan.Moves {
			if len(m.Preempts) > 0 && never[m.Pod] {
				t.Errorf("%s: %s has preemptionPolicy Never but preempts %v", n.Name, m.Pod, m.Preempts)
			}
			for _, v := range m.Preempts {
				if cur[v] >= prio[m.Pod] {
					t.Errorf("%s: %s (%d) preempts %s (%d)", n.Name, m.Pod, prio[m.Pod], v, cur[v])
				}
			}
		}
		for _, m := range plan.Pending {
			if m.Group == "" {
				t.Errorf("%s: Pending %s has no group", n.Name, m.Pod)
			}
		}
	}
	// node4 holds the claude-sessions ClickHouse that sat Pending for 100 min.
	for _, m := range ndPlanDrain("k8s-node4", in).Moves {
		if m.Pod == "claude-sessions/clickhouse-0" && len(m.Preempts) > 0 {
			t.Errorf("clickhouse preempted %v", m.Preempts)
		}
	}
}

// Pods running at another class than their group's (here nice-to-have,
// preemption Never) come back at their group's class when the drain
// re-creates them, if their template names no class: Kyverno fills it from
// the restart group. A template that names a class keeps it.
func TestPlanDrainUsesTheClassARecreatedPodGets(t *testing.T) {
	yes := true
	owned := func(p corev1.Pod, rs string) corev1.Pod {
		p.OwnerReferences[0].Name = rs
		p.OwnerReferences[0].Controller = &yes
		return p
	}
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 4)},
		Pods: []corev1.Pod{
			owned(tPrio(tPod("pvc-autoresizer", "ctrl-x", "node4", "ReplicaSet", 2048), 100000, true), "ctrl"),
			owned(tPrio(tPod("pinned", "old-x", "node4", "ReplicaSet", 3000), 100000, true), "old"),
			tPrio(tPod("trading", "bot", "node2", "ReplicaSet", 3072), 100000, true),
		},
		Groups:        map[string]string{"pvc-autoresizer": "1-critical", "pinned": "1-critical", "trading": "3-nice-to-have"},
		TemplateClass: map[string]string{"ReplicaSet/pvc-autoresizer/ctrl": "", "ReplicaSet/pinned/old": "nice-to-have"},
		Classes: map[string]ndClass{
			"critical":     {Value: 1000000},
			"nice-to-have": {Value: 100000, Never: true},
		},
	}
	plan := ndPlanDrain("node4", in)
	var ctrl *ndMove
	for i := range plan.Moves {
		if plan.Moves[i].Pod == "pvc-autoresizer/ctrl-x" {
			ctrl = &plan.Moves[i]
		}
	}
	if ctrl == nil || len(ctrl.Preempts) != 1 {
		t.Fatalf("moves = %+v, want the controller back at critical, preempting trading/bot", plan.Moves)
	}
	for _, m := range plan.Pending {
		if m.Pod == "pinned/old-x" && !strings.Contains(m.Why, "preemptionPolicy Never") {
			t.Errorf("a template that names nice-to-have keeps preemption Never: %+v", m)
		}
	}
}

// A pod in a critical namespace annotated cold-start.viktorbarzin.me/hub=true
// comes back at critical-hub when its template names no class (ADR-0068), so
// it preempts a critical pod that an ordinary critical pod could not.
func TestPlanDrainHubNamespaceGetsCriticalHub(t *testing.T) {
	yes := true
	vault := tPrio(tPod("vault", "vault-x", "node4", "ReplicaSet", 2048), 1000000, false)
	vault.OwnerReferences[0].Name = "vault"
	vault.OwnerReferences[0].Controller = &yes
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 4)},
		Pods: []corev1.Pod{
			vault,
			tPrio(tPod("dbaas", "mysql-0", "node2", "StatefulSet", 3072), 1000000, false),
		},
		Groups:        map[string]string{"vault": "1-critical", "dbaas": "1-critical"},
		Hubs:          ndNamespaceHubs([]corev1.Namespace{tHubNS("vault")}),
		TemplateClass: map[string]string{"ReplicaSet/vault/vault": ""},
		Classes: map[string]ndClass{
			"critical":     {Value: 1000000},
			"critical-hub": {Value: 1100000},
		},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Moves) != 1 || plan.Moves[0].Pod != "vault/vault-x" || len(plan.Moves[0].Preempts) != 1 || plan.Moves[0].Preempts[0] != "dbaas/mysql-0" {
		t.Fatalf("moves=%+v pending=%+v, want vault at critical-hub preempting dbaas/mysql-0", plan.Moves, plan.Pending)
	}
}

func tHubNS(name string) corev1.Namespace {
	var ns corev1.Namespace
	ns.Name = name
	ns.Annotations = map[string]string{"cold-start.viktorbarzin.me/hub": "true"}
	return ns
}

// A planned outage of the only node that can run a pod (the GPU node) is
// accepted with --accept-pending: the must-land pods no longer refuse the
// drain, and the summary still names them.
func TestPlanDrainAcceptPending(t *testing.T) {
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 4)},
		Pods: []corev1.Pod{
			tPrio(tPod("claude-sessions", "clickhouse-0", "node4", "StatefulSet", 2048), 200000, true),
			tPrio(tPod("trading", "bot", "node2", "ReplicaSet", 3072), 100000, true),
		},
		Groups: map[string]string{"claude-sessions": "2-user-facing", "trading": "3-nice-to-have"},
	}
	plan := ndPlanDrain("node4", in)
	if msg := plan.refusal(false, true); msg != "" {
		t.Errorf("--accept-pending still refused:\n%s", msg)
	}
	if msg := plan.refusal(false, false); !strings.Contains(msg, "--accept-pending") {
		t.Errorf("the refusal does not name --accept-pending:\n%s", msg)
	}
	if !strings.Contains(plan.summary(), "clickhouse-0") {
		t.Errorf("summary does not name the accepted Pending pod:\n%s", plan.summary())
	}
}
