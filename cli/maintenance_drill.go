package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"net/netip"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/intstr"
)

// `homelab maintenance drill` (spec 005 User Story 6: drill.verb,
// drill.ladder, drill.protected, drill.trial, drill.no-edge, drill.outage,
// drill.pass). A Drill climbs four batches with the R730 on, each only
// after the one before it passed:
//
//   trial         a Twin trial of every Moved app; Sofia keeps serving. It
//                 closes itself.
//   app <ns>...   start's window and app steps for those namespaces, ending
//                 at local-gate; Sofia Traefik reaches each Twin through its
//                 Service. end closes it.
//   nice-to-have  the same for every 3-nice-to-have app.
//   outage        the quiet gate, the full start, then the Precision cut off
//                 from Sofia for 30 minutes, then end. It closes itself.
//
// abort closes any batch. No batch but outage sets the Workers KV marker,
// starts an island connector or stops a Sofia connector, and none moves a
// Protected app (restart group 1-critical or 2-user-facing).

const (
	mtDrillTrial      = "trial"
	mtDrillApp        = "app"
	mtDrillNiceToHave = "nice-to-have"
	mtDrillOutage     = "outage"

	// mtDrillRecordPath holds one key per batch: its last result.
	mtDrillRecordPath = "secret/maintenance-drills"

	// mtTrialLabel replaces a trial Twin's app labels, so no Sofia Service
	// selects it. It keeps island-twin, which the placement step, restart
	// check and the cold-start controller read.
	mtTrialLabel = "island-trial"

	// drill.pass timings.
	mtProtectedEvery = 30 * time.Second
	mtSwitchTimeout  = 60 * time.Second
	// mtCutSeen is how long outage-cut waits for the Precision to go
	// NotReady, which proves the cut holds: its kubelet no longer reaches
	// the API in Sofia.
	mtCutSeen = 3 * time.Minute
	// mtCutGrace is how long past its timer outage-hold waits for the
	// table to go.
	mtCutGrace = 10 * time.Minute
)

// mtDrillAborted is the failure abort adds to the batch's record.
const mtDrillAborted = "the batch was aborted"

// mtDrillLadder is the order of the batches (drill.ladder).
var mtDrillLadder = []string{mtDrillTrial, mtDrillApp, mtDrillNiceToHave, mtDrillOutage}

// mtDrillCloseHint says which verb closes an open batch.
func mtDrillCloseHint(batch string) string {
	switch batch {
	case mtDrillTrial:
		return "`homelab maintenance abort` removes the Twin trials and closes it"
	case mtDrillOutage:
		return "`homelab maintenance end` closes it once the cut is gone, or `homelab maintenance abort`"
	}
	return "`homelab maintenance end` closes it and records its result, or `homelab maintenance abort`"
}

// mtParseDrillArgs reads "trial", "app <ns>...", "nice-to-have" or
// "outage".
func mtParseDrillArgs(args []string) (string, []string, error) {
	if len(args) == 0 {
		return "", nil, fmt.Errorf("maintenance drill: name a batch: %s", strings.Join(mtDrillLadder, ", "))
	}
	batch, rest := args[0], args[1:]
	switch batch {
	case mtDrillApp:
		if len(rest) == 0 {
			return "", nil, fmt.Errorf("maintenance drill app: name at least one namespace")
		}
		seen := map[string]bool{}
		var ns []string
		for _, n := range rest {
			if !mtListLabel().MatchString(n) {
				return "", nil, fmt.Errorf("maintenance drill app: %q is not a namespace name", n)
			}
			if !seen[n] {
				seen[n] = true
				ns = append(ns, n)
			}
		}
		sort.Strings(ns)
		return batch, ns, nil
	case mtDrillTrial, mtDrillNiceToHave, mtDrillOutage:
		if len(rest) > 0 {
			return "", nil, fmt.Errorf("maintenance drill %s: unknown argument %q (it takes no namespaces)", batch, rest[0])
		}
		return batch, nil, nil
	}
	return "", nil, fmt.Errorf("maintenance drill: unknown batch %q; the batches are %s", batch, strings.Join(mtDrillLadder, ", "))
}

// ---- the record ------------------------------------------------------------

// mtDrillRecord is one batch's last result in secret/maintenance-drills.
type mtDrillRecord struct {
	Time       time.Time `json:"time"`
	Result     string    `json:"result"` // "pass" or "fail"
	Failed     []string  `json:"failed,omitempty"`
	Namespaces []string  `json:"namespaces,omitempty"`
	// Skipped are the apps a trial did not try: those that sat it out and
	// those whose trial Twin stayed Pending.
	Skipped []string `json:"skipped,omitempty"`
	// Degraded are the hosts that answered 5xx while their apps lacked an
	// Absent service of their namespace, as "<host>: needs <names>"
	// (gate.absent-degraded).
	Degraded []string `json:"degraded,omitempty"`
}

const (
	mtDrillPass = "pass"
	mtDrillFail = "fail"
)

// mtDrillRecords reads and writes the batches' last results.
type mtDrillRecords interface {
	Read(ctx context.Context) (map[string]mtDrillRecord, error)
	Write(ctx context.Context, batch string, r mtDrillRecord) error
}

// mtVaultDrillRecords keeps each record as JSON under the batch's key, on
// the caller's Vault token.
type mtVaultDrillRecords struct {
	kv   fleetKV
	path string
}

func (v mtVaultDrillRecords) Read(context.Context) (map[string]mtDrillRecord, error) {
	data, _, err := v.kv.Get(v.path)
	if errors.Is(err, errFleetNotFound) {
		return map[string]mtDrillRecord{}, nil
	}
	if err != nil {
		return nil, fmt.Errorf("drill records: vault %s: %w", v.path, err)
	}
	out := map[string]mtDrillRecord{}
	for k, raw := range data {
		var r mtDrillRecord
		if err := json.Unmarshal([]byte(raw), &r); err != nil {
			return nil, fmt.Errorf("drill records: vault %s key %s: %w", v.path, k, err)
		}
		out[k] = r
	}
	return out, nil
}

func (v mtVaultDrillRecords) Write(_ context.Context, batch string, r mtDrillRecord) error {
	data, ver, err := v.kv.Get(v.path)
	switch {
	case errors.Is(err, errFleetNotFound):
		data, ver = map[string]string{}, 0
	case err != nil:
		return fmt.Errorf("drill records: vault %s: %w", v.path, err)
	}
	raw, err := json.Marshal(r)
	if err != nil {
		return err
	}
	next := maps.Clone(data)
	if next == nil {
		next = map[string]string{}
	}
	next[batch] = string(raw)
	if err := v.kv.PutCAS(v.path, next, ver); err != nil {
		return fmt.Errorf("drill records: vault put %s: %w", v.path, err)
	}
	return nil
}

// mtDrillLadderCheck refuses a batch until the last run of the batch
// before it passed (drill.ladder).
func mtDrillLadderCheck(records map[string]mtDrillRecord, batch string) error {
	i := slices.Index(mtDrillLadder, batch)
	if i <= 0 {
		return nil
	}
	prev := mtDrillLadder[i-1]
	r, ok := records[prev]
	switch {
	case !ok:
		return fmt.Errorf("drill %s refused: drill %s has never run; pass `homelab maintenance drill %s` first", batch, prev, prev)
	case r.Result != mtDrillPass:
		return fmt.Errorf("drill %s refused: the last drill %s (%s) did not pass; pass `homelab maintenance drill %s` first", batch, prev, r.Time.UTC().Format(time.RFC3339), prev)
	}
	return nil
}

// ---- the verb --------------------------------------------------------------

// mtDrillRun opens a Drill batch (drill.verb). trial and outage close
// themselves; app and nice-to-have stay open for end.
func mtDrillRun(ctx context.Context, env mtWindowEnv, batch string, namespaces []string) error {
	if env.Drills == nil {
		return errors.New("drill: no drill record store")
	}
	st, err := env.Marker.Read(ctx)
	if err != nil {
		return fmt.Errorf("read the window marker: %w", err)
	}
	if st.VaultActive || st.KVActive {
		if w := st.Window; w != nil && w.Drill != nil && (batch == mtDrillApp || batch == mtDrillNiceToHave) &&
			w.Drill.Batch == batch && (batch != mtDrillApp || slices.Equal(w.Drill.Args, namespaces)) {
			return mtDrillResume(ctx, env, st)
		}
		what := "a maintenance window"
		hint := "run `homelab maintenance end` or `homelab maintenance abort` first"
		if st.Window != nil && st.Window.Drill != nil {
			what = "Drill batch " + st.Window.Drill.Batch
			hint = mtDrillCloseHint(st.Window.Drill.Batch)
		}
		return fmt.Errorf("drill %s refused: %s is open; %s", batch, what, hint)
	}
	records, err := env.Drills.Read(ctx)
	if err != nil {
		return err
	}
	if err := mtDrillLadderCheck(records, batch); err != nil {
		return err
	}
	s := &mtSession{env: env, marker: st, list: env.List}
	s.win = &mtWindow{StartedAt: env.Now().UTC().Truncate(time.Second), ListYAML: string(env.ListYAML),
		Apps: map[string]mtAppState{}, ConnectorReplicas: map[string]int32{}}
	groups := map[string]rsGroup{}
	groupOf := func(ns string) (rsGroup, error) {
		if g, ok := groups[ns]; ok {
			return g, nil
		}
		g, err := s.namespaceGroup(ctx, ns)
		groups[ns] = g
		return g, err
	}
	// drill.protected: a named Protected app is refused before any change
	// and before the plan reads the cluster.
	for _, ns := range namespaces {
		g, err := groupOf(ns)
		if err != nil {
			return err
		}
		if mtProtected(g) {
			return fmt.Errorf("drill app refused: namespace %s is a Protected app (restart group %s); only drill trial and a real window touch it", ns, g)
		}
	}
	if batch == mtDrillOutage {
		if len(s.list.Precision.SofiaNetworks) == 0 {
			return fmt.Errorf("drill outage refused: precision.sofia_networks is empty in %s, so there is nothing to cut", mtListFile)
		}
		if err := s.quietGate(ctx); err != nil {
			return err
		}
	}
	if strings.TrimSpace(s.list.Precision.PlugEntity) == "" {
		return fmt.Errorf("precision.plug_entity is empty in %s: the drill cannot wake the Precision", mtListFile)
	}
	if s.env.Plan == nil {
		return fmt.Errorf("preflight: no plan source")
	}
	rep, err := s.env.Plan(ctx)
	if err != nil {
		return fmt.Errorf("preflight: %w", err)
	}
	moved, skipped, err := mtDrillSelect(rep, batch, namespaces, groupOf)
	if err != nil {
		return err
	}
	var blockers []mtBlocker
	if batch == mtDrillApp || batch == mtDrillNiceToHave {
		moved, skipped, blockers = mtDrillIslandFit(s.list.Precision, rep, batch, moved, skipped)
	} else {
		for _, b := range mtStartBlockers(rep.Blockers, s.list.Precision.Node) {
			// The trial stops no writer and restores nothing over Sofia
			// (drill.trial), so a Stopped-writer blocker is not its concern.
			if batch == mtDrillTrial && mtStoppedWriterBlocker(b) {
				continue
			}
			blockers = append(blockers, b)
		}
	}
	for _, line := range skipped {
		fmt.Fprintf(env.Out, "  skipped %s\n", line)
	}
	if len(blockers) > 0 {
		var lines []string
		for _, b := range blockers {
			lines = append(lines, b.App+": "+b.Reason)
		}
		return fmt.Errorf("preflight: %d blocker(s) for drill %s:\n  %s", len(lines), batch, strings.Join(lines, "\n  "))
	}
	if len(moved) == 0 {
		return fmt.Errorf("drill %s: no Moved app to drill", batch)
	}
	s.moved, s.win.Set = moved, moved
	s.twins = map[string]mtTwin{}
	for _, a := range rep.Apps {
		s.twins[a.Twin.App.key()] = a.Twin
	}
	for _, a := range moved {
		if _, ok := s.twins[a.key()]; !ok {
			return fmt.Errorf("preflight: the plan has no Twin for %s", a.key())
		}
	}
	if err := s.dbPreflight(ctx); err != nil {
		return err
	}
	s.win.Drill = &mtDrill{Batch: batch, Namespaces: mtDrillNamespaces(moved), Args: namespaces, Protected: rep.ProtectedHosts}
	fmt.Fprintf(env.Out, "Opening Drill batch %s at %s: %d Moved apps in %s.\n", batch, s.windowID(), len(moved), strings.Join(s.win.Drill.Namespaces, ", "))
	s.drillBaseline(ctx)
	s.armDrill(ctx)
	switch batch {
	case mtDrillTrial:
		return s.runTrial(ctx)
	case mtDrillOutage:
		return s.runOutage(ctx, env)
	}
	return s.runBatch(ctx)
}

// mtDrillResume runs an open app or nice-to-have batch again: its steps
// skip what is done.
func mtDrillResume(ctx context.Context, env mtWindowEnv, st mtMarkerState) error {
	w := *st.Window
	list, err := parseMtList([]byte(w.ListYAML))
	if err != nil {
		return fmt.Errorf("the open batch's list: %w", err)
	}
	if w.Apps == nil {
		w.Apps = map[string]mtAppState{}
	}
	if w.ConnectorReplicas == nil {
		w.ConnectorReplicas = map[string]int32{}
	}
	s := &mtSession{env: env, marker: st, list: list, win: &w, moved: w.Set}
	if past := s.appsPastTwin(); len(past) > 0 {
		return fmt.Errorf("end has already started to bring back %s; run `homelab maintenance end` to finish it", strings.Join(past, ", "))
	}
	if err := s.loadTwins(ctx); err != nil {
		return err
	}
	fmt.Fprintf(env.Out, "Resuming Drill batch %s opened at %s.\n", w.Drill.Batch, s.windowID())
	s.armDrill(ctx)
	return s.runBatch(ctx)
}

// mtProtected is a Protected app's restart group.
func mtProtected(g rsGroup) bool { return g == rsCritical || g == rsUserFacing }

// namespaceGroup reads a namespace's restart group from its label.
func (s *mtSession) namespaceGroup(ctx context.Context, ns string) (rsGroup, error) {
	n, err := mtGetInto[corev1.Namespace](ctx, s.env.Kube, "", "namespaces", ns)
	if mtIsNotFound(err) {
		return rsNoGroup, fmt.Errorf("namespace %s does not exist", ns)
	}
	if err != nil {
		return rsNoGroup, err
	}
	g, _ := rsParseGroup(n.Labels[rsGroupLabel])
	return g, nil
}

// mtDrillSelect picks a batch's Moved apps from the plan, in start order:
// every app for trial and outage; for app the apps of the named
// namespaces, and for nice-to-have those of every 3-nice-to-have
// namespace, each with its whole Database group (db.group). A group that
// stops or moves a Protected app is refused by app and skipped by
// nice-to-have (drill.protected).
func mtDrillSelect(rep mtCheckReport, batch string, namespaces []string, groupOf func(string) (rsGroup, error)) ([]mtApp, []string, error) {
	all := rep.Set.Moved
	if batch == mtDrillTrial || batch == mtDrillOutage {
		return all, nil, nil
	}
	var want []string // owners, in start order
	for _, a := range all {
		pick := false
		switch batch {
		case mtDrillApp:
			pick = slices.Contains(namespaces, a.Namespace)
		case mtDrillNiceToHave:
			g, err := groupOf(a.Namespace)
			if err != nil {
				return nil, nil, err
			}
			pick = g == rsNiceToHave
		}
		if pick && !slices.Contains(want, a.groupKey()) {
			want = append(want, a.groupKey())
		}
	}
	if batch == mtDrillApp {
		for _, ns := range namespaces {
			if !slices.ContainsFunc(all, func(a mtApp) bool { return a.Namespace == ns }) {
				return nil, nil, fmt.Errorf("drill app: namespace %s moves nothing; `homelab maintenance check` says why", ns)
			}
		}
	}
	var out []mtApp
	var skipped []string
	for _, o := range want {
		var group []mtApp
		touched := map[string]bool{}
		for _, a := range all {
			if a.groupKey() == o {
				group = append(group, a)
				touched[a.Namespace] = true
				for _, ref := range a.Stops {
					ns, _ := mtRefIn(a.Namespace, ref)
					touched[ns] = true
				}
			}
		}
		var bad []string
		for _, ns := range sortedKeys(touched) {
			g, err := groupOf(ns)
			if err != nil {
				return nil, nil, err
			}
			if mtProtected(g) || (batch == mtDrillNiceToHave && g != rsNiceToHave) {
				bad = append(bad, fmt.Sprintf("%s (%s)", ns, g))
			}
		}
		if len(bad) > 0 {
			msg := fmt.Sprintf("the Database group of %s, because it also stops or moves %s", o, strings.Join(bad, ", "))
			if batch == mtDrillApp {
				return nil, nil, fmt.Errorf("drill app refused: %s", msg)
			}
			skipped = append(skipped, msg)
			continue
		}
		out = append(out, group...)
	}
	// Back to start order.
	sort.SliceStable(out, func(i, j int) bool {
		return slices.IndexFunc(all, func(a mtApp) bool { return a.key() == out[i].key() }) <
			slices.IndexFunc(all, func(a mtApp) bool { return a.key() == out[j].key() })
	})
	return out, skipped, nil
}

// mtDrillIslandFit settles what blocks an app or nice-to-have batch. The
// plan's blockers about apps outside the batch do not count; island-proxy
// and the Traefik guards are judged again for the batch alone, because
// the Authentik Twin does not move in such a batch, so a forward-auth app
// cannot pass the local gate. nice-to-have skips such apps with their
// Database group; app refuses them. The database preflight runs again on
// the batch (dbPreflight).
func mtDrillIslandFit(p mtPrecision, rep mtCheckReport, batch string, moved []mtApp, skipped []string) ([]mtApp, []string, []mtBlocker) {
	inBatch := map[string]bool{}
	nsInBatch := map[string]bool{}
	for _, a := range moved {
		inBatch[a.key()] = true
		nsInBatch[a.Namespace] = true
	}
	// dbApps are the Moved apps that take each database to the Island.
	dbApps := map[string][]string{}
	for _, a := range rep.Apps {
		for _, db := range a.Twin.Databases {
			dbApps[db.Name] = append(dbApps[db.Name], a.Twin.App.key())
		}
	}
	var general []mtBlocker
	for _, b := range mtStartBlockers(rep.Blockers, p.Node) {
		r := b.Reason
		if dbs, ok := mtCronJobBlockerDBs(r); ok {
			// A CronJob blocks only a batch that moves a database it writes.
			other, mine := false, false
			for _, db := range dbs {
				for _, k := range dbApps[db] {
					if inBatch[k] {
						mine = true
					} else {
						other = true
					}
				}
			}
			if other && !mine {
				continue
			}
			general = append(general, b)
			continue
		}
		if strings.HasPrefix(r, "island-proxy: ") || strings.HasPrefix(r, "database round trip: ") || strings.HasPrefix(r, "precision.unlisted_probe ") {
			continue
		}
		if i := strings.Index(r, "Moved app of namespace "); i >= 0 {
			ns, _, _ := strings.Cut(r[i+len("Moved app of namespace "):], " ")
			if !nsInBatch[ns] {
				continue
			}
		}
		other, mine := false, false
		for _, a := range rep.Set.Moved {
			if strings.Contains(r, a.key()+":") || strings.Contains(r, a.key()+" ") || b.App == a.key() {
				if inBatch[a.key()] {
					mine = true
				} else {
					other = true
				}
			}
		}
		if other && !mine {
			continue
		}
		general = append(general, b)
	}
	// settle adds the Suspended writers of the final batch: a CronJob that
	// writes a database the batch moves, and that only a Moved app outside
	// the batch suspends, keeps writing in Sofia (move.stopped-writer).
	settle := func(moved []mtApp, fit []mtBlocker) ([]mtApp, []string, []mtBlocker) {
		final := map[string]bool{}
		for _, a := range moved {
			final[a.key()] = true
		}
		out := append(general, fit...)
		for _, w := range rep.Set.Suspended {
			if slices.ContainsFunc(w.Owners, func(o string) bool { return final[o] }) {
				continue
			}
			if slices.ContainsFunc(w.Databases, func(db string) bool {
				return slices.ContainsFunc(dbApps[db], func(k string) bool { return final[k] })
			}) {
				out = append(out, mtCronJobWriterBlocker(w.CronJob, w.Databases))
			}
		}
		return moved, skipped, out
	}
	for {
		var fit []mtBlocker
		fit = append(fit, mtIslandBlockers(p, moved)...)
		fit = append(fit, mtGuardBlockers(moved)...)
		if len(fit) == 0 || batch == mtDrillApp {
			return settle(moved, fit)
		}
		// why holds, per dropped group, the blockers of every app in it.
		why := map[string][]string{}
		for _, b := range fit {
			for _, a := range moved {
				if b.App == a.key() || strings.Contains(b.Reason, a.key()+":") {
					g := a.groupKey()
					if r := strings.TrimPrefix(b.Reason, "island-proxy: "); !slices.Contains(why[g], r) {
						why[g] = append(why[g], r)
					}
				}
			}
		}
		if len(why) == 0 {
			return settle(moved, fit)
		}
		var keep []mtApp
		for _, a := range moved {
			if why[a.groupKey()] == nil {
				keep = append(keep, a)
			}
		}
		for _, g := range sortedKeys(why) {
			skipped = append(skipped, fmt.Sprintf("%s with its Database group: %s", g, strings.Join(why[g], "; ")))
		}
		moved = keep
	}
}

// mtCronJobBlockerDBs are the moved databases an unsuspended CronJob
func mtCronJobBlockerDBs(reason string) ([]string, bool) {
	rest, ok := strings.CutPrefix(reason, "CronJob ")
	if !ok {
		return nil, false
	}
	_, rest, ok = strings.Cut(rest, " writes ")
	if !ok {
		return nil, false
	}
	list, _, ok := strings.Cut(rest, ", which a Moved app takes to the Island")
	if !ok {
		return nil, false
	}
	return strings.Split(list, ", "), true
}

// mtStoppedWriterBlocker is a move.stopped-writer blocker: an unsuspended
// CronJob that writes a moved database, or a staying Deployment whose
// databases the finder cannot read in a namespace with a moved database.
func mtStoppedWriterBlocker(b mtBlocker) bool {
	if _, ok := mtCronJobBlockerDBs(b.Reason); ok {
		return true
	}
	return strings.Contains(b.Reason, "the database finder cannot read what it uses") &&
		strings.Contains(b.Reason, "a Moved app of namespace ")
}

// mtDrillNamespaces are the namespaces a batch moves or stops, sorted:
// the deploy gate refuses these (gate.drill-scoped).
func mtDrillNamespaces(apps []mtApp) []string {
	seen := map[string]bool{}
	for _, a := range apps {
		seen[a.Namespace] = true
		for _, ref := range a.Stops {
			ns, _ := mtRefIn(a.Namespace, ref)
			seen[ns] = true
		}
	}
	return sortedKeys(seen)
}

// quietGate is start.quiet-gate; --despite-users skips it.
func (s *mtSession) quietGate(ctx context.Context) error {
	if s.env.DespiteUsers {
		fmt.Fprintln(s.env.Out, "Quiet gate skipped: --despite-users.")
		return nil
	}
	if s.env.Quiet == nil {
		return errors.New("quiet gate: cannot tell who is online; pass --despite-users to go ahead anyway")
	}
	return s.env.Quiet(ctx)
}

// ---- probes (drill.pass) ---------------------------------------------------

// mtStatusClass is an answer's status class, 2 for 2xx; 0 is no answer.
func mtStatusClass(code int, err error) int {
	if err != nil || code < 100 || code > 599 {
		return 0
	}
	return code / 100
}

func mtClassText(c int) string {
	if c == 0 {
		return "no answer"
	}
	return fmt.Sprintf("%dxx", c)
}

// probe asks a host for "/" through the public edge and returns the
// status class.
func (s *mtSession) probe(ctx context.Context, host string) int {
	code, _, err := s.env.Public(ctx, "https://"+host+"/")
	return mtStatusClass(code, err)
}

// mtAppHosts are the public hosts of apps, sorted.
func mtAppHosts(apps ...mtApp) []string {
	seen := map[string]bool{}
	for _, a := range apps {
		for _, r := range a.Routes {
			if r.Tunnel != "" {
				seen[r.Host] = true
			}
		}
	}
	return sortedKeys(seen)
}

// drillBaseline probes every moved host and every Protected host once,
// before the batch changes anything.
func (s *mtSession) drillBaseline(ctx context.Context) {
	d := s.win.Drill
	d.Baseline = map[string]int{}
	for _, h := range mtUnion(mtAppHosts(s.moved...), d.Protected) {
		d.Baseline[h] = s.probe(ctx, h)
	}
}

// drillSkip notes once an app the batch did not try (a trial's sit-out
// or Pending Twin).
func (s *mtSession) drillSkip(key string) {
	if d := s.win.Drill; d != nil && !slices.Contains(d.Skipped, key) {
		d.Skipped = append(d.Skipped, key)
		sort.Strings(d.Skipped)
	}
}

// drillFail notes a failure of the open batch once.
func (s *mtSession) drillFail(msg string) {
	if d := s.win.Drill; d != nil && !slices.Contains(d.Failed, msg) {
		d.Failed = append(d.Failed, msg)
		fmt.Fprintf(s.env.Out, "  drill: %s\n", msg)
	}
}

// armDrill makes every wait of the session probe the Protected hosts
// every mtProtectedEvery: the poll loops sleep through env.Sleep, and
// record runs after every step. It runs no goroutine, so a fake clock
// drives it.
func (s *mtSession) armDrill(ctx context.Context) {
	if s.win == nil || s.win.Drill == nil || s.armed {
		return
	}
	s.armed = true
	sleep := s.env.Sleep
	s.env.Sleep = func(d time.Duration) {
		sleep(d)
		s.protectedTick(ctx)
	}
}

// protectedTick probes the Protected hosts when mtProtectedEvery has
// passed since the last time. A host whose class drifts from the baseline
// fails the batch, except during outage, which cuts Sofia on purpose.
func (s *mtSession) protectedTick(ctx context.Context) {
	d := s.win.Drill
	if !s.armed || d == nil || d.Batch == mtDrillOutage || len(d.Protected) == 0 {
		return
	}
	now := s.env.Now()
	if !s.drillLast.IsZero() && now.Sub(s.drillLast) < mtProtectedEvery {
		return
	}
	s.drillLast = now
	for _, h := range d.Protected {
		if s.drifted[h] {
			continue
		}
		if c := s.probe(ctx, h); c != d.Baseline[h] {
			if s.drifted == nil {
				s.drifted = map[string]bool{}
			}
			s.drifted[h] = true
			s.drillFail(fmt.Sprintf("Protected host %s answered %s at %s; it answered %s when the batch opened",
				h, mtClassText(c), now.UTC().Format(time.RFC3339), mtClassText(d.Baseline[h])))
		}
	}
}

// settle polls a host every mtPollEvery until its class matches the
// baseline, for mtSwitchTimeout at most, and says what it last answered.
// A host with needs stops at a 5xx too, which its Absent services excuse
// (gate.absent-degraded); the caller tells the two apart.
func (s *mtSession) settle(ctx context.Context, host string, needs []string) (bool, int) {
	want := s.win.Drill.Baseline[host]
	deadline := s.env.Now().Add(mtSwitchTimeout)
	for {
		c := s.probe(ctx, host)
		if c == want || (len(needs) > 0 && c == 5) {
			return c == want, c
		}
		if ctx.Err() != nil || !s.env.Now().Before(deadline) {
			return false, c
		}
		s.env.Sleep(mtPollEvery)
	}
}

// switchProbe runs after an app's twin step: each of its hosts must
// answer as at the baseline within mtSwitchTimeout (drill.pass). A Pending
// Twin is skipped: its host is not switched.
func (s *mtSession) switchProbe(ctx context.Context, app mtApp) error {
	if s.win.Drill == nil {
		return nil
	}
	if ph, err := s.twinPhase(ctx, app, s.twins[app.key()]); err == nil && ph == mtTwinPending {
		return nil
	}
	needs := s.absentNeeds()
	for _, h := range mtAppHosts(app) {
		if ok, c := s.settle(ctx, h, needs[h]); !ok && !s.degraded(h, needs[h], c, mtClassText(c)) {
			s.drillFail(fmt.Sprintf("%s answered %s for %s after the switch of %s; it answered %s when the batch opened",
				h, mtClassText(c), mtSwitchTimeout, app.key(), mtClassText(s.win.Drill.Baseline[h])))
		}
	}
	return nil
}

// withSwitchProbes adds switchProbe to the Check of each twin step. A
// trial-twin step switches no host, so it gets none.
func (s *mtSession) withSwitchProbes(steps []mtStep) []mtStep {
	byKey := map[string]mtApp{}
	for _, a := range s.moved {
		byKey[a.key()] = a
	}
	for i := range steps {
		st := steps[i]
		if st.Name != "twin" {
			continue
		}
		app, check := byKey[st.App], st.Check
		steps[i].Check = func(ctx context.Context) error {
			if check != nil {
				if err := check(ctx); err != nil {
					return err
				}
			}
			return s.switchProbe(ctx, app)
		}
	}
	return steps
}

// closingSteps end every close. A Drill batch's result is recorded
// before closing-clear drops the closing note, so when the Vault write
// fails, the next end or abort finishes from the note and writes it
// again (drill.pass, drill.ladder).
func (s *mtSession) closingSteps() []mtStep {
	var steps []mtStep
	if s.win.Drill != nil {
		steps = append(steps, s.drillRecordStep())
	}
	return append(steps, s.closingClearStep())
}

// drillRecordStep probes every host once more after the batch closed and
// records the result in secret/maintenance-drills. A step error that no
// later run completed fails the batch (StepError).
func (s *mtSession) drillRecordStep() mtStep {
	return mtStep{
		Name: "drill-record",
		Run: func(ctx context.Context) error {
			d := s.win.Drill
			if d.StepError != "" {
				s.drillFail(d.StepError)
			}
			// The apps are back in Sofia, which runs their Absent services:
			// a 5xx is drift again.
			for _, h := range sortedKeys(d.Baseline) {
				if ok, c := s.settle(ctx, h, nil); !ok {
					s.drillFail(fmt.Sprintf("after the batch closed, %s answered %s; it answered %s when the batch opened", h, mtClassText(c), mtClassText(d.Baseline[h])))
				}
			}
			rec := mtDrillRecord{Time: s.env.Now().UTC().Truncate(time.Second), Result: mtDrillPass,
				Failed: d.Failed, Namespaces: d.Namespaces, Skipped: d.Skipped, Degraded: d.Degraded}
			if len(d.Failed) > 0 {
				rec.Result = mtDrillFail
			}
			if s.env.Drills == nil {
				return errors.New("drill: no drill record store")
			}
			if err := s.env.Drills.Write(ctx, d.Batch, rec); err != nil {
				return fmt.Errorf("record the result of drill %s: %w", d.Batch, err)
			}
			return nil
		},
	}
}

// drillVerdict reports a closed batch's recorded result, naming the apps
// it did not try and the hosts that served degraded, and fails when
// anything drifted or failed.
func (s *mtSession) drillVerdict() error {
	d := s.win.Drill
	var notes []string
	if len(d.Skipped) > 0 {
		notes = append(notes, "not tried: "+strings.Join(d.Skipped, ", "))
	}
	if len(d.Degraded) > 0 {
		notes = append(notes, "degraded: "+strings.Join(d.Degraded, "; "))
	}
	var skipped string
	if len(notes) > 0 {
		skipped = " (" + strings.Join(notes, "; ") + ")"
	}
	if len(d.Failed) == 0 {
		fmt.Fprintf(s.env.Out, "Drill %s passed, recorded in %s%s.\n", d.Batch, mtDrillRecordPath, skipped)
		return nil
	}
	return fmt.Errorf("drill %s failed, recorded in %s%s:\n  %s", d.Batch, mtDrillRecordPath, skipped, strings.Join(d.Failed, "\n  "))
}

// saveDrill writes the open batch's progress and failures to Vault.
func (s *mtSession) saveDrill(ctx context.Context) error {
	if s.reached(mtWindowKey, "marker-clear") || !s.marker.VaultActive {
		return nil
	}
	return s.env.Marker.Save(ctx, *s.win)
}

// ---- app and nice-to-have (drill.no-edge) ----------------------------------

// runBatch runs start's window and app steps for the batch, then
// placement and local-gate. It starts no island connector and stops no
// Sofia connector, so Sofia Traefik reaches each Twin through its Service.
func (s *mtSession) runBatch(ctx context.Context) error {
	steps := s.startWindowSteps()
	for _, app := range s.moved {
		steps = append(steps, s.startAppSteps(app)...)
	}
	for _, st := range s.startEdgeSteps() {
		if st.Name == "placement" || st.Name == "local-gate" {
			steps = append(steps, st)
		}
	}
	d := s.win.Drill
	err := mtRunSteps(ctx, s.withSwitchProbes(steps), s.record(ctx), s.env.Out)
	// A step error fails the batch only if it closes before a resumed run
	// completes the steps (drillRecordStep).
	d.StepError = ""
	if err != nil {
		d.StepError = err.Error()
	}
	if serr := s.saveDrill(ctx); serr != nil && err == nil {
		err = serr
	}
	if err != nil {
		return fmt.Errorf("%w; Drill batch %s stays open: run `homelab maintenance drill %s` again to resume it, or %s", err, d.Batch, strings.Join(append([]string{d.Batch}, d.Args...), " "), mtDrillCloseHint(d.Batch))
	}
	if n := len(d.Failed); n > 0 {
		return fmt.Errorf("drill batch %s is open and %d probe(s) failed:\n  %s\nclose it with `homelab maintenance end`, which records the failure", d.Batch, n, strings.Join(d.Failed, "\n  "))
	}
	fmt.Fprintf(s.env.Out, "Drill batch %s is open: its hosts reach the Twins through Sofia Traefik.\n", d.Batch)
	fmt.Fprintf(s.env.Out, "Close it with `homelab maintenance end`, which records its result.\n")
	return nil
}

// ---- Twin trial (drill.trial) ----------------------------------------------

// runTrial opens the Island, gives every Moved app a Twin trial, checks
// them through island-proxy, and closes itself. An app whose trial fails
// is noted and the others go on.
func (s *mtSession) runTrial(ctx context.Context) error {
	if err := mtRunSteps(ctx, s.startWindowSteps(), s.record(ctx), s.env.Out); err != nil {
		s.drillFail("open the Island: " + err.Error())
		return s.closeTrial(ctx)
	}
	// Each namespace's quota is judged once, before the trial adds to it.
	room := map[string]error{}
	for _, app := range s.moved {
		if _, seen := room[app.key()]; !seen {
			maps.Copy(room, s.trialQuotaRoom(ctx, app.Namespace))
		}
	}
	for _, app := range s.moved {
		err := room[app.key()]
		if err == nil {
			err = mtRunSteps(ctx, s.trialAppSteps(app), s.record(ctx), s.env.Out)
		}
		if errors.Is(err, errMtTrialSitOut) {
			fmt.Fprintf(s.env.Out, "  skipped %v\n", err)
			s.drillSkip(app.key())
		} else if err != nil {
			s.drillFail(err.Error())
		}
	}
	gate := mtStep{Name: "local-gate", Run: func(ctx context.Context) error {
		if err := s.localGate(ctx); err != nil {
			s.drillFail("local gate: " + err.Error())
		}
		return nil
	}}
	if err := mtRunSteps(ctx, []mtStep{s.trialWaitStep(), gate}, s.record(ctx), s.env.Out); err != nil {
		s.drillFail(err.Error())
	}
	return s.closeTrial(ctx)
}

// errMtTrialSitOut is an app the trial cannot copy without a change users
// could see; the trial skips it without failing (trial-wait counts it as
// Pending).
var errMtTrialSitOut = errors.New("sits the trial out")

// trialAppSteps copy an app's data while Sofia runs and start its trial
// Twin. Nothing in Sofia is scaled, suspended, relabelled or restored.
func (s *mtSession) trialAppSteps(app mtApp) []mtStep {
	tw := s.twins[app.key()]
	key, ns := app.key(), app.Namespace
	dep, np := mtTrialTwin(tw, s.list.Precision)
	copied := func(ctx context.Context) (bool, error) {
		for _, c := range tw.SecretCopies {
			if gone, err := s.absent(ctx, ns, "secrets", c.Name); err != nil || gone {
				return false, err
			}
		}
		if ok, err := s.islandDBsCopied(ctx, tw.Databases); err != nil || !ok {
			return false, err
		}
		if ok, err := s.pvcCopiesDone(ctx, ns, tw.PVCCopies); err != nil || !ok {
			return false, err
		}
		return s.bucketsCopied(ctx, ns, tw.BucketKeys)
	}
	return []mtStep{
		{
			Name: "trial-copy", App: key,
			Done: copied,
			Run: func(ctx context.Context) error {
				// The sender of a volume that attaches to one node must sit
				// where the app's running pod mounts it. With no such pod (a
				// parked app) it would hold the volume on a node of the
				// scheduler's choice, and the app's next pod could not
				// attach it: such an app sits the trial out.
				senders := map[string]string{}
				for _, c := range tw.PVCCopies {
					orig := strings.TrimSuffix(c.Name, mtTwinSuffix)
					node, err := s.mountingNode(ctx, ns, orig)
					if err != nil {
						return err
					}
					if node == "" {
						pvc, err := mtGetInto[corev1.PersistentVolumeClaim](ctx, s.env.Kube, ns, "persistentvolumeclaims", orig)
						if err != nil {
							return fmt.Errorf("volume %s: %w", orig, err)
						}
						if !slices.Contains(pvc.Spec.AccessModes, corev1.ReadWriteMany) && !slices.Contains(pvc.Spec.AccessModes, corev1.ReadOnlyMany) {
							return fmt.Errorf("%w: volume %s attaches to one node and no running pod mounts it", errMtTrialSitOut, orig)
						}
					}
					senders[orig] = node
				}
				for _, c := range tw.SecretCopies {
					if gone, err := s.absent(ctx, ns, "secrets", c.Name); err != nil {
						return err
					} else if gone {
						if err := mtApply(ctx, s.env.Kube, c); err != nil {
							return err
						}
					}
				}
				for _, db := range tw.Databases {
					if ok, err := s.islandDBsCopied(ctx, []mtDatabase{db}); err != nil {
						return err
					} else if ok {
						continue
					}
					if err := s.copyDB(ctx, app, db, false); err != nil {
						return fmt.Errorf("database %s: %w", db.Name, err)
					}
				}
				for _, c := range tw.PVCCopies {
					if ok, err := s.pvcCopiesDone(ctx, ns, []corev1.PersistentVolumeClaim{c}); err != nil {
						return err
					} else if ok {
						continue
					}
					orig := strings.TrimSuffix(c.Name, mtTwinSuffix)
					if err := s.copyPVCToIsland(ctx, app, c, senders[orig], false); err != nil {
						return fmt.Errorf("volume %s: %w", orig, err)
					}
				}
				for _, k := range tw.BucketKeys {
					if err := s.copyBucketsToIsland(ctx, app, k, false); err != nil {
						return fmt.Errorf("key %s: %w", k.AccessKeyID, err)
					}
				}
				return nil
			},
		},
		{
			// trial-wait waits for every trial Twin at once.
			Name: "trial-twin", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if gone, err := s.absent(ctx, ns, "networkpolicies", np.Name); err != nil || gone {
					return false, err
				}
				if gone, err := s.absent(ctx, ns, "deployments", dep.Name); err != nil || gone {
					return false, err
				}
				return true, nil
			},
			Run: func(ctx context.Context) error {
				if err := mtApply(ctx, s.env.Kube, np); err != nil {
					return err
				}
				return mtApply(ctx, s.env.Kube, dep)
			},
		},
	}
}

// mountingNode is the node of a running pod that mounts claim, "" when no
// pod does.
func (s *mtSession) mountingNode(ctx context.Context, ns, claim string) (string, error) {
	pods, err := mtListInto[corev1.Pod](ctx, s.env.Kube, ns, "pods", "")
	if err != nil {
		return "", err
	}
	for _, p := range pods {
		if p.Status.Phase != corev1.PodRunning || p.Spec.NodeName == "" {
			continue
		}
		for _, v := range p.Spec.Volumes {
			if v.PersistentVolumeClaim != nil && v.PersistentVolumeClaim.ClaimName == claim {
				return p.Spec.NodeName, nil
			}
		}
	}
	return "", nil
}

// trialWaitStep waits up to mtPlacementTimeout for every trial Twin to be
// available or Pending, polling again after a failed read. A Twin still
// starting, or still unreadable, then fails its trial: a
// trial Twin reaches only the Island, so an app that calls an outside
// service as it starts fails here too, which its logs tell apart. Every
// Twin that is not available goes into win.Pending, which the local gate
// skips; so does an app whose trial steps failed. A Pending Twin is no
// failure; the record names it as skipped.
func (s *mtSession) trialWaitStep() mtStep {
	return mtStep{Name: "trial-wait", Run: func(ctx context.Context) error {
		var live []mtApp
		for _, a := range s.moved {
			if s.reached(a.key(), "trial-twin") {
				live = append(live, a)
			}
		}
		deadline := s.env.Now().Add(mtPlacementTimeout)
		var starting, pending []string
		var problems map[string]string
		for {
			// Each poll judges afresh: one failed read is no verdict.
			starting, pending, problems = nil, nil, map[string]string{}
			for _, a := range live {
				ph, err := s.twinPhase(ctx, a, s.twins[a.key()])
				switch {
				case err != nil:
					problems[a.key()] = err.Error()
				case ph == mtTwinStarting:
					starting = append(starting, a.key())
				case ph == mtTwinPending:
					pending = append(pending, a.key())
				}
			}
			if len(starting)+len(problems) == 0 || !s.env.Now().Before(deadline) || ctx.Err() != nil {
				break
			}
			s.env.Sleep(mtPollEvery)
		}
		for _, k := range starting {
			tw := s.twins[k]
			s.drillFail(fmt.Sprintf("%s: trial Twin not available after %s; a trial Twin reaches only the Island, so `kubectl -n %s logs deploy/%s` tells an outside call at start-up from a fault", k, mtPlacementTimeout, tw.App.Namespace, tw.Deployment.Name))
		}
		for _, k := range sortedKeys(problems) {
			s.drillFail(k + ": " + problems[k])
		}
		if len(pending) > 0 {
			fmt.Fprintf(s.env.Out, "  Pending trial Twins: %s\n", strings.Join(pending, ", "))
		}
		for _, k := range pending {
			s.drillSkip(k)
		}
		skip := append(append(append([]string(nil), starting...), pending...), sortedKeys(problems)...)
		for _, a := range s.moved {
			if !s.reached(a.key(), "trial-twin") {
				skip = append(skip, a.key())
			}
		}
		s.win.Pending = mtUnion(s.win.Pending, skip)
		sort.Strings(s.win.Pending)
		return s.saveDrill(ctx)
	}}
}

// trialObjects are everything a trial leaves in Sofia's namespaces: the
// trial Twins, their NetworkPolicies, Secret and PVC copies, and the
// helper pods and Secrets of the copies.
func (s *mtSession) trialObjects() map[string][]mtNamed {
	out := map[string][]mtNamed{}
	add := func(resource, ns, name string) {
		if n := (mtNamed{ns, name}); !slices.Contains(out[resource], n) {
			out[resource] = append(out[resource], n)
		}
	}
	for _, a := range s.moved {
		tw := s.twins[a.key()]
		dep, np := mtTrialTwin(tw, s.list.Precision)
		add("deployments", a.Namespace, dep.Name)
		add("networkpolicies", a.Namespace, np.Name)
		for _, c := range tw.SecretCopies {
			add("secrets", c.Namespace, c.Name)
		}
		for _, db := range tw.Databases {
			add("secrets", a.Namespace, mtDBSecretName(db))
			add("pods", a.Namespace, mtPodName("mt-job-copy-db", db.Name))
		}
		for _, c := range tw.PVCCopies {
			orig := strings.TrimSuffix(c.Name, mtTwinSuffix)
			add("pods", a.Namespace, mtPodName("mt-send", orig))
			add("pods", a.Namespace, mtPodName("mt-recv", orig))
			add("persistentvolumeclaims", a.Namespace, c.Name)
		}
		for _, k := range tw.BucketKeys {
			add("pods", a.Namespace, mtPodName("mt-job-rclone", "sofia", k.AccessKeyID))
		}
	}
	return out
}

// mtTrialTeardownOrder deletes the pods and Twins before the volumes and
// Secrets they mount.
var mtTrialTeardownOrder = []string{"deployments", "pods", "networkpolicies", "persistentvolumeclaims", "secrets"}

// trialCloseSteps remove every trial object and the Island with its data,
// then close as end does.
func (s *mtSession) trialCloseSteps() []mtStep {
	objs := s.trialObjects()
	teardown := mtStep{
		Name: "trial-teardown",
		Done: func(ctx context.Context) (bool, error) {
			for _, r := range mtTrialTeardownOrder {
				if ok, err := s.allAbsent(ctx, r, objs[r]); err != nil || !ok {
					return false, err
				}
			}
			return true, nil
		},
		Run: func(ctx context.Context) error {
			for _, r := range mtTrialTeardownOrder {
				if err := s.deleteNamed(ctx, r, objs[r]); err != nil {
					return err
				}
			}
			return nil
		},
	}
	wipe := mtStep{
		Name: "island-wipe",
		Done: func(ctx context.Context) (bool, error) {
			stamp, err := s.islandStamp(ctx)
			return err == nil && stamp == "", err
		},
		Run: func(ctx context.Context) error {
			_, err := s.nodeRun(ctx, "rm", "-rf", mtIslandRoot)
			return err
		},
	}
	steps := []mtStep{teardown, s.islandDownStep(), wipe, s.markerClearStep()}
	steps = append(steps, s.tailSteps()...)
	return append(steps, s.closingSteps()...)
}

// closeTrial closes a Twin trial and records its result. abort and end
// close an open trial the same way: a trial's island copies must never be
// restored over Sofia.
func (s *mtSession) closeTrial(ctx context.Context) error {
	if err := s.saveDrill(ctx); err != nil {
		return err
	}
	if err := mtRunSteps(ctx, s.trialCloseSteps(), s.record(ctx), s.env.Out); err != nil {
		return fmt.Errorf("%w; run `homelab maintenance abort` to finish closing the Twin trial", err)
	}
	fmt.Fprintln(s.env.Out, "Twin trial closed. The Precision is off.")
	return s.drillVerdict()
}

// mtTrialTwin is a Twin with its app's labels replaced by island-trial, so
// no Sofia Service selects it (drill.trial), and a NetworkPolicy that
// admits only the node IP and other trial Twins and lets it reach only
// those and DNS on the public resolvers. island-proxy reaches it by hostPort, as any Twin.
func mtTrialTwin(tw mtTwin, p mtPrecision) (appsv1.Deployment, networkingv1.NetworkPolicy) {
	app := tw.App
	dep := *tw.Deployment.DeepCopy()
	if dep.Name == "" {
		dep.Name = app.Deployment + mtTwinSuffix
		dep.Namespace = app.Namespace
	}
	labels := func() map[string]string {
		return map[string]string{mtTwinLabel: "true", mtTrialLabel: mtAppLabelValue(app), mtAppLabel: mtAppLabelValue(app), mtManagedByLabel: mtManagedBy}
	}
	dep.Labels = labels()
	dep.Spec.Selector = &metav1.LabelSelector{MatchLabels: map[string]string{mtTrialLabel: mtAppLabelValue(app)}}
	dep.Spec.Template.Labels = labels()
	for _, cs := range [][]corev1.Container{dep.Spec.Template.Spec.InitContainers, dep.Spec.Template.Spec.Containers} {
		for i := range cs {
			cs[i].Resources = mtTrialRequests(cs[i].Resources)
		}
	}

	host := func(ip string) string {
		if a, err := netip.ParseAddr(ip); err == nil && a.Is6() {
			return ip + "/128"
		}
		return ip + "/32"
	}
	// A Twin calls a sibling Twin at the node IP and its hostPort; portmap
	// DNATs that to the sibling's pod IP and keeps the caller's pod IP, so
	// Calico sees pod to pod traffic. The peer admits trial Twins only.
	node := []networkingv1.NetworkPolicyPeer{
		{IPBlock: &networkingv1.IPBlock{CIDR: host(p.NodeIP)}},
		{
			NamespaceSelector: &metav1.LabelSelector{},
			PodSelector: &metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{
				{Key: mtTrialLabel, Operator: metav1.LabelSelectorOpExists},
			}},
		},
	}
	var dns []networkingv1.NetworkPolicyPeer
	for _, r := range p.Resolvers {
		dns = append(dns, networkingv1.NetworkPolicyPeer{IPBlock: &networkingv1.IPBlock{CIDR: host(r)}})
	}
	udp, tcp := corev1.ProtocolUDP, corev1.ProtocolTCP
	port53 := intstr.FromInt32(53)
	np := networkingv1.NetworkPolicy{
		TypeMeta: metav1.TypeMeta{APIVersion: "networking.k8s.io/v1", Kind: "NetworkPolicy"},
		ObjectMeta: metav1.ObjectMeta{Name: app.Deployment + "-island-trial", Namespace: app.Namespace,
			Labels: map[string]string{mtAppLabel: mtAppLabelValue(app), mtManagedByLabel: mtManagedBy}},
		Spec: networkingv1.NetworkPolicySpec{
			PodSelector: metav1.LabelSelector{MatchLabels: map[string]string{mtTrialLabel: mtAppLabelValue(app)}},
			PolicyTypes: []networkingv1.PolicyType{networkingv1.PolicyTypeIngress, networkingv1.PolicyTypeEgress},
			Ingress:     []networkingv1.NetworkPolicyIngressRule{{From: node}},
			Egress: []networkingv1.NetworkPolicyEgressRule{
				{To: node},
				{To: dns, Ports: []networkingv1.NetworkPolicyPort{{Protocol: &udp, Port: &port53}, {Protocol: &tcp, Port: &port53}}},
			},
		},
	}
	return dep, np
}

// mtTrialFloor is what a trial Twin or a trial's helper pod requests: a
// trial checks that the app starts and answers with its data, not where it
// fits, which check's memory sum covers. tier-defaults sets no minimum.
var mtTrialFloor = corev1.ResourceList{
	corev1.ResourceCPU:    resource.MustParse("10m"),
	corev1.ResourceMemory: resource.MustParse("32Mi"),
}

// mtTrialRequests keeps a container's limits and lowers its cpu and memory
// requests to mtTrialFloor, or to a lower request or limit it already has,
// and its ephemeral-storage request to nothing. A trial Twin runs beside
// the Sofia app in its namespace, so what it requests counts against the
// namespace's ResourceQuota (tier-quota), whose requests.cpu and
// requests.memory would otherwise refuse the trial Twin, or a Sofia pod
// while the trial Twin holds the quota (drill.trial). The limits still
// count in full against its limits.memory and pods, so trialQuotaRoom
// sits an app out when they would leave no room for a Sofia pod. An
// extended resource or hugepages keeps its request, which must equal its
// limit.
func mtTrialRequests(r corev1.ResourceRequirements) corev1.ResourceRequirements {
	out := corev1.ResourceRequirements{Limits: r.Limits.DeepCopy(), Requests: r.Requests.DeepCopy(), Claims: r.Claims}
	if out.Requests == nil {
		out.Requests = corev1.ResourceList{}
	}
	for name, floor := range mtTrialFloor {
		q := floor.DeepCopy()
		for _, l := range []corev1.ResourceList{r.Requests, r.Limits} {
			if v, ok := l[name]; ok && v.Cmp(q) < 0 {
				q = v.DeepCopy()
			}
		}
		out.Requests[name] = q
	}
	// A request left out defaults to the limit, so a limited one is 0.
	delete(out.Requests, corev1.ResourceEphemeralStorage)
	if _, ok := r.Limits[corev1.ResourceEphemeralStorage]; ok {
		out.Requests[corev1.ResourceEphemeralStorage] = resource.MustParse("0")
	}
	return out
}

// trialQuotaRoom says, for each Moved app of namespace ns, whether its
// Twin trial fits the namespace's ResourceQuotas: nil, an error that wraps
// errMtTrialSitOut, or an error reading them. A trial Twin and its copy
// helpers run beside the Sofia apps, and their limits count in full
// against tier-quota's limits.memory and pods (drill.trial). Each quota
// keeps room for one more pod of the namespace's largest running Sofia
// Deployment, the pod a rollout, a restart or a Sablier wake adds, and for the largest
// set of copy helpers, which run while the earlier trial Twins hold
// theirs; apps in start order take what is left, and an app whose trial
// Twin does not fit sits the trial out. So the quota never refuses a
// Sofia pod because of the trial.
func (s *mtSession) trialQuotaRoom(ctx context.Context, ns string) map[string]error {
	var apps []mtApp
	for _, a := range s.moved {
		if a.Namespace == ns {
			apps = append(apps, a)
		}
	}
	out := map[string]error{}
	fail := func(err error) map[string]error {
		for _, a := range apps {
			out[a.key()] = fmt.Errorf("%s: trial quota check: %w", a.key(), err)
		}
		return out
	}
	quotas, err := mtListInto[corev1.ResourceQuota](ctx, s.env.Kube, ns, "resourcequotas", "")
	if err != nil {
		return fail(err)
	}
	ranges, err := mtListInto[corev1.LimitRange](ctx, s.env.Kube, ns, "limitranges", "")
	if err != nil {
		return fail(err)
	}
	deps, err := mtListInto[appsv1.Deployment](ctx, s.env.Kube, ns, "deployments", "")
	if err != nil {
		return fail(err)
	}
	def, defReq := corev1.ResourceList{}, corev1.ResourceList{}
	for _, lr := range ranges {
		for _, it := range lr.Spec.Limits {
			if it.Type == corev1.LimitTypeContainer {
				mtAddMissing(def, it.Default)
				mtAddMissing(defReq, it.DefaultRequest)
			}
		}
	}
	// reserve is one more pod of the largest Sofia Deployment and the
	// largest set of copy helpers, per quota key. A Deployment Sablier
	// parks at 0 counts: a visit wakes it during the trial.
	reserve := corev1.ResourceList{}
	for _, d := range deps {
		off := d.Spec.Replicas != nil && *d.Spec.Replicas == 0 && d.Labels[mtSablierEnable] != "true"
		if d.Labels[mtManagedByLabel] == mtManagedBy || off {
			continue
		}
		mtMaxInto(reserve, mtQuotaUsage(d.Spec.Template.Spec, def, defReq))
	}
	helpers := corev1.ResourceList{}
	for _, a := range apps {
		tw := s.twins[a.key()]
		n := 0
		switch {
		case len(tw.PVCCopies) > 0:
			n = 2 // a sender and a receiver
		case len(tw.Databases) > 0 || len(tw.BucketKeys) > 0:
			n = 1
		}
		one := mtQuotaUsage(s.helperPod(a, "mt-quota", mtiJobImage, nil, nil, nil, nil, false, nil).Spec, def, defReq)
		set := corev1.ResourceList{}
		for range n {
			mtAddInto(set, one)
		}
		mtMaxInto(helpers, set)
	}
	mtAddInto(reserve, helpers)
	taken := corev1.ResourceList{}
	for _, a := range apps {
		dep, _ := mtTrialTwin(s.twins[a.key()], s.list.Precision)
		need := mtQuotaUsage(dep.Spec.Template.Spec, def, defReq)
		for _, rq := range quotas {
			hard, used := rq.Status.Hard, rq.Status.Used
			if len(hard) == 0 {
				hard = rq.Spec.Hard
			}
			for _, key := range slices.Sorted(maps.Keys(hard)) {
				n, ok := need[key]
				if !ok || n.IsZero() {
					continue
				}
				free := hard[key].DeepCopy()
				free.Sub(used[key])
				left := free.DeepCopy()
				left.Sub(taken[key])
				left.Sub(reserve[key])
				if left.Cmp(n) < 0 {
					r := reserve[key]
					out[a.key()] = fmt.Errorf("%s %w: ResourceQuota %s/%s has %s %s free; its trial Twin needs %s, and %s stays free for the copy helpers and one more Sofia pod",
						a.key(), errMtTrialSitOut, ns, rq.Name, key, free.String(), n.String(), r.String())
				}
			}
		}
		if out[a.key()] == nil {
			mtAddInto(taken, need)
			out[a.key()] = nil
		}
	}
	return out
}

// mtQuotaUsage is what one pod of spec counts against a ResourceQuota:
// pods, requests.<r> and bare <r>, and limits.<r>, after the defaults a
// LimitRange gives a container that sets no limit (def) or no request and
// no limit (defReq); a request left out with a limit set is the limit.
// Like mtPodRequest it takes the containers' and sidecars' sum, or the
// largest other init container when that is more.
func mtQuotaUsage(spec corev1.PodSpec, def, defReq corev1.ResourceList) corev1.ResourceList {
	of := func(c corev1.Container) (req, lim corev1.ResourceList) {
		req, lim = defReq.DeepCopy(), def.DeepCopy()
		if req == nil {
			req = corev1.ResourceList{}
		}
		if lim == nil {
			lim = corev1.ResourceList{}
		}
		maps.Copy(lim, c.Resources.Limits)
		maps.Copy(req, c.Resources.Limits)
		maps.Copy(req, c.Resources.Requests)
		return req, lim
	}
	total := func(limits bool) corev1.ResourceList {
		pick := func(c corev1.Container) corev1.ResourceList {
			req, lim := of(c)
			if limits {
				return lim
			}
			return req
		}
		sum, maxInit := corev1.ResourceList{}, corev1.ResourceList{}
		for _, c := range spec.Containers {
			mtAddInto(sum, pick(c))
		}
		for _, c := range spec.InitContainers {
			if c.RestartPolicy != nil && *c.RestartPolicy == corev1.ContainerRestartPolicyAlways {
				mtAddInto(sum, pick(c))
			} else {
				mtMaxInto(maxInit, pick(c))
			}
		}
		mtMaxInto(sum, maxInit)
		return sum
	}
	out := corev1.ResourceList{corev1.ResourcePods: resource.MustParse("1")}
	for n, q := range total(false) {
		out[n] = q
		out[corev1.ResourceName("requests."+string(n))] = q
	}
	for n, q := range total(true) {
		out[corev1.ResourceName("limits."+string(n))] = q
	}
	return out
}

// mtAddInto adds l to into, resource by resource.
func mtAddInto(into, l corev1.ResourceList) {
	for n, v := range l {
		q := into[n].DeepCopy()
		q.Add(v)
		into[n] = q
	}
}

// mtMaxInto raises each resource of into to l's where l's is more.
func mtMaxInto(into, l corev1.ResourceList) {
	for n, v := range l {
		if cur, ok := into[n]; !ok || v.Cmp(cur) > 0 {
			into[n] = v.DeepCopy()
		}
	}
}

// mtAddMissing sets the resources of l that into does not have yet.
func mtAddMissing(into, l corev1.ResourceList) {
	for n, v := range l {
		if _, ok := into[n]; !ok {
			into[n] = v.DeepCopy()
		}
	}
}

// ---- outage (drill.outage) -------------------------------------------------

// runOutage runs the full start, cuts the Precision off from Sofia for
// mtCutTTL, probes every host while the cut holds, waits until the cut is
// gone and runs end. A start that fails is aborted. While the cut holds
// the CLI runs nothing on the Precision: its ssh session crosses Sofia.
func (s *mtSession) runOutage(ctx context.Context, env mtWindowEnv) error {
	steps := s.startWindowSteps()
	for _, app := range s.moved {
		steps = append(steps, s.startAppSteps(app)...)
	}
	steps = append(steps, s.startEdgeSteps()...)
	if err := mtRunSteps(ctx, s.withSwitchProbes(steps), s.record(ctx), s.env.Out); err != nil {
		s.drillFail("start: " + err.Error())
		if serr := s.saveDrill(ctx); serr != nil {
			return fmt.Errorf("%w; then saving the batch failed: %v; run `homelab maintenance abort`", err, serr)
		}
		fmt.Fprintf(s.env.Out, "start failed (%v); aborting the outage simulation.\n", err)
		return mtAbort(ctx, env)
	}
	if err := mtRunSteps(ctx, []mtStep{s.outageCutStep()}, s.record(ctx), s.env.Out); err != nil {
		s.drillFail(err.Error())
	}
	if s.win.Drill.CutAt == nil {
		// No timer was armed, so no cut can fire and the Precision stays
		// reachable: close at once; end records the failure.
		if err := s.saveDrill(ctx); err != nil {
			return err
		}
		fmt.Fprintln(s.env.Out, "No cut was armed; closing the window with end.")
		return mtEnd(ctx, env)
	}
	if err := mtRunSteps(ctx, []mtStep{s.outageHoldStep()}, s.record(ctx), s.env.Out); err != nil {
		s.drillFail(err.Error())
		if serr := s.saveDrill(ctx); serr != nil {
			err = fmt.Errorf("%w; then saving the batch failed: %v", err, serr)
		}
		return fmt.Errorf("%w; once ssh to the Precision works and `nft list table inet %s` fails there, run `homelab maintenance end`", err, mtCutTable)
	}
	if err := s.saveDrill(ctx); err != nil {
		return err
	}
	fmt.Fprintln(s.env.Out, "The cut is gone; closing the window with end.")
	return mtEnd(ctx, env)
}

// precisionKeep are the Precision's own addresses inside Sofia's networks,
// which the cut keeps: its confirmed Calico blocks, read right before the
// cut because Calico claims another block when one fills, and the /64 of
// its own IPv6 node address (2001:470:5a7f:8::/64 inside Sofia's /48).
func (s *mtSession) precisionKeep(ctx context.Context) ([]string, error) {
	p := s.list.Precision
	raw, err := s.env.Kube.List(ctx, "", "blockaffinities.crd.projectcalico.org", "")
	if err != nil {
		return nil, fmt.Errorf("read the Calico blocks: %w", err)
	}
	keep, err := mtParseCalicoBlocks(raw, p.Node)
	if err != nil {
		return nil, err
	}
	n, err := mtGetInto[corev1.Node](ctx, s.env.Kube, "", "nodes", p.Node)
	if err != nil {
		return nil, fmt.Errorf("node %s: %w", p.Node, err)
	}
	addrs := []string{n.Annotations["projectcalico.org/IPv4Address"], n.Annotations["projectcalico.org/IPv6Address"]}
	for _, a := range n.Status.Addresses {
		addrs = append(addrs, a.Address)
	}
	return mtUnion(keep, mtOwnInSofia(addrs, p.SofiaNetworks)), nil
}

// mtOwnInSofia are the node's own addresses that lie inside the Sofia
// networks, as a /64 for IPv6 and a /32 for IPv4.
func mtOwnInSofia(addrs, sofia []string) []string {
	var nets []netip.Prefix
	for _, c := range sofia {
		if p, err := netip.ParsePrefix(c); err == nil {
			nets = append(nets, p)
		}
	}
	var out []string
	for _, raw := range addrs {
		ip, _, _ := strings.Cut(raw, "/")
		a, err := netip.ParseAddr(ip)
		if err != nil || !slices.ContainsFunc(nets, func(n netip.Prefix) bool { return n.Contains(a) }) {
			continue
		}
		bits := 32
		if a.Is6() {
			bits = 64
		}
		if p, err := a.Prefix(bits); err == nil && !slices.Contains(out, p.String()) {
			out = append(out, p.String())
		}
	}
	return out
}

// outageCutStep checks the ruleset, arms the timer that removes it, then
// arms the apply, and waits until the Precision drops out of the cluster,
// which proves the cut holds.
func (s *mtSession) outageCutStep() mtStep {
	p := s.list.Precision
	return mtStep{
		Name: "outage-cut",
		Done: func(context.Context) (bool, error) { return s.win.Drill.CutAt != nil, nil },
		Run: func(ctx context.Context) error {
			keep, err := s.precisionKeep(ctx)
			if err != nil {
				return err
			}
			script := mtCutScript(p.SofiaNetworks, keep)
			if _, err := s.nodeRun(ctx, mtCutCheckArgv(script)...); err != nil {
				return fmt.Errorf("nft refused the cut: %w", err)
			}
			if _, err := s.nodeRun(ctx, mtCutExpireArgv()...); err != nil {
				return fmt.Errorf("arm the timer that ends the cut: %w", err)
			}
			at := s.env.Now().UTC()
			s.win.Drill.CutAt = &at
			if err := s.saveDrill(ctx); err != nil {
				return err
			}
			if _, err := s.nodeRun(ctx, mtCutApplyArgv(script)...); err != nil {
				return fmt.Errorf("arm the cut: %w", err)
			}
			fmt.Fprintf(s.env.Out, "  The Precision is cut off from Sofia from %s for %s; keeping %s.\n", at.Add(mtCutDelay).Format(time.RFC3339), mtCutTTL, strings.Join(keep, ", "))
			return nil
		},
		Check: func(ctx context.Context) error {
			err := s.poll(ctx, mtCutSeen, p.Node+" NotReady", func(ctx context.Context) (bool, error) {
				ready, err := s.nodeReady(ctx)
				return !ready, err
			})
			if err != nil {
				return fmt.Errorf("the cut did not take: %w", err)
			}
			return nil
		},
	}
}

// outageHoldStep probes, through the public edge and every
// mtProtectedEvery until the cut's timer fires, each moved host that a
// running Twin serves (gateHosts); each must answer (mtJudge). It probes
// no other host: those stay in Sofia, where the outage Worker serves
// Saved pages. Then it waits until ssh works and the table is gone, then
// until the Precision is Ready.
func (s *mtSession) outageHoldStep() mtStep {
	return mtStep{
		Name: "outage-hold",
		Run: func(ctx context.Context) error {
			d := s.win.Drill
			if d.CutAt == nil {
				return errors.New("no cut was armed")
			}
			until := d.CutAt.Add(mtCutTTL + mtCutDelay)
			moved := map[string][]string{}
			for _, h := range s.gateHosts() {
				moved[h.Host] = h.Needs
			}
			bad := map[string]bool{}
			for s.env.Now().Before(until) {
				if err := ctx.Err(); err != nil {
					return err
				}
				for _, h := range sortedKeys(moved) {
					if bad[h] {
						continue
					}
					code, _, err := s.env.Public(ctx, "https://"+h+"/")
					if s.degraded(h, moved[h], mtStatusClass(code, err), strconv.Itoa(code)) {
						continue
					}
					if msg := mtJudge(mtProbe{what: h + "/", code: code, err: err}); msg != "" {
						bad[h] = true
						s.drillFail("during the cut, " + msg)
					}
				}
				s.env.Sleep(mtProtectedEvery)
			}
			if err := s.saveDrill(ctx); err != nil {
				return err
			}
			err := s.poll(ctx, mtCutGrace, "the cut gone", func(ctx context.Context) (bool, error) {
				_, err := s.nodeRun(ctx, mtCutPresentArgv()...)
				var down *mtNodeUnreachable
				if errors.As(err, &down) {
					return false, nil
				}
				return mtCutAbsent(err)
			})
			if err != nil {
				return err
			}
			return s.poll(ctx, mtReadyTimeout, s.list.Precision.Node+" Ready", s.nodeReady)
		},
	}
}
