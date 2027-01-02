package main

import (
	"encoding/json"
	"fmt"
	"sort"
	"strings"

	corev1 "k8s.io/api/core/v1"
	policyv1 "k8s.io/api/policy/v1"
	schedulingv1 "k8s.io/api/scheduling/v1"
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
	// Groups maps a namespace to its restart-group label (ADR-0066).
	Groups map[string]string
	// Hubs holds each namespace annotated cold-start.viktorbarzin.me/hub=true
	// by the Cold-start controller (ADR-0068).
	Hubs map[string]bool
	// TemplateClass maps "<Kind>/<ns>/<name>" of a ReplicaSet, StatefulSet
	// or Job to the priorityClassName its pod template names ("" for none).
	TemplateClass map[string]string
	// Classes are the cluster's PriorityClasses by name.
	Classes map[string]ndClass
}

// ndClass is a PriorityClass's value and whether it may preempt.
type ndClass struct {
	Value int32
	Never bool
}

// ndKyvernoSkips are the namespaces the inject-priority-class-from-restart-group
// policy leaves alone (stacks/kyverno).
var ndKyvernoSkips = []string{"kube-system", "metallb-system", "kyverno", "calico-system", "calico-apiserver"}

// ndKyvernoClass is the class the policy gives a new pod with no class:
// guest for p-*, ci for woodpecker, critical-hub for a critical namespace
// with the hub annotation, else by restart group, with a -gpu twin for a GPU
// pod of the three groups.
func ndKyvernoClass(groups map[string]string, hubs map[string]bool, p corev1.Pod) string {
	ns := p.Namespace
	base := "critical"
	switch g := groups[ns]; {
	case strings.HasPrefix(ns, "p-"):
		base = "guest"
	case ns == "woodpecker":
		base = "ci"
	case g == "2-user-facing":
		base = "user-facing"
	case g == "3-nice-to-have":
		base = "nice-to-have"
	}
	if base == "guest" || base == "ci" {
		return base
	}
	if base == "critical" && hubs[ns] {
		return "critical-hub"
	}
	for _, c := range p.Spec.Containers {
		_, req := c.Resources.Requests["nvidia.com/gpu"]
		_, lim := c.Resources.Limits["nvidia.com/gpu"]
		if req || lim {
			return base + "-gpu"
		}
	}
	return base
}

// ndOwnerKey is "<Kind>/<ns>/<name>" of the pod's controller.
func ndOwnerKey(p corev1.Pod) string {
	for _, o := range p.OwnerReferences {
		if o.Controller != nil && *o.Controller {
			return o.Kind + "/" + p.Namespace + "/" + o.Name
		}
	}
	return ""
}

// ndRecreatedPriority is the priority and preemption right of the pod its
// controller creates after the eviction: the class its template names, or
// the one Kyverno fills from the restart group when it names none. A pod
// whose template or class is unknown keeps what it runs with now: until
// every pod is recycled, many still run at a pre-ADR-0066 class.
func ndRecreatedPriority(in ndInput, p corev1.Pod) (int32, bool) {
	cur, curPreempt := ndPriority(p), ndCanPreempt(p)
	tc, ok := in.TemplateClass[ndOwnerKey(p)]
	if !ok {
		return cur, curPreempt
	}
	if tc == "" {
		if ndContains(ndKyvernoSkips, p.Namespace) {
			return 0, true
		}
		tc = ndKyvernoClass(in.Groups, in.Hubs, p)
	}
	c, ok := in.Classes[tc]
	if !ok {
		return cur, curPreempt
	}
	return c.Value, !c.Never
}

// ndParseTemplates adds to out each pod template of a List, keyed
// "<Kind>/<ns>/<name>", to the class it names. An item's own kind wins,
// as in `kubectl -o json`; a raw API list leaves it out, so kind names it.
func ndParseTemplates(kind string, raw []byte, out map[string]string) error {
	var l struct {
		Items []struct {
			Kind     string `json:"kind"`
			Metadata struct {
				Namespace string `json:"namespace"`
				Name      string `json:"name"`
			} `json:"metadata"`
			Spec struct {
				Template struct {
					Spec struct {
						PriorityClassName string `json:"priorityClassName"`
					} `json:"spec"`
				} `json:"template"`
			} `json:"spec"`
		} `json:"items"`
	}
	if err := json.Unmarshal(raw, &l); err != nil {
		return fmt.Errorf("parsing pod templates: %w", err)
	}
	for _, it := range l.Items {
		k := it.Kind
		if k == "" {
			k = kind
		}
		out[k+"/"+it.Metadata.Namespace+"/"+it.Metadata.Name] = it.Spec.Template.Spec.PriorityClassName
	}
	return nil
}

// ndClasses indexes the PriorityClasses by name.
func ndClasses(pcs []schedulingv1.PriorityClass) map[string]ndClass {
	out := map[string]ndClass{}
	for _, c := range pcs {
		out[c.Name] = ndClass{Value: c.Value, Never: c.PreemptionPolicy != nil && *c.PreemptionPolicy == corev1.PreemptNever}
	}
	return out
}

// ndNamespaceGroups reads each namespace's restart-group label.
func ndNamespaceGroups(nss []corev1.Namespace) map[string]string {
	out := map[string]string{}
	for _, ns := range nss {
		if g := ns.Labels[rsGroupLabel]; g != "" {
			out[ns.Name] = g
		}
	}
	return out
}

// ndHubAnnotation marks a critical namespace that 20 or more namespaces
// depend on; Kyverno gives its new pods critical-hub (ADR-0068).
const ndHubAnnotation = "cold-start.viktorbarzin.me/hub"

// ndNamespaceHubs reads which namespaces carry the hub annotation.
func ndNamespaceHubs(nss []corev1.Namespace) map[string]bool {
	out := map[string]bool{}
	for _, ns := range nss {
		if ns.Annotations[ndHubAnnotation] == "true" {
			out[ns.Name] = true
		}
	}
	return out
}

// ndGroup is the restart group of a namespace. The namespaces the restart
// verbs count as group 1 without a label (kube-system and the like) are
// 1-critical; Cloud's p-* namespaces run at the guest class (ADR-0066).
func ndGroup(groups map[string]string, ns string) string {
	if g := groups[ns]; g != "" {
		return g
	}
	if ndContains(rsImplicitNamespaces, ns) {
		return "1-critical"
	}
	if rsCloudNamespace(ns) {
		return "guest"
	}
	return "no group"
}

// ndMustLand reports whether a pod of this group going Pending refuses the
// drain: the two groups ADR-0066 promises room for. A namespace with no
// group counts too, as the restart verbs refuse it.
func ndMustLand(group string) bool {
	return group == "1-critical" || group == "2-user-facing" || group == "no group"
}

func ndPriority(p corev1.Pod) int32 {
	if p.Spec.Priority != nil {
		return *p.Spec.Priority
	}
	return 0
}

func ndCanPreempt(p corev1.Pod) bool {
	return p.Spec.PreemptionPolicy == nil || *p.Spec.PreemptionPolicy != corev1.PreemptNever
}

// ndMove is one pod the drain displaces and where the check placed it.
type ndMove struct {
	Pod   string
	Group string
	Req   ndRes
	Node  string // "" when it fits nowhere
	Why   string // why it fits nowhere
	// Preempts are the pods the scheduler would evict on Node to make room.
	Preempts []string
	// From is the node of a preempted pod; "" for a pod the drain evicts.
	From string
}

// ndDrainPlan is the answer: where every evicted pod goes, which pods go
// Pending (evicted ones and the ones they preempt), and what else stops the
// drain.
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

// ndSimPod is a pod in the simulation.
type ndSimPod struct {
	pod  corev1.Pod
	name string
	req  ndRes
	prio int32
	// preempt is whether the pod, once re-created, may preempt others.
	preempt bool
	from    string
}

// recreated is the pod as its controller re-creates it after an eviction.
func (sp ndSimPod) recreated(in ndInput) ndSimPod {
	sp.prio, sp.preempt = ndRecreatedPriority(in, sp.pod)
	return sp
}

// ndPlanDrain simulates the scheduler for the pods a drain of target evicts.
// Like the scheduler's queue it places the highest priority first, then the
// largest memory request. A pod goes to the eligible node with the most
// free memory; when none has room and its preemptionPolicy allows it, it
// preempts strictly lower-priority pods the way the scheduler does: on each
// node remove every lower-priority pod, put back as many as fit, highest
// priority first, and pick the node whose victims have the lowest top
// priority, then the fewest victims. Victims join the queue and may preempt
// in turn. Eligibility checks taints, node selector, required node
// affinity, per-node anti-affinity, local volume pins and CPU, memory and
// pod count. PDBs are ignored in preemption, as the scheduler only prefers
// to respect them.
func ndPlanDrain(target string, in ndInput) ndDrainPlan {
	plan := ndDrainPlan{Node: target}
	onNode := map[string][]ndSimPod{}
	var targetPods []corev1.Pod
	for _, p := range in.Pods {
		if !ndPodActive(p) {
			continue
		}
		if p.Spec.NodeName == target {
			targetPods = append(targetPods, p)
			continue
		}
		onNode[p.Spec.NodeName] = append(onNode[p.Spec.NodeName], ndSimPod{pod: p, name: ndPodName(p), req: ndPodRequests(p), prio: ndPriority(p)})
	}
	var candidates []corev1.Node
	alloc := map[string]ndRes{}
	for _, n := range in.Nodes {
		if n.Name == target || n.Spec.Unschedulable || !ndNodeReady(n) {
			continue
		}
		candidates = append(candidates, n)
		alloc[n.Name] = ndAllocatable(n)
	}
	free := func(node string, skip map[string]bool) ndRes {
		r := alloc[node]
		for _, sp := range onNode[node] {
			if !skip[sp.name] {
				r = r.sub(sp.req)
			}
		}
		return r
	}

	var queue []ndSimPod
	for _, p := range targetPods {
		if ndStays(p) {
			continue
		}
		if ndOwnerKind(p) == "" {
			plan.Bare = append(plan.Bare, ndPodName(p))
			continue
		}
		queue = append(queue, ndSimPod{pod: p, name: ndPodName(p), req: ndPodRequests(p)}.recreated(in))
	}

	for len(queue) > 0 {
		sort.SliceStable(queue, func(i, j int) bool {
			if queue[i].prio != queue[j].prio {
				return queue[i].prio > queue[j].prio
			}
			if queue[i].req.Mem != queue[j].req.Mem {
				return queue[i].req.Mem > queue[j].req.Mem
			}
			return queue[i].name < queue[j].name
		})
		sp := queue[0]
		queue = queue[1:]
		p := sp.pod
		m := ndMove{Pod: sp.name, Group: ndGroup(in.Groups, p.Namespace), Req: sp.req, From: sp.from}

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
		var eligible []string
		for _, n := range candidates {
			pods := make([]corev1.Pod, 0, len(onNode[n.Name]))
			for _, o := range onNode[n.Name] {
				pods = append(pods, o.pod)
			}
			why := ""
			switch {
			case pin != "" && n.Name != pin:
				why = "volume pinned elsewhere"
			case !ndNodeTolerated(p, n):
				why = "untolerated taint"
			case !ndNodeAllowed(p, n):
				why = "node selector or affinity"
			case ndAntiAffinityBlocks(p, pods):
				why = "pod anti-affinity"
			}
			if why != "" {
				reasons[why]++
				continue
			}
			eligible = append(eligible, n.Name)
			f := free(n.Name, nil)
			if !sp.req.fits(f) {
				reasons[ndShortOf(sp.req, f)]++
				continue
			}
			if best == "" || f.Mem > free(best, nil).Mem {
				best = n.Name
			}
		}

		var victims []ndSimPod
		if best == "" && sp.preempt {
			best, victims = ndPickPreemption(sp, eligible, onNode, free)
		}
		if best == "" {
			m.Why = ndReasonText(reasons, len(candidates))
			if !sp.preempt {
				m.Why += "; preemptionPolicy Never"
			}
			plan.Pending = append(plan.Pending, m)
			continue
		}
		if len(victims) > 0 {
			gone := map[string]bool{}
			for _, v := range victims {
				gone[v.name] = true
				m.Preempts = append(m.Preempts, v.name)
				v = v.recreated(in)
				v.from = best
				queue = append(queue, v)
			}
			var keep []ndSimPod
			for _, o := range onNode[best] {
				if !gone[o.name] {
					keep = append(keep, o)
				}
			}
			onNode[best] = keep
		}
		m.Node = best
		sp.from = ""
		onNode[best] = append(onNode[best], sp)
		plan.Moves = append(plan.Moves, m)
	}
	plan.Blocked = ndBlockedByPDB(target, targetPods, in.PDBs)
	return plan
}

// ndPickPreemption finds the node where sp fits by evicting strictly
// lower-priority pods, with the scheduler's victim choice, and returns it
// with the victims; "" when no node works.
func ndPickPreemption(sp ndSimPod, eligible []string, onNode map[string][]ndSimPod, free func(string, map[string]bool) ndRes) (string, []ndSimPod) {
	best := ""
	var bestVictims []ndSimPod
	var bestTop int32
	for _, node := range eligible {
		var lower []ndSimPod
		skip := map[string]bool{}
		for _, o := range onNode[node] {
			if o.prio < sp.prio && !ndStays(o.pod) {
				lower = append(lower, o)
				skip[o.name] = true
			}
		}
		if len(lower) == 0 || !sp.req.fits(free(node, skip)) {
			continue
		}
		// Reprieve: put back the highest-priority victims that still leave room.
		sort.SliceStable(lower, func(i, j int) bool {
			if lower[i].prio != lower[j].prio {
				return lower[i].prio > lower[j].prio
			}
			return lower[i].name < lower[j].name
		})
		var victims []ndSimPod
		for _, o := range lower {
			delete(skip, o.name)
			if !sp.req.fits(free(node, skip)) {
				skip[o.name] = true
				victims = append(victims, o)
			}
		}
		var top int32
		for _, v := range victims {
			if v.prio > top {
				top = v.prio
			}
		}
		if best == "" || top < bestTop || (top == bestTop && len(victims) < len(bestVictims)) {
			best, bestVictims, bestTop = node, victims, top
		}
	}
	return best, bestVictims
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

func ndPendingLine(m ndMove) string {
	s := fmt.Sprintf("  %s [%s] (%d MiB, %dm CPU): %s", m.Pod, m.Group, ndMiB(m.Req.Mem), m.Req.CPU, m.Why)
	if m.From != "" {
		s += fmt.Sprintf(" (preempted on %s)", m.From)
	}
	return s + "\n"
}

// refusal is why the plan refuses a drain, "" when it does not: a pod of a
// group that must land has nowhere to go (unless acceptPending, a planned
// outage such as rebuilding the only GPU node), a PDB would make kubectl
// drain loop, or, without force, a bare pod would be deleted for good.
func (p ndDrainPlan) refusal(force, acceptPending bool) string {
	var b strings.Builder
	var must []ndMove
	for _, m := range p.Pending {
		if ndMustLand(m.Group) {
			must = append(must, m)
		}
	}
	if len(must) > 0 && !acceptPending {
		fmt.Fprintf(&b, "%d critical or user-facing pod(s) would go Pending, even preempting lower-priority pods (pass --accept-pending for a planned outage):\n", len(must))
		for _, m := range must {
			b.WriteString(ndPendingLine(m))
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

// summary is the plan's report for a drain that goes ahead, naming every
// pod that goes Pending.
func (p ndDrainPlan) summary() string {
	var b strings.Builder
	var mem int64
	to := map[string]int{}
	preempts := 0
	for _, m := range p.Moves {
		if m.From == "" {
			mem += m.Req.Mem
		}
		to[m.Node]++
		preempts += len(m.Preempts)
	}
	var dest []string
	for n, c := range to {
		dest = append(dest, fmt.Sprintf("%s %d", n, c))
	}
	sort.Strings(dest)
	fmt.Fprintf(&b, "%d pod(s) land elsewhere (%d MiB of %s's requests): %s; %d preemption(s)", len(p.Moves), ndMiB(mem), p.Node, strings.Join(dest, ", "), preempts)
	if len(p.Bare) > 0 {
		fmt.Fprintf(&b, "; %d bare pod(s) are deleted (--force)", len(p.Bare))
	}
	if len(p.Pending) > 0 {
		fmt.Fprintf(&b, "\n%d pod(s) will go Pending until room frees up:\n", len(p.Pending))
		for _, m := range p.Pending {
			b.WriteString(ndPendingLine(m))
		}
	}
	return strings.TrimRight(b.String(), "\n")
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
