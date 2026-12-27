package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"slices"
	"sort"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
)

// `homelab restart` (spec 007-restart-waves, ADR-0058): after a Proxmox
// host restart the apps come back in waves. GoKubeDownscaler keeps the
// state. A namespace annotation holds its workloads at 0 until a time, and
// the operator records each workload's count on the workload. These verbs
// read the cluster, and hold and release write only that one namespace
// annotation.

const (
	rsGroupLabel  = "restart-group"
	rsHoldKey     = "downscaler/force-downtime"
	rsRecordKey   = "downscaler/original-replicas"
	rsHoldPrefix  = "until "
	rsPresence    = "infra:restart-waves"
	rsLastRelease = "uptime-kuma" // released alone, after group 3 (release.order)
	// First in its group: claude-agent and ha-fleet-ops clone from Forgejo
	// when they start (release.order).
	rsFirstRelease = "forgejo"
	rsBatchMax     = 40
	rsNodeUser     = "wizard"

	rsOperatorNamespace  = "kube-downscaler"
	rsOperatorDeployment = "go-kube-downscaler"

	rsDefaultFor   = 6 * time.Hour
	rsMinFor       = time.Minute
	rsMaxFor       = 24 * time.Hour
	rsHoldTimeout  = 5 * time.Minute
	rsGateTimeout  = 30 * time.Minute
	rsBatchTimeout = 5 * time.Minute
	rsPollEvery    = 10 * time.Second
	rsReportEvery  = time.Minute
	// rsRetryFor is how long release tries a failed write or read again
	// before it goes on: an API server slowed by etcd answers some calls
	// with a timeout (docs/agents/known-issues.md).
	rsRetryFor = 2 * time.Minute
	// rsTrimMaxAge is how many seconds a trim may run before release kills it.
	rsTrimMaxAge = 60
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

// rsLegacyGroupValues are the four-group values from before 2026-12-27
// (group.legacy-values). They read as the group each became until every
// namespace carries a new value; then this map goes.
var rsLegacyGroupValues = map[string]rsGroup{
	"2-must-have":    rsUserFacing,
	"3-user-facing":  rsUserFacing,
	"4-nice-to-have": rsNiceToHave,
}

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
	if g, ok := rsLegacyGroupValues[v]; ok {
		return g, true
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

// stopped is the hold.wait test: a Deployment or StatefulSet asks for 0
// replicas and has none left, a CronJob is suspended.
func (w rsWorkload) stopped() bool {
	if w.Kind == rsCronJob {
		return w.Suspended
	}
	return w.Replicas == 0 && w.Current == 0
}

// ready is the release.wait test for a Deployment or StatefulSet: as many
// replicas Ready as it asks for, one at 0 included. A workload that still
// has a record is not Ready: the operator has not given its count back.
func (w rsWorkload) ready() bool { return !w.HasRecord && w.Ready >= w.Replicas }

// waited says whether release waits for it: CronJobs have nothing to be Ready.
func (w rsWorkload) waited() bool { return w.Kind != rsCronJob }

func (w rsWorkload) readiness() string {
	if w.HasRecord {
		return "the operator still holds it at 0 (record " + w.Record + ")"
	}
	return fmt.Sprintf("%d/%d Ready", w.Ready, w.Replicas)
}

func (w rsWorkload) stopState() string {
	if w.Kind == rsCronJob {
		return "not suspended"
	}
	return fmt.Sprintf("%d replicas wanted, %d left", w.Replicas, w.Current)
}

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

// holdable says whether a full hold annotates it (hold.annotate).
func (n rsNamespace) holdable() bool { return n.Group >= rsUserFacing && !rsCloudNamespace(n.Name) }

// refusal is why hold and release refuse it by name (cli.namespace), or "".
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

// windowProblem is why hold refuses while a maintenance window is open,
// or "". Each Twin is a Deployment in its app's namespace, so the operator
// would scale it to 0 with the rest.
func (s rsState) windowProblem() string {
	if len(s.Twins) == 0 {
		return ""
	}
	return fmt.Sprintf("a maintenance window is open: %s %s=true, %s first. A hold would scale a Twin to 0 like any Deployment",
		rsPlural(len(s.Twins), "Deployment carries", "Deployments carry"), mtTwinLabel, s.Twins[0])
}

func (s rsState) find(name string) (rsNamespace, bool) {
	i := sort.Search(len(s.Namespaces), func(i int) bool { return s.Namespaces[i].Name >= name })
	if i < len(s.Namespaces) && s.Namespaces[i].Name == name {
		return s.Namespaces[i], true
	}
	return rsNamespace{}, false
}

// workloads returns the workloads of the named namespaces.
func (s rsState) workloads(names map[string]bool) []rsWorkload {
	var out []rsWorkload
	for _, n := range s.Namespaces {
		if names[n.Name] {
			out = append(out, n.Workloads...)
		}
	}
	return out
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
	nss, err := mtListInto[corev1.Namespace](ctx, kube, "", "namespaces", "")
	if err != nil {
		return rsState{}, err
	}
	deps, err := mtListInto[appsv1.Deployment](ctx, kube, "", "deployments", "")
	if err != nil {
		return rsState{}, err
	}
	stss, err := mtListInto[appsv1.StatefulSet](ctx, kube, "", "statefulsets", "")
	if err != nil {
		return rsState{}, err
	}
	cjs, err := mtListInto[batchv1.CronJob](ctx, kube, "", "cronjobs", "")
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

func rsSeconds(d time.Duration) int { return int(d.Round(time.Second).Seconds()) }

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

// ---- the group 1 checks (release.gate, check.operator) ------------------------------

type rsCheck struct {
	Name   string
	OK     bool
	Detail string
}

type rsCNPGCluster struct {
	Status struct {
		Phase          string `json:"phase"`
		CurrentPrimary string `json:"currentPrimary"`
	} `json:"status"`
}

const rsCNPGHealthy = "Cluster in healthy state"

// rsReplicaCheck passes when at least one replica is wanted and all are
// Ready. A gate target at 0 is down, unlike a released workload at 0.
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

func rsStatefulSetCheck(ctx context.Context, kube mtKubeReader, name, ns, sts string) rsCheck {
	where := fmt.Sprintf("sts/%s in %s", sts, ns)
	s, err := mtGetInto[appsv1.StatefulSet](ctx, kube, ns, "statefulsets", sts)
	if err != nil {
		return rsMissing(name, where, err)
	}
	return rsReplicaCheck(name, where, rsStatefulSetReplicas(s), s.Status.ReadyReplicas)
}

func rsMissing(name, where string, err error) rsCheck {
	if mtIsNotFound(err) {
		return rsCheck{Name: name, Detail: where + " does not exist"}
	}
	return rsCheck{Name: name, Detail: fmt.Sprintf("%s: %v", where, err)}
}

func rsPodReady(p corev1.Pod) bool {
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodReady {
			return c.Status == corev1.ConditionTrue
		}
	}
	return false
}

func rsOperatorCheck(ctx context.Context, kube mtKubeReader) rsCheck {
	return rsDeploymentCheck(ctx, kube, "operator", rsOperatorNamespace, rsOperatorDeployment)
}

func rsVaultCheck(ctx context.Context, kube mtKubeReader) rsCheck {
	c := rsCheck{Name: "vault"}
	pods, err := mtListInto[corev1.Pod](ctx, kube, "vault", "pods", "vault-active=true")
	if err != nil {
		c.Detail = err.Error()
		return c
	}
	for _, p := range pods {
		if rsPodReady(p) {
			c.OK, c.Detail = true, fmt.Sprintf("pod %s is active and Ready", p.Name)
			return c
		}
	}
	c.Detail = "no Ready pod with label vault-active=true in vault"
	return c
}

func rsPostgresCheck(ctx context.Context, kube mtKubeReader) rsCheck {
	const where = "cluster dbaas/pg-cluster-v18"
	c := rsCheck{Name: "postgres"}
	cl, err := mtGetInto[rsCNPGCluster](ctx, kube, "dbaas", "clusters.postgresql.cnpg.io", "pg-cluster-v18")
	if err != nil {
		return rsMissing(c.Name, where, err)
	}
	if cl.Status.Phase != rsCNPGHealthy {
		c.Detail = fmt.Sprintf("%s is in phase %q", where, cl.Status.Phase)
		return c
	}
	primary := cl.Status.CurrentPrimary
	p, err := mtGetInto[corev1.Pod](ctx, kube, "dbaas", "pods", primary)
	switch {
	case err != nil:
		return rsMissing(c.Name, fmt.Sprintf("%s primary pod %s", where, primary), err)
	case !rsPodReady(p):
		c.Detail = fmt.Sprintf("%s is healthy, but its primary pod %s is not Ready", where, primary)
		return c
	}
	c.OK, c.Detail = true, fmt.Sprintf("%s is healthy and its primary pod %s is Ready", where, primary)
	return c
}

// rsGate runs the group 1 checks of release.gate, in plan.md's order.
func rsGate(ctx context.Context, kube mtKubeReader) []rsCheck {
	return []rsCheck{
		rsOperatorCheck(ctx, kube),
		rsVaultCheck(ctx, kube),
		rsPostgresCheck(ctx, kube),
		rsStatefulSetCheck(ctx, kube, "mysql", "dbaas", "mysql-v26"),
		rsDeploymentCheck(ctx, kube, "technitium", "technitium", "technitium"),
		rsDeploymentCheck(ctx, kube, "traefik", "traefik", "traefik"),
		rsDeploymentCheck(ctx, kube, "authentik", "authentik", "goauthentik-server"),
	}
}

func rsFailing(checks []rsCheck) []rsCheck {
	var out []rsCheck
	for _, c := range checks {
		if !c.OK {
			out = append(out, c)
		}
	}
	return out
}

func rsCheckNames(checks []rsCheck) string {
	var names []string
	for _, c := range checks {
		names = append(names, c.Name)
	}
	return strings.Join(names, ", ")
}

func rsPrintChecks(w io.Writer, indent string, checks []rsCheck) {
	for _, c := range checks {
		mark := "FAIL"
		if c.OK {
			mark = "ok"
		}
		fmt.Fprintf(w, "%s%-6s%s: %s\n", indent, mark, c.Name, c.Detail)
	}
}

// ---- nodes ------------------------------------------------------------------

type rsNodeAddr struct{ Name, IP string }

// rsNodes lists each node with its InternalIP, IPv4 first: the nodes
// report an IPv6 InternalIP too, and ssh takes either.
func rsNodes(ctx context.Context, kube mtKubeReader) ([]rsNodeAddr, error) {
	nodes, err := mtListInto[corev1.Node](ctx, kube, "", "nodes", "")
	if err != nil {
		return nil, err
	}
	var out []rsNodeAddr
	for _, n := range nodes {
		a := rsNodeAddr{Name: n.Name}
		for _, addr := range n.Status.Addresses {
			if addr.Type != corev1.NodeInternalIP {
				continue
			}
			if ip := net.ParseIP(addr.Address); ip != nil && ip.To4() != nil {
				a.IP = addr.Address
				break
			}
			if a.IP == "" {
				a.IP = addr.Address
			}
		}
		out = append(out, a)
	}
	return out, nil
}
