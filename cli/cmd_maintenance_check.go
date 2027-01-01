package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"sort"
	"strings"
	"text/tabwriter"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
)

// `homelab maintenance check` (spec 005 check.read-only, check.reports-set):
// compute the moved set from the live cluster, build each Twin without
// creating it and list what would block a window. It changes nothing: it
// uses only reads from kubectl, Vault, Workers KV, Home Assistant,
// Prometheus, Garage and public DNS.

const mtCheckUsage = `usage: homelab maintenance check

Reads maintenance-apps.yaml and the live cluster and works out which
Deployments move: every one outside the excluded namespaces that passes the
move rules. It prints each Moved app with its restart group and memory, each
Twin Deployment with inline env values masked, its data copies and Secret
copies (names and keys only), and each Deployment or namespace that stays, with the reason. Then
it lists what blocks a window. It changes nothing and exits non-zero when
anything blocks a window.
`

const (
	mtWindowScope = "window"
	// mtPrecisionMemory is the Precision's RAM, for the report header.
	mtPrecisionMemory = "48 GB"
)

type mtCheckEnv struct {
	list    mtList
	kube    mtKubeReader
	marker  mtMarker
	ha      mtHA
	resolve mtResolver
	sizes   mtDBSizes
}

type mtCheckBucket struct {
	Name   string
	Size   int64
	Secret string
}

type mtCheckApp struct {
	Twin    mtTwin
	Buckets []mtCheckBucket
	Info    []string
}

// mtCheckReport is what check found. Blockers are window-scope only: a
// Deployment that cannot move stays, with its reason in Set.Stays.
type mtCheckReport struct {
	Set      mtMovedSet
	Apps     []mtCheckApp
	Info     []string
	Blockers []mtBlocker
	// ProtectedHosts are the public hosts of the Protected apps (restart
	// group 1-critical or 2-user-facing), sorted: a Drill batch probes them
	// throughout (drill.pass).
	ProtectedHosts []string
}

// maintenanceHelp is the parent verb. Without it, `homelab maintenance` and
// `homelab maintenance --help` printed `unknown command: "maintenance"`,
// which reads as the verb not existing (the same mistake as bare `homelab tf`).
func maintenanceHelp(args []string) error { return mtHelp(os.Stdout, args) }

func mtHelp(w io.Writer, args []string) error {
	fmt.Fprintln(w, "homelab maintenance: run the Moved apps on the Precision while the Sofia R730 is off.")
	fmt.Fprintln(w)
	for _, c := range maintenanceCommands() {
		if len(c.Path) < 2 {
			continue
		}
		fmt.Fprintf(w, "  homelab %-18s %s\n", c.name(), c.Summary)
	}
	fmt.Fprintln(w)
	fmt.Fprintln(w, "The list is maintenance-apps.yaml. Steps: docs/runbooks/maintenance-window.md.")
	if len(args) == 0 {
		return nil
	}
	switch args[0] {
	case "-h", "--help", "help":
		return nil
	}
	return fmt.Errorf("maintenance: unknown verb %q", args[0])
}

func mtParseCheckArgs(args []string) (help bool, err error) {
	for _, a := range args {
		switch a {
		case "-h", "--help":
			help = true
		default:
			return false, fmt.Errorf("maintenance check: unknown argument %q (it takes no flags)", a)
		}
	}
	return help, nil
}

func maintenanceCheckMain(args []string) error {
	help, err := mtParseCheckArgs(args)
	if err != nil {
		return err
	}
	if help {
		fmt.Print(mtCheckUsage)
		return nil
	}
	cwd, err := os.Getwd()
	if err != nil {
		return err
	}
	home, _ := os.UserHomeDir()
	list, _, err := mtReadList(cwd, home)
	if err != nil {
		return err
	}
	ensureVaultAddr() // the caller's own token, like `homelab vault kv`; the scoped token cannot read secret/maintenance
	env := mtCheckEnv{
		list:    list,
		kube:    newMtKubectl(),
		marker:  newMtMarker(list.Marker),
		ha:      newMtHA(list.Precision),
		resolve: newMtResolver(list.Precision.Resolvers),
		sizes:   newMtDBSizes(),
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Minute)
	defer cancel()
	rep, err := mtCheck(ctx, env)
	if err != nil {
		return err
	}
	if err := mtRenderCheck(os.Stdout, rep); err != nil {
		return err
	}
	if n := len(rep.Blockers); n > 0 {
		return fmt.Errorf("maintenance check: %d blocker(s); start would refuse", n)
	}
	return nil
}

// mtCheck reads the cluster once, asks Prometheus once for database sizes,
// computes the moved set and builds each Twin. It reads only.
func mtCheck(ctx context.Context, env mtCheckEnv) (mtCheckReport, error) {
	var rep mtCheckReport
	block := func(reason string) {
		rep.Blockers = append(rep.Blockers, mtBlocker{App: mtWindowScope, Reason: reason})
	}
	p := env.list.Precision

	// The marker stores.
	st, err := env.marker.Read(ctx)
	switch {
	case err != nil:
		block(err.Error())
	case st.VaultActive || st.KVActive:
		rep.Info = append(rep.Info, fmt.Sprintf("a window is open (Vault marker %t, Workers KV marker %t); run end or abort to close it", st.VaultActive, st.KVActive))
	}

	// The plug.
	if p.PlugEntity == "" {
		block("precision.plug_entity is empty: no HA London plug is chosen, so start cannot wake the Precision")
	} else if _, err := env.ha.State(ctx, p.PlugEntity); errors.Is(err, errMtNotFound) {
		block(fmt.Sprintf("plug %s does not exist in HA %s", p.PlugEntity, p.HAInstance))
	} else if err != nil {
		block(fmt.Sprintf("plug %s: HA unreadable: %v", p.PlugEntity, err))
	}

	// The cluster, once.
	snap, err := mtReadSnapshot(ctx, env.kube, p.Node)
	if err != nil {
		return rep, fmt.Errorf("read the cluster: %w", err)
	}

	// The Precision node.
	switch {
	case snap.Node == nil:
		block(fmt.Sprintf("node %s is not in the cluster", p.Node))
	case !mtNodeReady(*snap.Node):
		// The Precision is off between windows; start wakes it.
		rep.Info = append(rep.Info, fmt.Sprintf("node %s is not Ready; start wakes it", p.Node))
	}

	// What the infra stacks add.
	if _, err := env.kube.Get(ctx, "", "namespaces", mtIslandNamespace); errors.Is(err, errMtNotFound) {
		block("namespace " + mtIslandNamespace + " does not exist (stacks/opportunistic-nodes creates it)")
	} else if err != nil {
		block(fmt.Sprintf("namespace %s: %v", mtIslandNamespace, err))
	}

	// The tunnels.
	for _, name := range sortedKeys(env.list.Tunnels) {
		tn := env.list.Tunnels[name]
		if _, ok := snap.deployment(tn.Namespace, tn.Deployment); !ok {
			block(fmt.Sprintf("tunnel %s: Deployment %s/%s does not exist", name, tn.Namespace, tn.Deployment))
		}
		s, ok := snap.secrets[tn.Namespace+"/"+tn.Secret]
		switch {
		case !ok:
			block(fmt.Sprintf("tunnel %s: Secret %s/%s does not exist", name, tn.Namespace, tn.Secret))
		case len(s.Data[tn.Key]) == 0:
			block(fmt.Sprintf("tunnel %s: Secret %s/%s has no key %s", name, tn.Namespace, tn.Secret, tn.Key))
		}
	}

	// Database sizes: one Prometheus query.
	var sizes map[string]int64
	if env.sizes == nil {
		block("no database size source; check cannot apply the 1 GiB database rule")
	} else if sizes, err = env.sizes(ctx); err != nil {
		sizes = nil
		block(fmt.Sprintf("database sizes: %v", err))
	}

	// The moved set, then each Twin for the details.
	w, err := mtWalkSet(ctx, mtSetEnv{list: env.list, snap: snap, sizes: sizes, kube: env.kube, resolve: env.resolve})
	if err != nil {
		return rep, err
	}
	rep.Set = w.Set
	rep.Info = append(rep.Info, w.Notes...)
	rep.Blockers = append(rep.Blockers, w.Blockers...)
	for _, app := range w.Set.Moved {
		src := mtSourceFor(snap, env.list, w.Set, app)
		tw, _ := mtBuildTwin(ctx, src, p)
		ca := mtCheckApp{Twin: tw, Buckets: w.Buckets[app.key()]}
		for _, ref := range mtPodSecretRefs(src.Deployment.Spec.Template.Spec) {
			if _, ok := src.Secrets[ref.Name]; !ok {
				ca.Info = append(ca.Info, fmt.Sprintf("optional Secret %s is absent; the Twin's reference to %s%s stays optional", ref.Name, ref.Name, mtTwinSuffix))
			}
		}
		if len(app.Absent) > 0 {
			ca.Info = append(ca.Info, "loses these Absent services during a window: "+strings.Join(app.Absent, ", "))
		}
		if len(app.Closed) > 0 {
			var paths []string
			for _, r := range app.Closed {
				paths = append(paths, r.Host+mtRoutePath(r))
			}
			ca.Info = append(ca.Info, "island-proxy answers 503 on these paths, whose Deployments stay: "+strings.Join(paths, ", "))
		}
		rep.Apps = append(rep.Apps, ca)
	}
	// The databases' round trip, as start's preflight runs it.
	twins := map[string]mtTwin{}
	for _, a := range rep.Apps {
		twins[a.Twin.App.key()] = a.Twin
	}
	if err := mtCheckDatabases(ctx, env.kube, snap, w.Set.Moved, twins, block); err != nil {
		block(fmt.Sprintf("database preflight: %v", err))
	}
	if snap.Node != nil {
		// A note, not a blocker: start creates every Twin and the
		// scheduler places them by restart group (tier.placement).
		rep.Info = append(rep.Info, mtFitProblems(*snap.Node, rep.Apps)...)
	}
	rep.Blockers = append(rep.Blockers, mtIslandBlockers(p, w.Set.Moved)...) // what start's island-proxy would refuse
	rep.Blockers = append(rep.Blockers, mtGuardBlockers(w.Set.Moved)...)
	rep.ProtectedHosts = mtProtectedHosts(snap, env.list.Tunnels)
	return rep, ctx.Err()
}

// mtFitProblems says, for cpu and memory, when the window Twins' summed
// requests exceed what the Precision's node lists in status.allocatable
// (check.fits): the scheduler would then leave some Twins Pending, lowest
// restart group first (tier.placement). A trial
// Twin requests only cpu 10m and memory 32Mi (drill.trial), so no trial
// shows this. The sum leaves out the Island services, DaemonSets and pod
// overhead, so it never exceeds what the node really needs. A resource the
// node object does not list is not checked.
func mtFitProblems(node corev1.Node, apps []mtCheckApp) []string {
	var out []string
	for _, name := range []corev1.ResourceName{corev1.ResourceCPU, corev1.ResourceMemory} {
		alloc, ok := node.Status.Allocatable[name]
		if !ok {
			continue
		}
		var sum resource.Quantity
		for _, a := range apps {
			d := a.Twin.Deployment
			q := mtPodRequest(d.Spec.Template.Spec, name)
			replicas := int64(1)
			if d.Spec.Replicas != nil {
				replicas = int64(*d.Spec.Replicas)
			}
			for range replicas {
				sum.Add(q)
			}
		}
		if sum.Cmp(alloc) > 0 {
			out = append(out, fmt.Sprintf("the %d Twins request %s %s, more than the %s node %s offers (status.allocatable), so the scheduler leaves some Pending, lowest restart group first; exclude apps in %s to keep them in Sofia",
				len(apps), name, sum.String(), alloc.String(), node.Name, mtListFile))
		}
	}
	return out
}

// mtPodRequest is what the scheduler reserves of one resource for the pod:
// the containers' and sidecar init containers' sum, or the largest other
// init container when that is more. A container with a limit and no
// request requests its limit.
func mtPodRequest(spec corev1.PodSpec, name corev1.ResourceName) resource.Quantity {
	of := func(c corev1.Container) resource.Quantity {
		if q, ok := c.Resources.Requests[name]; ok {
			return q.DeepCopy()
		}
		if q, ok := c.Resources.Limits[name]; ok {
			return q.DeepCopy()
		}
		return resource.Quantity{}
	}
	var sum, maxInit resource.Quantity
	for _, c := range spec.Containers {
		sum.Add(of(c))
	}
	for _, c := range spec.InitContainers {
		q := of(c)
		if c.RestartPolicy != nil && *c.RestartPolicy == corev1.ContainerRestartPolicyAlways {
			sum.Add(q)
		} else if q.Cmp(maxInit) > 0 {
			maxInit = q
		}
	}
	if maxInit.Cmp(sum) > 0 {
		return maxInit
	}
	return sum
}

// mtProtectedHosts are the tunnel hosts that route to a Deployment of a
// Protected namespace, sorted.
func mtProtectedHosts(snap mtSnapshot, tunnels map[string]mtTunnel) []string {
	seen := map[string]bool{}
	for key, routes := range mtRoutes(snap, tunnels) {
		ns, _, _ := strings.Cut(key, "/")
		if !mtProtected(snap.Groups[ns]) {
			continue
		}
		for _, r := range routes {
			if r.Tunnel != "" {
				seen[r.Host] = true
			}
		}
	}
	return sortedKeys(seen)
}

// mtCheckDatabases runs start's database preflight (db.round-trip) in
// the Sofia primary, which the snapshot's Service dbaas/postgresql selects.
// Each problem blocks the window.
func mtCheckDatabases(ctx context.Context, kube mtKubeReader, snap mtSnapshot, moved []mtApp, twins map[string]mtTwin, block func(string)) error {
	var svc *corev1.Service
	for i, x := range snap.services["dbaas"] {
		if x.Name == "postgresql" {
			svc = &snap.services["dbaas"][i]
		}
	}
	if svc == nil {
		return fmt.Errorf("Service dbaas/postgresql does not exist")
	}
	primary, err := mtSofiaPrimaryOf(ctx, kube, *svc)
	if err != nil {
		return err
	}
	problems, err := mtDBPreflight(ctx, kube, primary, moved, twins)
	if err != nil {
		return err
	}
	for _, line := range problems {
		block("database round trip: " + line)
	}
	return nil
}

// mtGuardBlockers are moved routes behind a Traefik guard island-proxy does
// not reproduce (island.forward-auth): an IP allow list chained with
// another guard, or a non-Authentik forwardAuth such as Turnstile, Anubis
// or x402. island-proxy would serve them without that guard, so the window
// must not start. A route with only an allow list is mtIslandBlockers' case.
func mtGuardBlockers(apps []mtApp) []mtBlocker {
	var out []mtBlocker
	for _, a := range apps {
		for _, r := range a.Routes {
			if r.Tunnel == "" {
				continue
			}
			if r.IPAllowList && r.Auth != mtAuthIPAllowList {
				out = append(out, mtBlocker{App: mtWindowScope, Reason: fmt.Sprintf(
					"%s: host %s path %s is behind an IP allow list as well as %s, and island-proxy reproduces no allow list; exclude it in %s", a.key(), r.Host, mtRoutePath(r), r.Auth, mtListFile)})
			}
			if len(r.Guards) > 0 {
				out = append(out, mtBlocker{App: mtWindowScope, Reason: fmt.Sprintf(
					"%s: host %s path %s is behind Middlewares %s, which island-proxy does not reproduce; exclude it in %s", a.key(), r.Host, mtRoutePath(r), strings.Join(r.Guards, ", "), mtListFile)})
			}
		}
	}
	return out
}

// mtMaskEnv blanks every inline env value of the Twin's containers. A
// literal can be a token written in plain text, and check output gets
// pasted into issues and transcripts.
func mtMaskEnv(d appsv1.Deployment) appsv1.Deployment {
	d = *d.DeepCopy()
	spec := &d.Spec.Template.Spec
	for _, cs := range [][]corev1.Container{spec.InitContainers, spec.Containers} {
		for i := range cs {
			for j := range cs[i].Env {
				if cs[i].Env[j].Value != "" {
					cs[i].Env[j].Value = mtMaskedValue
				}
			}
		}
	}
	return d
}

// mtMaskedValue stands in for an inline env value in check output.
const mtMaskedValue = "(not printed)"

func mtNodeReady(n corev1.Node) bool {
	for _, c := range n.Status.Conditions {
		if c.Type == corev1.NodeReady {
			return c.Status == corev1.ConditionTrue
		}
	}
	return false
}

func mtHumanBytes(n int64) string {
	switch {
	case n >= 1<<30:
		return fmt.Sprintf("%.1f GiB", float64(n)/(1<<30))
	case n >= 1<<20:
		return fmt.Sprintf("%.1f MiB", float64(n)/(1<<20))
	case n >= 1<<10:
		return fmt.Sprintf("%.1f KiB", float64(n)/(1<<10))
	}
	return fmt.Sprintf("%d B", n)
}

// mtRenderCheck prints the report (check.reports-set). Secret copies
// appear by name and key names only, and inline env values are masked, so
// no Secret value or plain-text token is printed.
func mtRenderCheck(w io.Writer, rep mtCheckReport) error {
	var b strings.Builder
	var total int64
	for _, a := range rep.Set.Moved {
		total += a.MemoryBytes
	}
	fmt.Fprintf(&b, "Moved set: %d Deployments, %s of memory (the Precision has %s)\n\n", len(rep.Set.Moved), mtHumanBytes(total), mtPrecisionMemory)
	tab := tabwriter.NewWriter(&b, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tab, "GROUP\tMOVED APP\tMEMORY\tHOSTS")
	for _, a := range rep.Set.Moved {
		hosts := strings.Join(a.hosts(), ", ")
		if hosts == "" {
			hosts = "-"
		}
		fmt.Fprintf(tab, "%s\t%s\t%s\t%s\n", a.Group, a.key(), mtHumanBytes(a.MemoryBytes), hosts)
	}
	if err := tab.Flush(); err != nil {
		return err
	}
	b.WriteString("\n")

	for _, a := range rep.Apps {
		tw := a.Twin
		fmt.Fprintf(&b, "== %s (%s) ==\n\nTwin Deployment:\n", tw.App.key(), tw.App.Group)
		y, err := mtYAML(mtMaskEnv(tw.Deployment))
		if err != nil {
			return err
		}
		b.Write(y)
		b.WriteString("\nData copies:\n")
		n := 0
		for _, d := range tw.Databases {
			fmt.Fprintf(&b, "  database %s (owner %s, password from Secret %s%s key %s)\n", d.Name, d.Owner, d.Secret, mtTwinSuffix, d.Key)
			n++
		}
		for _, p := range tw.PVCCopies {
			size := p.Spec.Resources.Requests[corev1.ResourceStorage]
			fmt.Fprintf(&b, "  PVC %s -> %s (%s, %s)\n", strings.TrimSuffix(p.Name, mtTwinSuffix), p.Name, size.String(), mtStorageClass)
			n++
		}
		for _, bk := range a.Buckets {
			fmt.Fprintf(&b, "  bucket %s (%s) with the key in Secret %s%s\n", bk.Name, mtHumanBytes(bk.Size), bk.Secret, mtTwinSuffix)
			n++
		}
		if n == 0 {
			b.WriteString("  none\n")
		}
		b.WriteString("\nSecret copies (names and keys only):\n")
		if len(tw.SecretCopies) == 0 {
			b.WriteString("  none\n")
		}
		for _, s := range tw.SecretCopies {
			fmt.Fprintf(&b, "  %s: %s\n", s.Name, strings.Join(sortedKeys(s.Data), ", "))
		}
		if tw.NetworkPolicy.Name != "" {
			fmt.Fprintf(&b, "\nNetworkPolicy %s admits %s and namespace traefik\n", tw.NetworkPolicy.Name, mtNetpolSource(tw))
		}
		if len(tw.CronJobs) > 0 {
			fmt.Fprintf(&b, "CronJobs suspended for the window: %s\n", strings.Join(tw.CronJobs, ", "))
		}
		for _, i := range a.Info {
			fmt.Fprintf(&b, "Note: %s\n", i)
		}
		b.WriteString("\n")
	}

	mtRenderGroups(&b, rep.Set.Groups)
	if len(rep.Set.Stays) > 0 {
		b.WriteString("Staying:\n")
		for _, s := range rep.Set.Stays {
			if s.Deployment == "" {
				fmt.Fprintf(&b, "  namespace %s: %s\n", s.Namespace, s.Reason)
			}
		}
		for _, s := range rep.Set.Stays {
			if s.Deployment != "" {
				fmt.Fprintf(&b, "  %s/%s: %s\n", s.Namespace, s.Deployment, s.Reason)
			}
		}
		b.WriteString("\n")
	}
	for _, i := range rep.Info {
		fmt.Fprintf(&b, "Note: %s\n", i)
	}
	if len(rep.Blockers) == 0 {
		b.WriteString("No blockers: start may run.\n")
	} else {
		fmt.Fprintf(&b, "Blockers (%d):\n", len(rep.Blockers))
		for _, bl := range rep.Blockers {
			fmt.Fprintf(&b, "  %s: %s\n", bl.App, bl.Reason)
		}
	}
	_, err := io.WriteString(w, b.String())
	return err
}

// mtRenderGroups prints the Database groups and the Stopped writers
// (db.group, move.stopped-writer).
func mtRenderGroups(b *strings.Builder, groups []mtDBGroup) {
	var writers []string
	for _, g := range groups {
		for _, w := range g.Writers {
			writers = append(writers, fmt.Sprintf("  %s: database %s, stopped by %s\n", w.Deployment, strings.Join(w.Databases, ", "), g.Owner))
		}
	}
	if len(groups) > 0 {
		b.WriteString("Database groups (each stops, copies, restores and starts as one; the first app runs the group's steps):\n")
		for _, g := range groups {
			fmt.Fprintf(b, "  %s: %s\n", strings.Join(g.Databases, ", "), strings.Join(g.Members, ", "))
		}
		b.WriteString("\n")
	}
	if len(writers) > 0 {
		sort.Strings(writers)
		b.WriteString("Stopped writers (they stay in Sofia and are stopped for the window, because a Moved app uses their database):\n")
		for _, w := range writers {
			b.WriteString(w)
		}
		b.WriteString("\n")
	}
}

func mtNetpolSource(tw mtTwin) string {
	for _, r := range tw.NetworkPolicy.Spec.Ingress {
		for _, f := range r.From {
			if f.IPBlock != nil {
				return f.IPBlock.CIDR
			}
		}
	}
	return "no address"
}
