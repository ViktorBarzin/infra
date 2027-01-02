package main

import (
	"strings"
	"testing"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

func tNode(name string, memGi int64, taints ...corev1.Taint) corev1.Node {
	return corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: name, Labels: map[string]string{ndHostnameKey: name}},
		Spec:       corev1.NodeSpec{Taints: taints},
		Status: corev1.NodeStatus{
			Allocatable: corev1.ResourceList{
				corev1.ResourceCPU:    resource.MustParse("8"),
				corev1.ResourceMemory: *resource.NewQuantity(memGi<<30, resource.BinarySI),
				corev1.ResourcePods:   resource.MustParse("110"),
			},
			Conditions: []corev1.NodeCondition{{Type: corev1.NodeReady, Status: corev1.ConditionTrue}},
		},
	}
}

func tPod(ns, name, node, kind string, memMi int64) corev1.Pod {
	p := corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{Namespace: ns, Name: name, Labels: map[string]string{"app": name}},
		Spec: corev1.PodSpec{NodeName: node, Containers: []corev1.Container{{Name: "c",
			Resources: corev1.ResourceRequirements{Requests: corev1.ResourceList{
				corev1.ResourceMemory: *resource.NewQuantity(memMi<<20, resource.BinarySI),
				corev1.ResourceCPU:    resource.MustParse("10m"),
			}}}}},
		Status: corev1.PodStatus{Phase: corev1.PodRunning,
			Conditions: []corev1.PodCondition{{Type: corev1.PodReady, Status: corev1.ConditionTrue}}},
	}
	if kind != "" {
		yes := true
		p.OwnerReferences = []metav1.OwnerReference{{Kind: kind, Name: name, Controller: &yes}}
	}
	return p
}

// The 2026-12-27 node4 drain: ClickHouse's request fit on no other node
// ("4 Insufficient memory"), so it sat Pending for about 100 minutes. The
// check must name it and refuse, and still place what fits.
func TestPlanDrainNamesWhatGoesPending(t *testing.T) {
	in := ndInput{
		Nodes: []corev1.Node{
			tNode("node4", 32), tNode("node2", 4), tNode("node3", 4),
			tNode("master", 16, corev1.Taint{Key: "node-role.kubernetes.io/control-plane", Effect: corev1.TaintEffectNoSchedule}),
		},
		Pods: []corev1.Pod{
			tPod("claude-sessions", "clickhouse-0", "node4", "StatefulSet", 6144),
			tPod("web", "blog", "node4", "ReplicaSet", 512),
			tPod("monitoring", "node-exporter-x", "node4", "DaemonSet", 64),
			tPod("woodpecker", "wp-bare", "node4", "", 128),
			tPod("busy", "filler", "node2", "ReplicaSet", 3584),
		},
		Groups: map[string]string{"claude-sessions": "2-user-facing"},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Pending) != 1 || plan.Pending[0].Pod != "claude-sessions/clickhouse-0" {
		t.Fatalf("pending = %+v, want clickhouse only", plan.Pending)
	}
	if !strings.Contains(plan.Pending[0].Why, "2 Insufficient memory") || !strings.Contains(plan.Pending[0].Why, "1 untolerated taint") {
		t.Errorf("why = %q", plan.Pending[0].Why)
	}
	if len(plan.Moves) != 1 || plan.Moves[0].Node != "node3" {
		t.Errorf("moves = %+v, want blog on node3 (most free memory)", plan.Moves)
	}
	if len(plan.Bare) != 1 || plan.Bare[0] != "woodpecker/wp-bare" {
		t.Errorf("bare = %v", plan.Bare)
	}
	msg := plan.refusal(false, false)
	for _, want := range []string{"1 critical or user-facing pod(s) would go Pending", "clickhouse-0 [2-user-facing] (6144 MiB", "--force"} {
		if !strings.Contains(msg, want) {
			t.Errorf("refusal lacks %q:\n%s", want, msg)
		}
	}
}

func TestPlanDrainFitsAndRespectsPinsAndAntiAffinity(t *testing.T) {
	traefik := func(name, node string) corev1.Pod {
		p := tPod("traefik", name, node, "ReplicaSet", 256)
		p.Labels = map[string]string{"app": "traefik"}
		p.Spec.Affinity = &corev1.Affinity{PodAntiAffinity: &corev1.PodAntiAffinity{
			RequiredDuringSchedulingIgnoredDuringExecution: []corev1.PodAffinityTerm{{
				TopologyKey:   ndHostnameKey,
				LabelSelector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "traefik"}},
			}}}}
		return p
	}
	local := tPod("ci", "workspace", "node4", "StatefulSet", 64)
	local.Spec.Volumes = []corev1.Volume{{Name: "w", VolumeSource: corev1.VolumeSource{
		PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "ws"}}}}
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 8), tNode("node3", 8)},
		Pods: []corev1.Pod{
			traefik("t-a", "node4"), traefik("t-b", "node2"),
			local,
		},
		Pinned: map[string]string{"ci/ws": "node4"},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Moves) != 1 || plan.Moves[0].Node != "node3" {
		t.Errorf("traefik must avoid node2, which runs the other replica: %+v", plan.Moves)
	}
	if len(plan.Pending) != 1 || !strings.Contains(plan.Pending[0].Why, "local to node4") {
		t.Errorf("a pod on a node4-local volume cannot move: %+v", plan.Pending)
	}
}

func TestPlanDrainBlockedByZeroDisruptionPDB(t *testing.T) {
	one := tPod("app", "solo", "node4", "ReplicaSet", 64)
	pg := tPod("dbaas", "pg-1", "node4", "", 64)
	pg.Labels = map[string]string{"cnpg.io/cluster": "pg", "cnpg.io/instanceRole": "primary"}
	in := ndInput{
		Nodes: []corev1.Node{tNode("node4", 32), tNode("node2", 8)},
		Pods:  []corev1.Pod{one, pg},
		PDBs: []policyv1.PodDisruptionBudget{
			{ObjectMeta: metav1.ObjectMeta{Namespace: "app", Name: "solo"},
				Spec: policyv1.PodDisruptionBudgetSpec{Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"app": "solo"}}}},
			{ObjectMeta: metav1.ObjectMeta{Namespace: "dbaas", Name: "pg-primary"},
				Spec: policyv1.PodDisruptionBudgetSpec{Selector: &metav1.LabelSelector{MatchLabels: map[string]string{"cnpg.io/cluster": "pg", "cnpg.io/instanceRole": "primary"}}}},
		},
	}
	plan := ndPlanDrain("node4", in)
	if len(plan.Blocked) != 1 || !strings.HasPrefix(plan.Blocked[0], "app/solo") {
		t.Errorf("blocked = %v, want app/solo only (the CNPG primary is switched over instead)", plan.Blocked)
	}
}

func tCluster(current, target string, instances, ready int) ndCNPGCluster {
	var c ndCNPGCluster
	c.Metadata.Namespace, c.Metadata.Name = "dbaas", "pg-cluster-v18"
	c.Spec.Instances = instances
	c.Status.ReadyInstances = ready
	c.Status.CurrentPrimary, c.Status.TargetPrimary = current, target
	c.Status.Phase = "Cluster in healthy state"
	return c
}

func cnpgPod(name, node string, ready bool) corev1.Pod {
	p := tPod("dbaas", name, node, "", 4608)
	p.Labels = map[string]string{"cnpg.io/cluster": "pg-cluster-v18", "cnpg.io/podRole": "instance"}
	if !ready {
		p.Status.Conditions[0].Status = corev1.ConditionFalse
	}
	return p
}

// The 2026-12-26 reboot of node4 while it held the CNPG primary: the drain
// must switch the primary to a ready replica on another node first.
func TestPlanSwitchovers(t *testing.T) {
	pods := []corev1.Pod{cnpgPod("pg-cluster-v18-2", "node4", true), cnpgPod("pg-cluster-v18-1", "node2", true)}

	moves, refuse := ndPlanSwitchovers("node4", []ndCNPGCluster{tCluster("pg-cluster-v18-2", "pg-cluster-v18-2", 2, 2)}, pods)
	if len(refuse) != 0 || len(moves) != 1 || moves[0].To != "pg-cluster-v18-1" {
		t.Fatalf("moves=%+v refuse=%v", moves, refuse)
	}
	if moves, _ := ndPlanSwitchovers("node2", []ndCNPGCluster{tCluster("pg-cluster-v18-2", "pg-cluster-v18-2", 2, 2)}, pods); len(moves) != 0 {
		t.Errorf("primary not on the node, yet moves = %+v", moves)
	}
	pods[1] = cnpgPod("pg-cluster-v18-1", "node2", false)
	if _, refuse := ndPlanSwitchovers("node4", []ndCNPGCluster{tCluster("pg-cluster-v18-2", "pg-cluster-v18-2", 2, 1)}, pods); len(refuse) != 1 || !strings.Contains(refuse[0], "not settled") {
		t.Errorf("a cluster with a replica still starting must wait: %v", refuse)
	}
	if _, refuse := ndPlanSwitchovers("node4", []ndCNPGCluster{tCluster("pg-cluster-v18-2", "pg-cluster-v18-2", 1, 1)}, pods[:1]); len(refuse) != 1 || !strings.Contains(refuse[0], "no ready replica") {
		t.Errorf("a single instance cannot switch over: %v", refuse)
	}
}

func TestPromotePatchMatchesCNPGPlugin(t *testing.T) {
	got := string(ndPromotePatch("pg-cluster-v18-1", "2026-12-27T19:00:00Z"))
	for _, want := range []string{`"targetPrimary":"pg-cluster-v18-1"`, `"phase":"Switchover in progress"`, `"targetPrimaryTimestamp":"2026-12-27T19:00:00Z"`} {
		if !strings.Contains(got, want) {
			t.Errorf("patch %s lacks %s", got, want)
		}
	}
}

func TestVaultActive(t *testing.T) {
	v := func(name, node, active string) corev1.Pod {
		p := tPod("vault", name, node, "StatefulSet", 256)
		p.Labels = map[string]string{"app.kubernetes.io/name": "vault", "component": "server", "vault-active": active, "vault-sealed": "false"}
		return p
	}
	active, on, standby := ndVaultActive("node1", []corev1.Pod{v("vault-0", "node1", "true"), v("vault-1", "node5", "false")})
	if active != "vault-0" || !on || !standby {
		t.Errorf("got %s %v %v", active, on, standby)
	}
	if _, on, _ := ndVaultActive("node2", []corev1.Pod{v("vault-0", "node1", "true")}); on {
		t.Error("active pod is not on node2")
	}
}

func TestUnschedulableAndStillPending(t *testing.T) {
	p := tPod("claude-sessions", "clickhouse-0", "", "StatefulSet", 6144)
	p.Status = corev1.PodStatus{Phase: corev1.PodPending, Conditions: []corev1.PodCondition{
		{Type: corev1.PodScheduled, Status: corev1.ConditionFalse, Reason: corev1.PodReasonUnschedulable}}}
	got := ndUnschedulable([]corev1.Pod{p, tPod("a", "b", "node2", "ReplicaSet", 1)})
	if len(got) != 1 || got[0] != "claude-sessions/clickhouse-0" {
		t.Fatalf("got %v", got)
	}
	if s := ndStillPending([]string{"x/a", "x/b"}, []string{"x/b", "y/c"}); len(s) != 1 || s[0] != "x/b" {
		t.Errorf("still = %v", s)
	}
}

func TestNodeArgs(t *testing.T) {
	a, err := ndParseArgs("drain", []string{"k8s-node4", "--dry-run"})
	if err != nil || a.Node != "k8s-node4" || !a.DryRun || a.Force {
		t.Errorf("got %+v %v", a, err)
	}
	if _, err := ndParseArgs("drain", nil); err == nil {
		t.Error("no node must be an error")
	}
	if _, err := ndParseArgs("drain", []string{"a", "b"}); err == nil {
		t.Error("two nodes must be an error")
	}
}
