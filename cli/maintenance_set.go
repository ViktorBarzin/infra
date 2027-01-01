package main

import (
	"context"
	"fmt"
	"net"
	"slices"
	"sort"
	"strings"
	"sync"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
)

// The moved-set walk (move.default, move.rules, move.siblings,
// move.sibling-names, start.db-order). It works on one snapshot in memory;
// its only outside calls are Garage reads for bucket sizes and public DNS
// for names no rule classes.

// mtMaxDatabase is the move.rules cap for a Postgres database and a Garage
// bucket. Exactly 1 GiB passes.
const mtMaxDatabase = int64(1) << 30

// mtMaxPVC is the move.rules cap for a PVC. Vaultwarden's is exactly 1Gi.
var mtMaxPVC = resource.MustParse("1Gi")

// mtSetEnv is what the walk reads. sizes is nil when the Prometheus query
// failed; then every Deployment with a database stays. resolve may be nil,
// which skips the DNS step.
type mtSetEnv struct {
	list    mtList
	snap    mtSnapshot
	sizes   map[string]int64
	kube    mtKubeReader
	resolve mtResolver
}

// mtWalkResult is the set plus what check prints beside it. Blockers are
// what the walk found that must stop a window (move.stopped-writer).
type mtWalkResult struct {
	Set      mtMovedSet
	Buckets  map[string][]mtCheckBucket // by app key
	Notes    []string
	Blockers []mtBlocker
}

// mtCand is one Deployment during the walk. stay is "" while it moves.
type mtCand struct {
	dep      appsv1.Deployment
	key      string
	svcs     []corev1.Service
	routes   []mtRoute
	stay     string
	nsWide   bool // the stay is its namespace's, reported once
	src      mtSource
	vals     []mtScanValue
	findings []mtFinding
	absent   map[string]bool
	buckets  []mtCheckBucket
}

func (c *mtCand) moving() bool { return c.stay == "" }

// mtComputeSet walks every Deployment and returns what moves and what
// stays, with reasons.
func mtComputeSet(ctx context.Context, env mtSetEnv) (mtMovedSet, error) {
	w, err := mtWalkSet(ctx, env)
	return w.Set, err
}

func mtWalkSet(ctx context.Context, env mtSetEnv) (mtWalkResult, error) {
	res := mtWalkResult{Buckets: map[string][]mtCheckBucket{}}
	snap, list := env.snap, env.list
	if snap.secrets == nil {
		snap.index()
	}
	routes := mtRoutes(snap, list.Tunnels)
	idx := mtNewNameIndex(snap)

	excludeNS := map[string]string{}
	excludeDep := map[string]string{}
	nsExists := map[string]bool{}
	for _, ns := range snap.Namespaces {
		nsExists[ns] = true
	}
	for _, e := range list.Exclude {
		if e.Deployment == "" {
			excludeNS[e.Namespace] = e.Reason
		} else {
			excludeDep[e.Namespace+"/"+e.Deployment] = e.Reason
		}
		if !nsExists[e.Namespace] {
			res.Notes = append(res.Notes, fmt.Sprintf("exclude entry %s: namespace %s does not exist", e.Namespace, e.Namespace))
		}
	}
	connectors := map[string]string{}
	for _, name := range sortedKeys(list.Tunnels) {
		tn := list.Tunnels[name]
		connectors[tn.Namespace+"/"+tn.Deployment] = name
	}

	var cands []*mtCand
	hostDeps := map[string][]*mtCand{}
	for _, d := range snap.Deployments {
		c := &mtCand{dep: d, key: d.Namespace + "/" + d.Name, absent: map[string]bool{}}
		c.svcs = snap.mtDeploymentServices(d)
		c.routes = routes[c.key]
		cands = append(cands, c)
		seen := map[string]bool{}
		for _, r := range c.routes {
			if !seen[r.Host] {
				seen[r.Host] = true
				hostDeps[r.Host] = append(hostDeps[r.Host], c)
			}
		}
	}

	// 1. Exclude entries, Cloud Projects and tunnel connectors.
	for _, c := range cands {
		ns := c.dep.Namespace
		if mtIsAuthentikServer(c.dep) {
			continue
		}
		switch r, okDep := excludeDep[c.key]; {
		case okDep:
			c.stay = "excluded: " + r
		case excludeNS[ns] != "":
			c.stay, c.nsWide = excludeNS[ns], true
		case strings.HasPrefix(ns, "p-"):
			c.stay, c.nsWide = "Cloud Project namespace; Cloud owns it (ADR-0003 in viktor/cloud)", true
		case connectors[c.key] != "":
			c.stay = fmt.Sprintf("connector of tunnel %s; island-connector-%s replaces it", connectors[c.key], connectors[c.key])
		}
	}

	// 2 to 5. The rules each Deployment meets on its own.
	islandCanon := map[string]bool{}
	for _, n := range mtIslandNames(snap) {
		islandCanon[mtCanonicalName(n)] = true
	}
	islandOnly := func(name string) bool { return islandCanon[name] }
	garage := map[string][]string{} // access key id -> buckets, cached per run
	garageErr := map[string]error{}
	sizes := map[string]int64{}
	for _, c := range cands {
		if !c.moving() {
			continue
		}
		c.src = mtSourceFor(snap, list, mtMovedSet{}, mtApp{Namespace: c.dep.Namespace, Deployment: c.dep.Name})
		c.stay = mtIntrinsicStay(ctx, env, c, snap)
		if !c.moving() {
			continue
		}
		c.stay = mtDataStay(ctx, env, c, garage, garageErr, sizes)
		if !c.moving() {
			continue
		}
		c.vals = mtScanValues(c.src)
		c.findings = mtScan(ctx, c.vals, islandOnly, idx, nil)
	}

	// 6 to 8. Relational rules, until nothing changes. A Deployment that
	// stays never moves again, so the loop ends.
	routed := map[string]bool{}
	for key, rs := range routes {
		ns, _, _ := strings.Cut(key, "/")
		for _, r := range rs {
			routed[mtRoutedKey(ns, r.Service, r.ServicePort)] = true
		}
	}
	relax := func() {
		for changed := true; changed; {
			changed = false
			for _, c := range cands {
				if !c.moving() {
					continue
				}
				if r := mtRelationalStay(c, list, hostDeps, cands, islandCanon, routed); r != "" {
					c.stay, changed = r, true
				}
			}
		}
	}
	relax()
	if env.resolve != nil {
		resolve := mtCachedResolver(env.resolve)
		for _, c := range cands {
			if !c.moving() {
				continue
			}
			absent := mtAbsentSet(list, c.dep.Namespace)
			allowed := func(name string) bool { return islandCanon[name] || absent[name] }
			c.findings = mtScan(ctx, c.vals, allowed, idx, resolve)
		}
		relax()
	}
	if err := ctx.Err(); err != nil {
		return res, err
	}

	// 9 to 11. Group, memory and ports of what moves.
	var moved []mtApp
	for _, c := range cands {
		if !c.moving() {
			continue
		}
		app := mtApp{Namespace: c.dep.Namespace, Deployment: c.dep.Name, Routes: c.routes}
		app.Group = snap.Groups[c.dep.Namespace]
		app.MemoryBytes = mtPodMemory(c.src.Deployment.Spec.Template.Spec)
		app.Ports = mtPortsOf(c, routed)
		app.Absent = sortedKeys(c.absent)
		app.Closed = mtClosedRoutes(c, hostDeps)
		moved = append(moved, app)
		if len(c.buckets) > 0 {
			res.Buckets[c.key] = c.buckets
		}
		for _, r := range c.routes {
			if r.Tunnel == "" {
				res.Notes = append(res.Notes, fmt.Sprintf("%s: host %s is outside every tunnel's domains, so the Island does not serve it", c.key, r.Host))
			}
		}
	}
	mtAssignHostPorts(moved)
	sort.SliceStable(moved, func(i, j int) bool {
		a, b := moved[i], moved[j]
		if aa, ab := mtIsAuthentikServerApp(a), mtIsAuthentikServerApp(b); aa != ab {
			return aa
		}
		if ra, rb := mtGroupRank(a.Group), mtGroupRank(b.Group); ra != rb {
			return ra < rb
		}
		return a.key() < b.key()
	})
	res.Set.Groups, res.Set.Suspended, res.Blockers = mtDBGroups(snap, list, cands, moved)
	res.Set.Moved = moved

	nsDone := map[string]bool{}
	var nsStays, depStays []mtStay
	for _, c := range cands {
		switch {
		case c.moving():
		case c.nsWide:
			if !nsDone[c.dep.Namespace] {
				nsDone[c.dep.Namespace] = true
				nsStays = append(nsStays, mtStay{Namespace: c.dep.Namespace, Reason: c.stay})
			}
		default:
			depStays = append(depStays, mtStay{Namespace: c.dep.Namespace, Deployment: c.dep.Name, Reason: c.stay})
		}
	}
	sort.Slice(nsStays, func(i, j int) bool { return nsStays[i].Namespace < nsStays[j].Namespace })
	sort.Slice(depStays, func(i, j int) bool {
		return depStays[i].Namespace+"/"+depStays[i].Deployment < depStays[j].Namespace+"/"+depStays[j].Deployment
	})
	res.Set.Stays = append(nsStays, depStays...)
	sort.Strings(res.Notes)
	return res, nil
}

// mtDBGroups finds the Database groups once the walk has settled
// (db.group, move.stopped-writer). Every Deployment that uses a database a
// moved one uses, moved or staying, joins that database's group; groups
// that share a Deployment merge. The owner is the group's first Moved app
// in start order. It sets DBOwner and Stops on moved, which is in start
// order. A staying Deployment whose databases the finder cannot read, in a
// namespace where a moved Deployment uses a database, is a blocker: it may
// write that database from Sofia during the window. An unsuspended CronJob
// that writes a moved database is a blocker too, unless a moving Twin
// suspends it; then it is a Suspended writer, with the Moved apps that
// suspend it, so a Drill batch without them can block on it.
func mtDBGroups(snap mtSnapshot, list mtList, cands []*mtCand, moved []mtApp) ([]mtDBGroup, []mtSuspendedWriter, []mtBlocker) {
	names := make([][]string, len(cands))
	unreadable := make([][]string, len(cands))
	movedDB := map[string]bool{}
	movedNS := map[string]bool{}
	suspended := map[string][]string{} // CronJobs a moving Twin suspends, as namespace/name, to the Twins' apps
	for i, c := range cands {
		src := c.src
		if src.Deployment.Name == "" {
			src = mtSourceFor(snap, list, mtMovedSet{}, mtApp{Namespace: c.dep.Namespace, Deployment: c.dep.Name})
		}
		names[i], unreadable[i] = mtDatabaseNames(src)
		if c.moving() {
			for _, cj := range src.CronJobs {
				suspended[c.dep.Namespace+"/"+cj] = append(suspended[c.dep.Namespace+"/"+cj], c.key)
			}
		}
		if c.moving() && len(names[i]) > 0 {
			movedNS[c.dep.Namespace] = true
			for _, n := range names[i] {
				movedDB[n] = true
			}
		}
	}

	// Union the Deployments of each moved database.
	parent := make([]int, len(cands))
	for i := range parent {
		parent[i] = i
	}
	var find func(int) int
	find = func(i int) int {
		if parent[i] != i {
			parent[i] = find(parent[i])
		}
		return parent[i]
	}
	first := map[string]int{}
	for i := range cands {
		for _, n := range names[i] {
			if !movedDB[n] {
				continue
			}
			if j, ok := first[n]; ok {
				parent[find(i)] = find(j)
			} else {
				first[n] = i
			}
		}
	}
	byKey := map[string]int{}
	for i, c := range cands {
		byKey[c.key] = i
	}

	var groups []mtDBGroup
	done := map[int]bool{}
	for _, a := range moved { // start order: the first member met owns the group
		root := find(byKey[a.key()])
		if done[root] {
			continue
		}
		done[root] = true
		g := mtDBGroup{Owner: a.key()}
		dbs := map[string]bool{}
		var stops []string
		for i, c := range cands {
			if find(i) != root {
				continue
			}
			var used []string
			for _, n := range names[i] {
				if movedDB[n] {
					used = append(used, n)
					dbs[n] = true
				}
			}
			if c.key != g.Owner {
				stops = append(stops, c.key)
			}
			if !c.moving() {
				g.Writers = append(g.Writers, mtStoppedWriter{Deployment: c.key, Databases: used})
			}
		}
		if len(stops) == 0 {
			continue // the app shares no database
		}
		for _, m := range moved {
			if find(byKey[m.key()]) == root {
				g.Members = append(g.Members, m.key())
			}
		}
		g.Databases = sortedKeys(dbs)
		sort.Slice(g.Writers, func(i, j int) bool { return g.Writers[i].Deployment < g.Writers[j].Deployment })
		sort.Strings(stops)
		for i := range moved {
			if slices.Contains(g.Members, moved[i].key()) {
				moved[i].DBOwner = g.Owner
			}
			if moved[i].key() == g.Owner {
				moved[i].Stops = stops
			}
		}
		groups = append(groups, g)
	}

	var blockers []mtBlocker
	var writers []mtSuspendedWriter
	// A CronJob's pods are not stopped with a group: one that writes a
	// moved database would change it after the copy. The CronJobs of a
	// moving Twin are suspended by start before the copy.
	for _, cj := range snap.CronJobs {
		if cj.Spec.Suspend != nil && *cj.Spec.Suspend {
			continue
		}
		stand := appsv1.Deployment{ObjectMeta: cj.ObjectMeta}
		stand.Spec.Template = cj.Spec.JobTemplate.Spec.Template
		cjNames, _ := mtDatabaseNames(mtSourceOf(snap, list, mtMovedSet{}, mtApp{Namespace: cj.Namespace, Deployment: cj.Name}, stand))
		var used []string
		for _, n := range cjNames {
			if movedDB[n] {
				used = append(used, n)
			}
		}
		if len(used) == 0 {
			continue
		}
		if owners := suspended[cj.Namespace+"/"+cj.Name]; len(owners) > 0 {
			sort.Strings(owners)
			writers = append(writers, mtSuspendedWriter{CronJob: cj.Namespace + "/" + cj.Name, Owners: owners, Databases: used})
			continue
		}
		blockers = append(blockers, mtCronJobWriterBlocker(cj.Namespace+"/"+cj.Name, used))
	}
	for i, c := range cands {
		if c.moving() || len(unreadable[i]) == 0 || !movedNS[c.dep.Namespace] {
			continue
		}
		blockers = append(blockers, mtBlocker{App: mtWindowScope, Reason: fmt.Sprintf(
			"%s stays, and the database finder cannot read what it uses (%s), so it may write a database a Moved app of namespace %s takes to the Island; fix it or exclude the namespace in %s",
			c.key, strings.Join(unreadable[i], "; "), c.dep.Namespace, mtListFile)})
	}
	return groups, writers, blockers
}

// mtCronJobWriterBlocker is the move.stopped-writer blocker of a CronJob
// "<ns>/<name>" that writes the moved databases dbs and that nothing
// suspends (mtCronJobBlockerDBs reads it back).
func mtCronJobWriterBlocker(cj string, dbs []string) mtBlocker {
	return mtBlocker{App: mtWindowScope, Reason: fmt.Sprintf(
		"CronJob %s writes %s, which a Moved app takes to the Island, and the window does not suspend it; suspend it in its stack or exclude the namespace in %s",
		cj, strings.Join(dbs, ", "), mtListFile)}
}

// mtClosedRoutes are the routes of staying Deployments on the hosts c
// serves, sorted by host and path (move.partial-host).
func mtClosedRoutes(c *mtCand, hostDeps map[string][]*mtCand) []mtRoute {
	var out []mtRoute
	for _, h := range (mtApp{Routes: c.routes}).hosts() {
		for _, o := range hostDeps[h] {
			if o.moving() {
				continue
			}
			for _, r := range o.routes {
				if r.Host == h {
					out = append(out, r)
				}
			}
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].Host != out[j].Host {
			return out[i].Host < out[j].Host
		}
		return out[i].Path < out[j].Path
	})
	return out
}

func mtIsAuthentikServer(d appsv1.Deployment) bool {
	return d.Namespace == mtAuthentikNamespace && d.Name == mtAuthentikServer
}

// mtIntrinsicStay applies the rules that need no other Deployment: missing
// Secrets, the public outpost, volumes, the Twin's structural blockers and
// Service ports.
func mtIntrinsicStay(ctx context.Context, env mtSetEnv, c *mtCand, snap mtSnapshot) string {
	spec := c.src.Deployment.Spec.Template.Spec // without its Loop (twin.no-loop)
	ns := c.dep.Namespace
	if r := c.dep.Spec.Replicas; r != nil && *r == 0 && c.dep.Labels[mtSablierEnable] != "true" {
		// Terraform switched it off; a Twin would start it for the window.
		return "Sofia holds it at 0 replicas without sablier.enable, so it is off"
	}
	for _, ref := range mtPodSecretRefs(spec) {
		if _, ok := snap.secrets[ns+"/"+ref.Name]; !ok && !ref.Optional {
			return fmt.Sprintf("Secret %s does not exist", ref.Name)
		}
	}
	for _, ref := range mtPodConfigMapRefs(spec) {
		if _, ok := snap.configMaps[ns+"/"+ref.Name]; !ok && !ref.Optional {
			return fmt.Sprintf("ConfigMap %s does not exist", ref.Name)
		}
	}
	for _, r := range c.routes {
		if r.Auth == mtAuthForwardPublic {
			return fmt.Sprintf("host %s uses the Authentik public outpost, which the Island does not run", r.Host)
		}
	}
	for _, v := range spec.Volumes {
		switch {
		case v.NFS != nil:
			return fmt.Sprintf("volume %s is NFS", v.Name)
		case v.HostPath != nil:
			return fmt.Sprintf("volume %s is hostPath", v.Name)
		case v.PersistentVolumeClaim != nil:
			name := v.PersistentVolumeClaim.ClaimName
			pvc, ok := snap.pvcs[ns+"/"+name]
			if !ok {
				return fmt.Sprintf("volume %s: PVC %s does not exist", v.Name, name)
			}
			if sc := pvc.Spec.StorageClassName; sc != nil && strings.Contains(strings.ToLower(*sc), "nfs") {
				return fmt.Sprintf("volume %s: PVC %s is on NFS storage class %s", v.Name, name, *sc)
			}
			size := pvc.Spec.Resources.Requests[corev1.ResourceStorage]
			if size.Cmp(mtMaxPVC) > 0 {
				return fmt.Sprintf("volume %s: PVC %s requests %s, over 1Gi", v.Name, name, size.String())
			}
		}
	}
	for _, svc := range c.svcs {
		for _, sp := range svc.Spec.Ports {
			if _, ok := mtTargetPort(sp, c.dep); !ok {
				return fmt.Sprintf("Service %s targets port name %q, which no container declares", svc.Name, sp.TargetPort.StrVal)
			}
		}
	}
	if _, blockers := mtBuildTwin(ctx, c.src, env.list.Precision); len(blockers) > 0 {
		return blockers[0].Reason
	}
	return ""
}

// mtDataStay applies the data rules: the database finder, database sizes
// and Garage bucket sizes.
func mtDataStay(ctx context.Context, env mtSetEnv, c *mtCand, garage map[string][]string, garageErr map[string]error, bucketSizes map[string]int64) string {
	dbs, problems := mtFindDatabases(c.src)
	if len(problems) > 0 {
		return problems[0]
	}
	for _, db := range dbs {
		if env.sizes == nil {
			return fmt.Sprintf("database %s: its size is unknown, because the Prometheus query failed", db.Name)
		}
		size, ok := env.sizes[db.Name]
		if !ok {
			return fmt.Sprintf("database %s does not exist on the shared Postgres", db.Name)
		}
		if size > mtMaxDatabase {
			return fmt.Sprintf("database %s uses %s, over 1 GiB", db.Name, mtHumanBytes(size))
		}
	}
	keys, problems := mtFindBucketKeys(c.src)
	if len(problems) > 0 {
		return problems[0]
	}
	for _, k := range keys {
		buckets, seen := garage[k.AccessKeyID]
		if !seen {
			b, err := mtGarageBuckets(ctx, env.kube, k.AccessKeyID)
			garage[k.AccessKeyID], garageErr[k.AccessKeyID], buckets = b, err, b
		}
		if err := garageErr[k.AccessKeyID]; err != nil {
			return fmt.Sprintf("Garage key in Secret %s: %v", k.Secret, err)
		}
		for _, b := range buckets {
			size, seen := bucketSizes[b]
			if !seen {
				s, err := mtGarageBucketSize(ctx, env.kube, b)
				if err != nil {
					return fmt.Sprintf("bucket %s: %v", b, err)
				}
				size, bucketSizes[b] = s, s
			}
			if size > mtMaxDatabase {
				return fmt.Sprintf("bucket %s uses %s, over 1 GiB", b, mtHumanBytes(size))
			}
			c.buckets = append(c.buckets, mtCheckBucket{Name: b, Size: size, Secret: k.Secret})
		}
	}
	return ""
}

// mtAbsentSet is the Absent services a namespace may lose.
func mtAbsentSet(list mtList, ns string) map[string]bool {
	out := map[string]bool{}
	for _, n := range list.Absent.Shared {
		out[n] = true
	}
	for _, n := range list.Absent.Namespaces[ns] {
		out[n] = true
	}
	return out
}

// mtRelationalStay applies the name rule, which depends on other
// Deployments. A host shared with one that stays keeps nothing in Sofia
// (move.partial-host); mtClosedRoutes closes the stayer's paths instead.
func mtRelationalStay(c *mtCand, list mtList, hostDeps map[string][]*mtCand, cands []*mtCand, islandCanon map[string]bool, routed map[string]bool) string {
	ns := c.dep.Namespace
	absent := mtAbsentSet(list, ns)
	for _, f := range c.findings {
		if islandCanon[f.Canonical] {
			continue
		}
		if absent[f.Canonical] || (f.Namespace != "" && absent["ns:"+f.Namespace]) {
			c.absent[f.Canonical] = true
			continue
		}
		lost := fmt.Sprintf("%s names %s: it %s, and it is not an Absent service", f.Where, f.Name, f.Why)
		switch f.Kind {
		case mtNameHost:
			served := hostDeps[f.Canonical]
			if len(served) == 0 {
				return fmt.Sprintf("%s names %s, which no Deployment in the cluster serves, and it is not an Absent service", f.Where, f.Name)
			}
			if slices.Contains(served, c) {
				continue // its own host moves with it (move.partial-host)
			}
			allMove, staySameNS := true, true
			var stayer string
			for _, o := range served {
				if !o.moving() {
					allMove = false
					if o.dep.Namespace != ns {
						staySameNS, stayer = false, o.key
					}
				}
			}
			switch {
			case allMove:
			case staySameNS:
				c.absent[f.Canonical] = true // a staying sibling's host (move.siblings)
			default:
				return fmt.Sprintf("%s names %s, served by %s, which stays", f.Where, f.Name, stayer)
			}
		case mtNameCluster:
			if f.Namespace != ns || f.Service == "" {
				return lost
			}
			sel := mtSelected(cands, ns, f.Service)
			if len(sel) == 0 {
				return fmt.Sprintf("%s names Service %s, which selects no Deployment, and it is not an Absent service", f.Where, f.Canonical)
			}
			anyMoves := false
			for _, o := range sel {
				if o.moving() {
					anyMoves = true
				}
			}
			if !anyMoves {
				c.absent[f.Canonical] = true // a staying sibling (move.siblings)
				continue
			}
			if !f.HTTP && !mtServiceHTTP(mtServiceOf(sel, f.Service), f.Port, routed) {
				return fmt.Sprintf("%s calls moved sibling Service %s over a protocol that is not HTTP; the Island reaches siblings over HTTP only", f.Where, f.Canonical)
			}
		default:
			return lost
		}
	}
	return ""
}

// mtSelected are the Deployments of ns that Service svc selects.
func mtSelected(cands []*mtCand, ns, svc string) []*mtCand {
	var out []*mtCand
	for _, c := range cands {
		if c.dep.Namespace != ns {
			continue
		}
		for _, s := range c.svcs {
			if s.Name == svc {
				out = append(out, c)
				break
			}
		}
	}
	return out
}

func mtServiceOf(sel []*mtCand, name string) corev1.Service {
	for _, c := range sel {
		for _, s := range c.svcs {
			if s.Name == name {
				return s
			}
		}
	}
	return corev1.Service{}
}

// mtPortHTTP says whether a Service port speaks HTTP: its name or
// appProtocol starts with http, or an Ingress or IngressRoute routes to it.
func mtPortHTTP(svc corev1.Service, sp corev1.ServicePort, routed map[string]bool) bool {
	if strings.HasPrefix(strings.ToLower(sp.Name), "http") {
		return true
	}
	if sp.AppProtocol != nil && strings.HasPrefix(strings.ToLower(*sp.AppProtocol), "http") {
		return true
	}
	return routed[mtRoutedKey(svc.Namespace, svc.Name, sp.Port)]
}

func mtRoutedKey(ns, svc string, port int32) string { return fmt.Sprintf("%s/%s/%d", ns, svc, port) }

// mtServiceHTTP says whether a call to svc on port (0: no port written)
// is HTTP: every port it could reach must be.
func mtServiceHTTP(svc corev1.Service, port int32, routed map[string]bool) bool {
	n := 0
	for _, sp := range svc.Spec.Ports {
		if port != 0 && sp.Port != port {
			continue
		}
		n++
		if !mtPortHTTP(svc, sp, routed) {
			return false
		}
	}
	return n > 0
}

// mtGroupRank sorts restart groups (start.db-order): group 1 first, a namespace
// with no group last.
func mtGroupRank(g rsGroup) int {
	if g == rsNoGroup {
		return int(rsNiceToHave) + 1
	}
	return int(g)
}

// mtIsAuthentikServerApp says the app is the Authentik server, which
// start moves before every app that signs in through it (start.db-order).
func mtIsAuthentikServerApp(a mtApp) bool {
	return a.Namespace == mtAuthentikNamespace && a.Deployment == mtAuthentikServer
}

// mtContainerMemory is the memory a container pins: its limit, or its
// request when it has no limit.
func mtContainerMemory(c corev1.Container) int64 {
	if q, ok := c.Resources.Limits[corev1.ResourceMemory]; ok {
		return q.Value()
	}
	if q, ok := c.Resources.Requests[corev1.ResourceMemory]; ok {
		return q.Value()
	}
	return 0
}

// mtPodMemory is what the pod reserves: the containers' sum, or the
// largest init container when that is more. A sidecar init container
// (restartPolicy Always) runs beside the containers, so it adds to the sum.
func mtPodMemory(spec corev1.PodSpec) int64 {
	var sum, maxInit int64
	for _, c := range spec.Containers {
		sum += mtContainerMemory(c)
	}
	for _, c := range spec.InitContainers {
		m := mtContainerMemory(c)
		if c.RestartPolicy != nil && *c.RestartPolicy == corev1.ContainerRestartPolicyAlways {
			sum += m
			continue
		}
		maxInit = max(maxInit, m)
	}
	return max(sum, maxInit)
}

// mtPortsOf lists every port of every Service that selects the Deployment.
func mtPortsOf(c *mtCand, routed map[string]bool) []mtPort {
	var out []mtPort
	for _, svc := range c.svcs {
		for _, sp := range svc.Spec.Ports {
			tp, ok := mtTargetPort(sp, c.dep)
			if !ok {
				continue
			}
			out = append(out, mtPort{Service: svc.Name, Port: sp.Port, TargetPort: tp, HTTP: mtPortHTTP(svc, sp, routed)})
		}
	}
	return out
}

// mtAssignHostPorts gives each distinct target port of each app a hostPort
// from mtFirstHostPort up: apps by key, then target port.
func mtAssignHostPorts(apps []mtApp) {
	order := make([]int, len(apps))
	for i := range order {
		order[i] = i
	}
	sort.Slice(order, func(i, j int) bool { return apps[order[i]].key() < apps[order[j]].key() })
	next := int32(mtFirstHostPort)
	for _, i := range order {
		var targets []int32
		seen := map[int32]bool{}
		for _, p := range apps[i].Ports {
			if !seen[p.TargetPort] {
				seen[p.TargetPort] = true
				targets = append(targets, p.TargetPort)
			}
		}
		sort.Slice(targets, func(a, b int) bool { return targets[a] < targets[b] })
		host := map[int32]int32{}
		for _, t := range targets {
			host[t] = next
			next++
		}
		for j := range apps[i].Ports {
			apps[i].Ports[j].HostPort = host[apps[i].Ports[j].TargetPort]
		}
	}
}

// mtCachedResolver asks each name once per run.
func mtCachedResolver(r mtResolver) mtResolver {
	type answer struct {
		ips []net.IP
		err error
	}
	var mu sync.Mutex
	cache := map[string]answer{}
	return func(ctx context.Context, host string) ([]net.IP, error) {
		mu.Lock()
		a, ok := cache[host]
		mu.Unlock()
		if ok {
			return a.ips, a.err
		}
		ips, err := r(ctx, host)
		mu.Lock()
		cache[host] = answer{ips, err}
		mu.Unlock()
		return ips, err
	}
}
