package main

import (
	"context"
	"fmt"
	"slices"
	"sort"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
)

// `homelab restart` (spec 014-cold-start, ADR-0068; the groups and the
// operator from spec 007, ADR-0058): after a Cold start the apps come back
// in waves. The Cold-start controller in the cluster holds groups 2 and 3
// and releases them; GoKubeDownscaler keeps each workload's count on the
// workload and restores it. These verbs read the cluster and the
// controller's state, and `rehearse` writes only the controller's trigger
// ConfigMap.

const (
	rsGroupLabel = "restart-group"
	rsHoldKey    = "downscaler/force-downtime"
	rsRecordKey  = "downscaler/original-replicas"
	rsHoldPrefix = "until "
	rsPresence   = "infra:restart-waves"

	rsOperatorNamespace  = "kube-downscaler"
	rsOperatorDeployment = "go-kube-downscaler"

	// The Cold-start controller (spec 014). It writes rsStateConfigMap; the
	// CLI creates rsTriggerConfigMap and the controller deletes it.
	rsControllerNamespace  = "cold-start-controller"
	rsControllerDeployment = "cold-start-controller"
	rsStateConfigMap       = "cold-start-state"
	rsTriggerConfigMap     = "rehearsal"

	rsDefaultFor = 6 * time.Hour
	rsMinFor     = time.Minute
	rsMaxFor     = 24 * time.Hour
	rsPollEvery  = 10 * time.Second
)

// rsGroup is a namespace's restart group. rsNoGroup is a namespace whose
// label is missing or unknown.
type rsGroup int

const (
	rsNoGroup rsGroup = iota
	rsCritical
	rsUserFacing
	rsNiceToHave
)

var rsGroupValues = []string{"no group", "1-critical", "2-user-facing", "3-nice-to-have"}

func (g rsGroup) String() string {
	if g < rsNoGroup || int(g) >= len(rsGroupValues) {
		return rsGroupValues[rsNoGroup]
	}
	return rsGroupValues[g]
}

func rsParseGroup(v string) (rsGroup, bool) {
	for i := rsCritical; int(i) < len(rsGroupValues); i++ {
		if v == rsGroupValues[i] {
			return i, true
		}
	}
	return rsNoGroup, false
}

// rsImplicitNamespaces count as group 1 when they carry no label
// (group.implicit). Terraform creates none of them; nor any p-* namespace.
var rsImplicitNamespaces = []string{"kube-system", "kube-public", "kube-node-lease", "default"}

// rsCloudNamespace is a Cloud Project namespace. Cloud owns it, its
// admission policy refuses an edge Deployment at 0, and the operator
// excludes it, so it is never held.
func rsCloudNamespace(name string) bool { return strings.HasPrefix(name, "p-") }

type rsKind string

const (
	rsDeployment  rsKind = "Deployment"
	rsStatefulSet rsKind = "StatefulSet"
	rsCronJob     rsKind = "CronJob"
)

// rsWorkload is one Deployment, StatefulSet or CronJob.
type rsWorkload struct {
	Kind            rsKind
	Namespace, Name string
	Replicas        int32 // spec.replicas; 0 for a CronJob
	Current         int32 // status.replicas
	Ready           int32 // status.readyReplicas
	Suspended       bool  // a CronJob's spec.suspend
	Record          string
	HasRecord       bool // the operator holds it at 0 and keeps its count in Record
}

func (w rsWorkload) String() string { return fmt.Sprintf("%s %s/%s", w.Kind, w.Namespace, w.Name) }

// ready is the Ready test for a Deployment or StatefulSet: as many
// replicas Ready as it asks for, one at 0 included. A workload that still
// has a record is not Ready: the operator has not given its count back.
func (w rsWorkload) ready() bool { return !w.HasRecord && w.Ready >= w.Replicas }

// waited says whether it counts towards Ready: CronJobs have nothing to be Ready.
func (w rsWorkload) waited() bool { return w.Kind != rsCronJob }

type rsNamespace struct {
	Name     string
	Group    rsGroup
	Implicit bool   // group 1 by group.implicit: no label
	Problem  string // why check fails on it; "" when it has a group
	Held     bool   // carries rsHoldKey
	Hold     string // the rsHoldKey value
	// Workloads are its Deployments, StatefulSets and CronJobs.
	Workloads []rsWorkload
}

// refusal is why rehearse refuses it by name, or "": the controller holds
// only groups 2 and 3 (hold.targets).
func (n rsNamespace) refusal() string {
	switch {
	case rsCloudNamespace(n.Name):
		return fmt.Sprintf("namespace %s is a Cloud namespace: Cloud owns it, and it is never held", n.Name)
	case n.Group == rsCritical:
		return fmt.Sprintf("namespace %s is in group %s, which is never held", n.Name, rsCritical)
	case n.Problem != "":
		return fmt.Sprintf("namespace %s: %s", n.Name, n.Problem)
	}
	return ""
}

// rsState is the cluster as the restart verbs see it, namespaces by name.
type rsState struct {
	Namespaces []rsNamespace
	// Twins are the Deployments labelled island-twin=true, as "ns/name".
	// An open maintenance window runs each moved app as one.
	Twins []string
}

// windowProblem is the open maintenance window, or "". Each Twin is a
// Deployment in its app's namespace, so a Hold would scale it to 0 with
// the rest, and the controller refuses a Rehearsal (rehearsal.window).
func (s rsState) windowProblem() string {
	if len(s.Twins) == 0 {
		return ""
	}
	return fmt.Sprintf("a maintenance window is open: %s %s=true, %s first. The controller refuses a Rehearsal, and a Hold would scale a Twin to 0 like any Deployment",
		rsPlural(len(s.Twins), "Deployment carries", "Deployments carry"), mtTwinLabel, s.Twins[0])
}

func (s rsState) find(name string) (rsNamespace, bool) {
	i := sort.Search(len(s.Namespaces), func(i int) bool { return s.Namespaces[i].Name >= name })
	if i < len(s.Namespaces) && s.Namespaces[i].Name == name {
		return s.Namespaces[i], true
	}
	return rsNamespace{}, false
}

// rsClassify reads a namespace's group from its label (group.label,
// group.implicit).
func rsClassify(name string, labels map[string]string) (g rsGroup, implicit bool, problem string) {
	v, ok := labels[rsGroupLabel]
	switch {
	case ok:
		if g, ok := rsParseGroup(v); ok {
			return g, false, ""
		}
		return rsNoGroup, false, fmt.Sprintf("%s %q is not one of %s", rsGroupLabel, v, strings.Join(rsGroupValues[rsCritical:], ", "))
	case slices.Contains(rsImplicitNamespaces, name) || rsCloudNamespace(name):
		return rsCritical, true, ""
	}
	return rsNoGroup, false, "no " + rsGroupLabel + " label"
}

// rsRead reads the namespaces and their workloads with one list per kind.
func rsRead(ctx context.Context, kube mtKubeReader) (rsState, error) {
	var (
		nss  []corev1.Namespace
		deps []appsv1.Deployment
		stss []appsv1.StatefulSet
		cjs  []batchv1.CronJob
	)
	err := kubeParallel(ctx,
		func(ctx context.Context) (err error) {
			nss, err = mtListInto[corev1.Namespace](ctx, kube, "", "namespaces", "")
			return
		},
		func(ctx context.Context) (err error) {
			deps, err = mtListInto[appsv1.Deployment](ctx, kube, "", "deployments", "")
			return
		},
		func(ctx context.Context) (err error) {
			stss, err = mtListInto[appsv1.StatefulSet](ctx, kube, "", "statefulsets", "")
			return
		},
		func(ctx context.Context) (err error) {
			cjs, err = mtListInto[batchv1.CronJob](ctx, kube, "", "cronjobs", "")
			return
		},
	)
	if err != nil {
		return rsState{}, err
	}
	var st rsState
	byNS := map[string][]rsWorkload{}
	add := func(w rsWorkload, ann map[string]string) {
		w.Record, w.HasRecord = ann[rsRecordKey]
		byNS[w.Namespace] = append(byNS[w.Namespace], w)
	}
	for _, d := range deps {
		if d.Labels[mtTwinLabel] == "true" {
			st.Twins = append(st.Twins, d.Namespace+"/"+d.Name)
		}
		add(rsWorkload{Kind: rsDeployment, Namespace: d.Namespace, Name: d.Name, Replicas: mtSpecReplicas(d),
			Current: d.Status.Replicas, Ready: d.Status.ReadyReplicas}, d.Annotations)
	}
	for _, s := range stss {
		add(rsWorkload{Kind: rsStatefulSet, Namespace: s.Namespace, Name: s.Name, Replicas: rsStatefulSetReplicas(s),
			Current: s.Status.Replicas, Ready: s.Status.ReadyReplicas}, s.Annotations)
	}
	for _, c := range cjs {
		add(rsWorkload{Kind: rsCronJob, Namespace: c.Namespace, Name: c.Name,
			Suspended: c.Spec.Suspend != nil && *c.Spec.Suspend}, c.Annotations)
	}
	for _, n := range nss {
		g, implicit, problem := rsClassify(n.Name, n.Labels)
		hold, held := n.Annotations[rsHoldKey]
		st.Namespaces = append(st.Namespaces, rsNamespace{Name: n.Name, Group: g, Implicit: implicit, Problem: problem,
			Held: held, Hold: hold, Workloads: byNS[n.Name]})
	}
	sort.Slice(st.Namespaces, func(i, j int) bool { return st.Namespaces[i].Name < st.Namespaces[j].Name })
	return st, nil
}

func rsStatefulSetReplicas(s appsv1.StatefulSet) int32 {
	if s.Spec.Replicas == nil {
		return 1
	}
	return *s.Spec.Replicas
}

// rsParseHold reads the end time of a hold value, "until <RFC 3339>".
func rsParseHold(v string) (time.Time, bool) {
	rest, ok := strings.CutPrefix(strings.TrimSpace(v), "until")
	if !ok {
		return time.Time{}, false
	}
	t, err := time.Parse(time.RFC3339, strings.TrimSpace(rest))
	return t, err == nil
}

// rsHoldEnd describes a hold's end for people: the time and how far off.
func rsHoldEnd(v string, now time.Time) string {
	until, ok := rsParseHold(v)
	if !ok {
		return fmt.Sprintf("%q, which is not \"until <RFC 3339 time>\"", v)
	}
	at := rsHoldPrefix + until.UTC().Format(time.RFC3339)
	if until.After(now) {
		return fmt.Sprintf("%s (in %s)", at, rsShortDuration(until.Sub(now)))
	}
	return fmt.Sprintf("%s (ended %s ago; the operator restores it)", at, rsShortDuration(now.Sub(until)))
}

// rsShortDuration is 5h59m, 2m30s or 45s.
func rsShortDuration(d time.Duration) string {
	d = d.Truncate(time.Second)
	switch {
	case d >= time.Hour:
		return fmt.Sprintf("%dh%dm", int(d.Hours()), int(d.Minutes())%60)
	case d >= time.Minute:
		return fmt.Sprintf("%dm%ds", int(d.Minutes()), int(d.Seconds())%60)
	}
	return fmt.Sprintf("%ds", int(d.Seconds()))
}

// rsWrap joins items with ", " into lines of at most width columns, each
// starting with indent.
func rsWrap(items []string, indent string, width int) string {
	words := make([]string, len(items))
	for i, it := range items {
		words[i] = it
		if i < len(items)-1 {
			words[i] += ","
		}
	}
	return rsWrapWords(words, indent, width)
}

// rsWrapWords joins words with spaces into lines of at most width columns,
// each starting with indent. A word longer than a line gets one alone.
func rsWrapWords(words []string, indent string, width int) string {
	var b, line strings.Builder
	for _, w := range words {
		if line.Len() > 0 && len(indent)+line.Len()+1+len(w) > width {
			b.WriteString(indent + line.String() + "\n")
			line.Reset()
		}
		if line.Len() > 0 {
			line.WriteString(" ")
		}
		line.WriteString(w)
	}
	if line.Len() > 0 {
		b.WriteString(indent + line.String() + "\n")
	}
	return b.String()
}

// ---- the Deployment checks (check.operator, check.controller) ------------------------

type rsCheck struct {
	Name   string
	OK     bool
	Detail string
}

// rsReplicaCheck passes when at least one replica is wanted and all are
// Ready. A Deployment the checks need at 0 is down.
func rsReplicaCheck(name, where string, want, ready int32) rsCheck {
	return rsCheck{Name: name, OK: want > 0 && ready >= want, Detail: fmt.Sprintf("%s: %d/%d Ready", where, ready, want)}
}

func rsDeploymentCheck(ctx context.Context, kube mtKubeReader, name, ns, deploy string) rsCheck {
	where := fmt.Sprintf("deploy/%s in %s", deploy, ns)
	d, err := mtGetInto[appsv1.Deployment](ctx, kube, ns, "deployments", deploy)
	if err != nil {
		return rsMissing(name, where, err)
	}
	return rsReplicaCheck(name, where, mtSpecReplicas(d), d.Status.ReadyReplicas)
}

func rsMissing(name, where string, err error) rsCheck {
	if mtIsNotFound(err) {
		return rsCheck{Name: name, Detail: where + " does not exist"}
	}
	return rsCheck{Name: name, Detail: fmt.Sprintf("%s: %v", where, err)}
}

// rsOperatorCheck: GoKubeDownscaler keeps held workloads at 0 and restores them.
func rsOperatorCheck(ctx context.Context, kube mtKubeReader) rsCheck {
	return rsDeploymentCheck(ctx, kube, "operator", rsOperatorNamespace, rsOperatorDeployment)
}

// rsControllerCheck: the Cold-start controller detects, holds and releases.
func rsControllerCheck(ctx context.Context, kube mtKubeReader) rsCheck {
	return rsDeploymentCheck(ctx, kube, "controller", rsControllerNamespace, rsControllerDeployment)
}
