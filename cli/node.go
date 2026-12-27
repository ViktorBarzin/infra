package main

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
)

// `homelab node drain|test-reboot|uncordon` ([agent-friction] #5). On
// 2026-12-27 a drain of k8s-node4 left ClickHouse Pending for about 100
// minutes because no other node had memory room for its requests, and on
// 2026-12-26 node4 was rebooted with the CNPG primary on it. The checks in
// this file are what those sessions skipped: will every evicted pod fit
// somewhere else, and which single-primary stores live on the node.

// ndHostnameKey is the topology key of a per-node anti-affinity rule and of
// a local volume's node pin.
const ndHostnameKey = "kubernetes.io/hostname"

// ndRes is a pod's or a node's CPU (millicores), memory (bytes) and pod count.
type ndRes struct {
	CPU  int64
	Mem  int64
	Pods int64
}

func (r ndRes) add(o ndRes) ndRes { return ndRes{r.CPU + o.CPU, r.Mem + o.Mem, r.Pods + o.Pods} }
func (r ndRes) sub(o ndRes) ndRes { return ndRes{r.CPU - o.CPU, r.Mem - o.Mem, r.Pods - o.Pods} }
func (r ndRes) fits(free ndRes) bool {
	return r.CPU <= free.CPU && r.Mem <= free.Mem && r.Pods <= free.Pods
}

func ndMiB(b int64) int64 { return b / (1 << 20) }

// ndPodRequests is what the scheduler counts for a pod: the larger of the sum
// of its containers' requests and its largest init container, plus overhead.
func ndPodRequests(p corev1.Pod) ndRes {
	var cpu, mem int64
	for _, c := range p.Spec.Containers {
		cpu += c.Resources.Requests.Cpu().MilliValue()
		mem += c.Resources.Requests.Memory().Value()
	}
	for _, c := range p.Spec.InitContainers {
		if c.RestartPolicy != nil && *c.RestartPolicy == corev1.ContainerRestartPolicyAlways {
			// A sidecar runs for the pod's whole life.
			cpu += c.Resources.Requests.Cpu().MilliValue()
			mem += c.Resources.Requests.Memory().Value()
			continue
		}
		if v := c.Resources.Requests.Cpu().MilliValue(); v > cpu {
			cpu = v
		}
		if v := c.Resources.Requests.Memory().Value(); v > mem {
			mem = v
		}
	}
	if q, ok := p.Spec.Overhead[corev1.ResourceCPU]; ok {
		cpu += q.MilliValue()
	}
	if q, ok := p.Spec.Overhead[corev1.ResourceMemory]; ok {
		mem += q.Value()
	}
	return ndRes{CPU: cpu, Mem: mem, Pods: 1}
}

func ndAllocatable(n corev1.Node) ndRes {
	a := n.Status.Allocatable
	q := func(name corev1.ResourceName) resource.Quantity { return a[name] }
	cpu, mem, pods := q(corev1.ResourceCPU), q(corev1.ResourceMemory), q(corev1.ResourcePods)
	return ndRes{CPU: cpu.MilliValue(), Mem: mem.Value(), Pods: pods.Value()}
}

func ndNodeReady(n corev1.Node) bool {
	for _, c := range n.Status.Conditions {
		if c.Type == corev1.NodeReady {
			return c.Status == corev1.ConditionTrue
		}
	}
	return false
}

func ndPodActive(p corev1.Pod) bool {
	return p.Spec.NodeName != "" && p.Status.Phase != corev1.PodSucceeded && p.Status.Phase != corev1.PodFailed
}

func ndPodName(p corev1.Pod) string { return p.Namespace + "/" + p.Name }

// ndOwnerKind is the kind of the pod's controller, "" for a bare pod.
func ndOwnerKind(p corev1.Pod) string {
	for _, o := range p.OwnerReferences {
		if o.Controller != nil && *o.Controller {
			return o.Kind
		}
	}
	return ""
}

// ndStays reports whether a drain leaves the pod where it is: DaemonSet pods
// and static (mirror) pods.
func ndStays(p corev1.Pod) bool {
	if _, mirror := p.Annotations[corev1.MirrorPodAnnotationKey]; mirror {
		return true
	}
	return ndOwnerKind(p) == "DaemonSet"
}

// ndTolerates reports whether the tolerations accept the taint.
func ndTolerates(tols []corev1.Toleration, t corev1.Taint) bool {
	for _, tol := range tols {
		if tol.Effect != "" && tol.Effect != t.Effect {
			continue
		}
		if tol.Key != "" && tol.Key != t.Key {
			continue
		}
		switch tol.Operator {
		case corev1.TolerationOpExists:
			return true
		case corev1.TolerationOpEqual, "":
			if tol.Key != "" && tol.Value == t.Value {
				return true
			}
		}
	}
	return false
}

// ndMatchesExpr evaluates one node selector requirement against a node.
func ndMatchesExpr(n corev1.Node, e corev1.NodeSelectorRequirement, field bool) bool {
	var v string
	var has bool
	if field {
		v, has = n.Name, e.Key == "metadata.name"
	} else {
		v, has = n.Labels[e.Key]
	}
	in := func() bool {
		for _, x := range e.Values {
			if x == v {
				return true
			}
		}
		return false
	}
	switch e.Operator {
	case corev1.NodeSelectorOpIn:
		return has && in()
	case corev1.NodeSelectorOpNotIn:
		return !has || !in()
	case corev1.NodeSelectorOpExists:
		return has
	case corev1.NodeSelectorOpDoesNotExist:
		return !has
	}
	// Gt and Lt are not used here; let the scheduler judge them.
	return true
}

// ndNodeAllowed checks the pod's node selector and required node affinity.
func ndNodeAllowed(p corev1.Pod, n corev1.Node) bool {
	for k, v := range p.Spec.NodeSelector {
		if n.Labels[k] != v {
			return false
		}
	}
	a := p.Spec.Affinity
	if a == nil || a.NodeAffinity == nil || a.NodeAffinity.RequiredDuringSchedulingIgnoredDuringExecution == nil {
		return true
	}
	for _, term := range a.NodeAffinity.RequiredDuringSchedulingIgnoredDuringExecution.NodeSelectorTerms {
		ok := true
		for _, e := range term.MatchExpressions {
			ok = ok && ndMatchesExpr(n, e, false)
		}
		for _, e := range term.MatchFields {
			ok = ok && ndMatchesExpr(n, e, true)
		}
		if ok {
			return true
		}
	}
	return false
}

// ndAntiAffinityBlocks reports whether a required per-node anti-affinity term
// of p matches a pod already on the candidate node.
func ndAntiAffinityBlocks(p corev1.Pod, onNode []corev1.Pod) bool {
	a := p.Spec.Affinity
	if a == nil || a.PodAntiAffinity == nil {
		return false
	}
	for _, term := range a.PodAntiAffinity.RequiredDuringSchedulingIgnoredDuringExecution {
		if term.TopologyKey != ndHostnameKey {
			continue
		}
		sel, err := metav1.LabelSelectorAsSelector(term.LabelSelector)
		if err != nil {
			continue
		}
		nss := term.Namespaces
		if len(nss) == 0 && term.NamespaceSelector == nil {
			nss = []string{p.Namespace}
		}
		for _, o := range onNode {
			if len(nss) > 0 && !ndContains(nss, o.Namespace) {
				continue
			}
			if sel.Matches(labels.Set(o.Labels)) {
				return true
			}
		}
	}
	return false
}

func ndContains(xs []string, x string) bool {
	for _, v := range xs {
		if v == x {
			return true
		}
	}
	return false
}

// ndInput is the cluster as the drain check reads it.
type ndInput struct {
	Nodes []corev1.Node
	Pods  []corev1.Pod
	// Pinned maps "<ns>/<pvc>" to the node its bound volume is pinned to
	// (a local-path volume's kubernetes.io/hostname affinity).
	Pinned map[string]string
	PDBs   []policyv1.PodDisruptionBudget
}

// ndMove is one evicted pod and where the check placed it.
type ndMove struct {
	Pod  string
	Req  ndRes
	Node string // "" when it fits nowhere
	Why  string // why it fits nowhere
}

// ndDrainPlan is the answer: where every evicted pod goes, which go Pending,
// and what else stops the drain.
type ndDrainPlan struct {
	Node    string
	Moves   []ndMove
	Pending []ndMove
	// Bare are pods with no controller: the drain deletes them for good.
	Bare []string
	// Blocked are pods whose PodDisruptionBudget allows no eviction now, so
	// kubectl drain would retry them until it times out. CNPG primaries are
	// left out: the drain switches them over first.
	Blocked []string
}

// ndPlanDrain simulates the scheduler for the pods a drain of target evicts:
// largest memory request first, each on the eligible node with the most free
// memory. It checks taints, node selectors, required node affinity, per-node
// anti-affinity, local volume pins and the CPU, memory and pod-count room
// left by every pod already running. It does not model preemption, so a pod
// it calls Pending might still evict a lower-priority one; that is the
// outage the check exists to prevent.
func ndPlanDrain(target string, in ndInput) ndDrainPlan {
	plan := ndDrainPlan{Node: target}
	used := map[string]ndRes{}
	podsOn := map[string][]corev1.Pod{}
	for _, p := range in.Pods {
		if !ndPodActive(p) {
			continue
		}
		used[p.Spec.NodeName] = used[p.Spec.NodeName].add(ndPodRequests(p))
		podsOn[p.Spec.NodeName] = append(podsOn[p.Spec.NodeName], p)
	}
	var candidates []corev1.Node
	free := map[string]ndRes{}
	for _, n := range in.Nodes {
		if n.Name == target || n.Spec.Unschedulable || !ndNodeReady(n) {
			continue
		}
		candidates = append(candidates, n)
		free[n.Name] = ndAllocatable(n).sub(used[n.Name])
	}

	var movers []corev1.Pod
	for _, p := range podsOn[target] {
		if ndStays(p) {
			continue
		}
		if ndOwnerKind(p) == "" {
			plan.Bare = append(plan.Bare, ndPodName(p))
			continue
		}
		movers = append(movers, p)
	}
	sort.SliceStable(movers, func(i, j int) bool {
		ri, rj := ndPodRequests(movers[i]), ndPodRequests(movers[j])
		if ri.Mem != rj.Mem {
			return ri.Mem > rj.Mem
		}
		return ndPodName(movers[i]) < ndPodName(movers[j])
	})

	for _, p := range movers {
		req := ndPodRequests(p)
		m := ndMove{Pod: ndPodName(p), Req: req}
		pin := ""
		for _, v := range p.Spec.Volumes {
			if v.PersistentVolumeClaim != nil {
				if n := in.Pinned[p.Namespace+"/"+v.PersistentVolumeClaim.ClaimName]; n != "" {
					pin = n
				}
			}
		}
		if pin == target {
			m.Why = "its volume is local to " + target
			plan.Pending = append(plan.Pending, m)
			continue
		}
		reasons := map[string]int{}
		best := ""
		for _, n := range candidates {
			why := ""
			switch {
			case pin != "" && n.Name != pin:
				why = "volume pinned elsewhere"
			case !ndNodeTolerated(p, n):
				why = "untolerated taint"
			case !ndNodeAllowed(p, n):
				why = "node selector or affinity"
			case ndAntiAffinityBlocks(p, podsOn[n.Name]):
				why = "pod anti-affinity"
			case !req.fits(free[n.Name]):
				why = ndShortOf(req, free[n.Name])
			}
			if why != "" {
				reasons[why]++
				continue
			}
			if best == "" || free[n.Name].Mem > free[best].Mem {
				best = n.Name
			}
		}
		if best == "" {
			m.Why = ndReasonText(reasons, len(candidates))
			plan.Pending = append(plan.Pending, m)
			continue
		}
		m.Node = best
		free[best] = free[best].sub(req)
		podsOn[best] = append(podsOn[best], p)
		plan.Moves = append(plan.Moves, m)
	}
	plan.Blocked = ndBlockedByPDB(target, podsOn[target], in.PDBs)
	return plan
}

func ndNodeTolerated(p corev1.Pod, n corev1.Node) bool {
	for _, t := range n.Spec.Taints {
		if t.Effect == corev1.TaintEffectPreferNoSchedule {
			continue
		}
		if !ndTolerates(p.Spec.Tolerations, t) {
			return false
		}
	}
	return true
}

func ndShortOf(req, free ndRes) string {
	switch {
	case req.Mem > free.Mem:
		return "Insufficient memory"
	case req.CPU > free.CPU:
		return "Insufficient cpu"
	}
	return "Too many pods"
}

// ndReasonText reads like the scheduler's FailedScheduling message.
func ndReasonText(reasons map[string]int, nodes int) string {
	if nodes == 0 {
		return "no other schedulable node"
	}
	var parts []string
	for why, n := range reasons {
		parts = append(parts, fmt.Sprintf("%d %s", n, why))
	}
	sort.Strings(parts)
	return fmt.Sprintf("0/%d other nodes: %s", nodes, strings.Join(parts, ", "))
}

// ndBlockedByPDB lists pods on the node whose PDB allows no disruption now.
func ndBlockedByPDB(target string, onNode []corev1.Pod, pdbs []policyv1.PodDisruptionBudget) []string {
	var out []string
	for _, b := range pdbs {
		if b.Status.DisruptionsAllowed > 0 || b.Spec.Selector == nil {
			continue
		}
		if _, cnpg := b.Spec.Selector.MatchLabels["cnpg.io/cluster"]; cnpg {
			continue
		}
		sel, err := metav1.LabelSelectorAsSelector(b.Spec.Selector)
		if err != nil {
			continue
		}
		for _, p := range onNode {
			if p.Namespace == b.Namespace && !ndStays(p) && sel.Matches(labels.Set(p.Labels)) {
				out = append(out, fmt.Sprintf("%s (PDB %s allows 0 disruptions)", ndPodName(p), b.Name))
			}
		}
	}
	sort.Strings(out)
	return out
}

// ndPinnedVolumes maps each bound PVC to the node its volume is pinned to.
func ndPinnedVolumes(pvs []corev1.PersistentVolume) map[string]string {
	out := map[string]string{}
	for _, pv := range pvs {
		if pv.Spec.ClaimRef == nil || pv.Spec.NodeAffinity == nil || pv.Spec.NodeAffinity.Required == nil {
			continue
		}
		for _, term := range pv.Spec.NodeAffinity.Required.NodeSelectorTerms {
			for _, e := range term.MatchExpressions {
				if e.Key == ndHostnameKey && e.Operator == corev1.NodeSelectorOpIn && len(e.Values) == 1 {
					out[pv.Spec.ClaimRef.Namespace+"/"+pv.Spec.ClaimRef.Name] = e.Values[0]
				}
			}
		}
	}
	return out
}

// ndRefusal is why the plan refuses a drain, "" when it does not. force
// lets the drain delete bare pods.
func (p ndDrainPlan) refusal(force bool) string {
	var b strings.Builder
	if len(p.Pending) > 0 {
		fmt.Fprintf(&b, "%d pod(s) would go Pending: no other node has room for their requests:\n", len(p.Pending))
		for _, m := range p.Pending {
			fmt.Fprintf(&b, "  %s (%d MiB, %dm CPU): %s\n", m.Pod, ndMiB(m.Req.Mem), m.Req.CPU, m.Why)
		}
	}
	if len(p.Blocked) > 0 {
		fmt.Fprintf(&b, "kubectl drain would loop on %d pod(s) until it times out:\n", len(p.Blocked))
		for _, s := range p.Blocked {
			fmt.Fprintf(&b, "  %s\n", s)
		}
	}
	if len(p.Bare) > 0 && !force {
		fmt.Fprintf(&b, "%d pod(s) have no controller, so the drain deletes them for good (pass --force to accept):\n", len(p.Bare))
		for _, s := range p.Bare {
			fmt.Fprintf(&b, "  %s\n", s)
		}
	}
	return b.String()
}

// summary is the plan's one-paragraph report for a drain that goes ahead.
func (p ndDrainPlan) summary() string {
	var b strings.Builder
	var mem int64
	to := map[string]int{}
	for _, m := range p.Moves {
		mem += m.Req.Mem
		to[m.Node]++
	}
	var dest []string
	for n, c := range to {
		dest = append(dest, fmt.Sprintf("%s %d", n, c))
	}
	sort.Strings(dest)
	fmt.Fprintf(&b, "%d pod(s) move off %s (%d MiB of requests); all fit: %s", len(p.Moves), p.Node, ndMiB(mem), strings.Join(dest, ", "))
	if len(p.Bare) > 0 {
		fmt.Fprintf(&b, "; %d bare pod(s) are deleted (--force)", len(p.Bare))
	}
	return b.String()
}

// ---- single-primary stores --------------------------------------------------

// ndCNPGCluster is the part of a CNPG Cluster the drain reads.
type ndCNPGCluster struct {
	Metadata struct {
		Namespace string `json:"namespace"`
		Name      string `json:"name"`
	} `json:"metadata"`
	Spec struct {
		Instances int `json:"instances"`
	} `json:"spec"`
	Status struct {
		ReadyInstances int    `json:"readyInstances"`
		CurrentPrimary string `json:"currentPrimary"`
		TargetPrimary  string `json:"targetPrimary"`
		Phase          string `json:"phase"`
	} `json:"status"`
}

func (c ndCNPGCluster) ref() string { return c.Metadata.Namespace + "/" + c.Metadata.Name }

// settled is a cluster with every instance ready and no switchover running.
func (c ndCNPGCluster) settled() bool {
	return c.Status.ReadyInstances >= c.Spec.Instances && c.Status.TargetPrimary == c.Status.CurrentPrimary
}

func ndParseCNPG(raw []byte) ([]ndCNPGCluster, error) {
	var l struct {
		Items []ndCNPGCluster `json:"items"`
	}
	if err := json.Unmarshal(raw, &l); err != nil {
		return nil, fmt.Errorf("parsing CNPG clusters: %w", err)
	}
	return l.Items, nil
}

// ndSwitchover is one CNPG primary to move off the node.
type ndSwitchover struct {
	Cluster string // ns/name
	From    string
	To      string
}

// ndPlanSwitchovers picks, for each CNPG cluster whose primary runs on
// target, a ready replica on another node. A cluster with no such replica
// is a refusal: draining would fail it over with no standby, or not at all.
// Call it when every cluster is settled; a cluster still switching is
// refused with a reason to wait.
func ndPlanSwitchovers(target string, clusters []ndCNPGCluster, pods []corev1.Pod) ([]ndSwitchover, []string) {
	byName := map[string]corev1.Pod{}
	for _, p := range pods {
		byName[ndPodName(p)] = p
	}
	var moves []ndSwitchover
	var refuse []string
	for _, c := range clusters {
		ns := c.Metadata.Namespace
		primary, ok := byName[ns+"/"+c.Status.CurrentPrimary]
		if !ok || primary.Spec.NodeName != target {
			continue
		}
		if !c.settled() {
			refuse = append(refuse, fmt.Sprintf("CNPG %s primary %s is on %s and the cluster is not settled (%d/%d ready, target %s, %q); wait for it",
				c.ref(), c.Status.CurrentPrimary, target, c.Status.ReadyInstances, c.Spec.Instances, c.Status.TargetPrimary, c.Status.Phase))
			continue
		}
		var cands []string
		for _, p := range pods {
			if p.Namespace != ns || p.Labels["cnpg.io/cluster"] != c.Metadata.Name || p.Name == c.Status.CurrentPrimary {
				continue
			}
			if p.Labels["cnpg.io/podRole"] != "" && p.Labels["cnpg.io/podRole"] != "instance" {
				continue
			}
			if p.Spec.NodeName == target || p.Spec.NodeName == "" || !ndPodReady(p) {
				continue
			}
			cands = append(cands, p.Name)
		}
		sort.Strings(cands)
		if len(cands) == 0 {
			refuse = append(refuse, fmt.Sprintf("CNPG %s primary %s is on %s and has no ready replica on another node to switch over to",
				c.ref(), c.Status.CurrentPrimary, target))
			continue
		}
		moves = append(moves, ndSwitchover{Cluster: c.ref(), From: c.Status.CurrentPrimary, To: cands[0]})
	}
	return moves, refuse
}

func ndPodReady(p corev1.Pod) bool {
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodReady {
			return c.Status == corev1.ConditionTrue
		}
	}
	return false
}

// ndPromotePatch is the status patch `kubectl cnpg promote` sends: the
// operator and the instance managers do the switchover once targetPrimary
// names another instance. The plugin is not installed here, and the patch
// is the documented hand-off (CNPG contribute/technical-architecture.md).
func ndPromotePatch(to, timestamp string) []byte {
	b, _ := json.Marshal(map[string]any{"status": map[string]string{
		"targetPrimary":          to,
		"targetPrimaryTimestamp": timestamp,
		"phase":                  "Switchover in progress",
		"phaseReason":            "Switching over to " + to,
	}})
	return b
}

// ndVaultActive is the active Vault pod and whether a ready standby runs on
// another node than target.
func ndVaultActive(target string, pods []corev1.Pod) (active string, onTarget, standbyElsewhere bool) {
	for _, p := range pods {
		if p.Labels["app.kubernetes.io/name"] != "vault" || p.Labels["component"] != "server" {
			continue
		}
		switch p.Labels["vault-active"] {
		case "true":
			active = p.Name
			onTarget = p.Spec.NodeName == target
		case "false":
			if p.Spec.NodeName != target && ndPodReady(p) && p.Labels["vault-sealed"] != "true" {
				standbyElsewhere = true
			}
		}
	}
	return active, onTarget, standbyElsewhere
}

// ndUnschedulable lists the Pending pods the scheduler has given up on, as
// "<ns>/<name>".
func ndUnschedulable(pods []corev1.Pod) []string {
	var out []string
	for _, p := range pods {
		if p.Status.Phase != corev1.PodPending || p.Spec.NodeName != "" {
			continue
		}
		for _, c := range p.Status.Conditions {
			if c.Type == corev1.PodScheduled && c.Status == corev1.ConditionFalse && c.Reason == corev1.PodReasonUnschedulable {
				out = append(out, ndPodName(p))
			}
		}
	}
	sort.Strings(out)
	return out
}
