package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
)

// mtOpenSession loads the open window's record for end and abort. It
// returns nil when no window is open. An open marker with no record in
// Vault (the Workers KV key alone) is an error: there is nothing to restore,
// and abort is the verb that clears it.
func mtOpenSession(ctx context.Context, env mtWindowEnv) (*mtSession, error) {
	st, err := env.Marker.Read(ctx)
	if err != nil {
		return nil, fmt.Errorf("read the window marker: %w", err)
	}
	if !st.VaultActive && !st.KVActive {
		return nil, nil
	}
	if st.Window == nil {
		return nil, &mtNoRecordError{st}
	}
	w := *st.Window
	if w.Apps == nil {
		w.Apps = map[string]mtAppState{}
	}
	if w.ConnectorReplicas == nil {
		w.ConnectorReplicas = map[string]int32{}
	}
	list, err := parseMtList([]byte(w.ListYAML))
	if err != nil {
		return nil, fmt.Errorf("the window's list: %w", err)
	}
	return &mtSession{env: env, win: &w, list: list, moved: w.Set, marker: st}, nil
}

type mtNoRecordError struct{ st mtMarkerState }

func (e *mtNoRecordError) Error() string {
	return fmt.Sprintf("the marker is set (Vault %t, Workers KV %t) but Vault holds no window record; `homelab maintenance abort` clears the marker", e.st.VaultActive, e.st.KVActive)
}

// mtEnd closes the window (spec 005 end.order, end.restore-parallel,
// db.round-trip, db.group, end.failure-keeps-twin, end.volumes-mirrored,
// wake.plug; design section 7).
func mtEnd(ctx context.Context, env mtWindowEnv) error {
	s, err := mtOpenSession(ctx, env)
	if err != nil {
		return err
	}
	if s == nil {
		return mtFinishTail(ctx, env)
	}
	if err := s.loadTwins(ctx); err != nil {
		return err
	}
	if d := s.win.Drill; d != nil {
		// A Twin trial never restores: its island copies are older than
		// Sofia, which kept serving (drill.trial).
		s.armDrill(ctx)
		if d.Batch == mtDrillTrial {
			fmt.Fprintf(env.Out, "Closing the Twin trial opened at %s.\n", s.windowID())
			return s.closeTrial(ctx)
		}
		fmt.Fprintf(env.Out, "Closing Drill batch %s opened at %s.\n", d.Batch, s.windowID())
	} else {
		fmt.Fprintf(env.Out, "Closing the maintenance window opened at %s.\n", s.windowID())
	}
	// Reverse start order: Authentik comes back last, so sign-in stays on
	// its Twin while the others restore.
	steps := []mtStep{s.connectorsBackStep()}
	for i := len(s.moved) - 1; i >= 0; i-- {
		steps = append(steps, s.endAppSteps(s.moved[i])...)
	}
	steps = append(steps, s.closeSteps()...)
	if err := mtRunSteps(ctx, steps, s.record(ctx), env.Out); err != nil {
		return err
	}
	fmt.Fprintln(env.Out, "Maintenance window closed. "+s.precisionNote())
	if s.win.Drill != nil {
		return s.drillVerdict()
	}
	return nil
}

// closeSteps are end's window-wide steps after the apps: island down,
// marker cleared, Tether resumed, Precision off, a Drill batch recorded,
// closing note cleared.
func (s *mtSession) closeSteps() []mtStep {
	steps := append([]mtStep{s.islandDownStep(), s.markerClearStep()}, s.tailSteps()...)
	return append(steps, s.closingSteps()...)
}

// ---- the tail after the marker ---------------------------------------------

// mtClosingNote keeps, in Vault beside the marker, the record of a window
// whose marker is clear but whose tail (tether-resume, precision-off) has
// not finished. The gate reads only the marker, so the note does not hold
// any stack. end and abort finish the tail when they find it
// (start.resumable).
type mtClosingNote interface {
	Read(ctx context.Context) (*mtWindow, error)
	Write(ctx context.Context, w mtWindow) error
	Clear(ctx context.Context) error
}

// mtClosingKey is the note's key at the marker's Vault path. Marker.Clear
// keeps the keys it does not own, so the note outlives the clear;
// Marker.Save writes only its own keys, so a new window drops it.
const mtClosingKey = "closing"

// mtVaultClosing is the real mtClosingNote, on the caller's Vault token.
type mtVaultClosing struct {
	kv   fleetKV
	path string
}

func (v mtVaultClosing) Read(context.Context) (*mtWindow, error) {
	data, _, err := v.kv.Get(v.path)
	if errors.Is(err, errFleetNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("closing note: vault %s: %w", v.path, err)
	}
	raw := data[mtClosingKey]
	if raw == "" {
		return nil, nil
	}
	var w mtWindow
	if err := json.Unmarshal([]byte(raw), &w); err != nil {
		return nil, fmt.Errorf("closing note: vault %s: %w", v.path, err)
	}
	return &w, nil
}

func (v mtVaultClosing) Write(_ context.Context, w mtWindow) error {
	data, ver, err := v.kv.Get(v.path)
	if err != nil {
		return fmt.Errorf("closing note: vault %s: %w", v.path, err)
	}
	raw, err := json.Marshal(w)
	if err != nil {
		return err
	}
	data[mtClosingKey] = string(raw)
	if err := v.kv.PutCAS(v.path, data, ver); err != nil {
		return fmt.Errorf("closing note: vault put %s: %w", v.path, err)
	}
	return nil
}

func (v mtVaultClosing) Clear(context.Context) error {
	data, ver, err := v.kv.Get(v.path)
	if errors.Is(err, errFleetNotFound) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("closing note: vault %s: %w", v.path, err)
	}
	if _, ok := data[mtClosingKey]; !ok {
		return nil
	}
	delete(data, mtClosingKey)
	if err := v.kv.PutCAS(v.path, data, ver); err != nil {
		return fmt.Errorf("closing note: vault put %s: %w", v.path, err)
	}
	return nil
}

// mtFinishTail runs for end and abort when no window is open. A closing
// note means an earlier run cleared the marker and then stopped before the
// Precision was off: the tail runs again from the note. Otherwise there is
// nothing to do.
func mtFinishTail(ctx context.Context, env mtWindowEnv) error {
	w, err := env.Closing.Read(ctx)
	if err != nil {
		return err
	}
	if w == nil {
		fmt.Fprintln(env.Out, "No maintenance window is open.")
		return nil
	}
	list, err := parseMtList([]byte(w.ListYAML))
	if err != nil {
		return fmt.Errorf("the closing window's list: %w", err)
	}
	if w.Apps == nil {
		w.Apps = map[string]mtAppState{}
	}
	// The marker is clear, so progress stays in memory (record) and the
	// tail treats the Tether as paused.
	if a := w.Apps[mtWindowKey]; mtStepIndex(mtWindowOrder, a.Reached) < mtStepIndex(mtWindowOrder, "marker-clear") {
		a.Reached = "marker-clear"
		w.Apps[mtWindowKey] = a
	}
	s := &mtSession{env: env, win: w, list: list, moved: w.Set}
	fmt.Fprintf(env.Out, "Finishing the maintenance window opened at %s: its marker is clear, and the Precision is not off yet.\n", s.windowID())
	steps := append(s.tailSteps(), s.closingSteps()...)
	if err := mtRunSteps(ctx, steps, s.record(ctx), env.Out); err != nil {
		return err
	}
	fmt.Fprintln(env.Out, "Maintenance window closed. "+s.precisionNote())
	if w.Drill != nil {
		return s.drillVerdict()
	}
	return nil
}

// closingClearStep drops the closing note once precision-off is done.
func (s *mtSession) closingClearStep() mtStep {
	return mtStep{
		Name: "closing-clear",
		Done: func(ctx context.Context) (bool, error) {
			w, err := s.env.Closing.Read(ctx)
			return w == nil, err
		},
		Run: s.env.Closing.Clear,
	}
}

// ---- window-wide -----------------------------------------------------------

func (s *mtSession) connectorNames() []string {
	var names []string
	for _, t := range s.usedTunnels() {
		names = append(names, mtIslandConnectorName(t))
	}
	return names
}

// connectorsBackStep scales the Sofia connectors back to their recorded
// replicas, then removes the island connectors. island-proxy stays: its
// sibling listeners serve the Twins until each one goes down.
func (s *mtSession) connectorsBackStep() mtStep {
	return mtStep{
		Name: "connectors-back",
		Done: func(ctx context.Context) (bool, error) {
			for name, want := range s.win.ConnectorReplicas {
				t, err := s.tunnel(name)
				if err != nil {
					return false, err
				}
				if ok, err := s.deploymentAt(ctx, t.Namespace, t.Deployment, want); err != nil || !ok {
					return false, err
				}
			}
			for _, p := range s.connectorNames() {
				if gone, err := s.absent(ctx, mtIslandNamespace, "pods", p); err != nil || !gone {
					return false, err
				}
			}
			return true, nil
		},
		Run: func(ctx context.Context) error {
			for _, name := range s.usedTunnels() {
				want, ok := s.win.ConnectorReplicas[name]
				if !ok {
					continue // never scaled down
				}
				t, err := s.tunnel(name)
				if err != nil {
					return err
				}
				if err := s.scaleAndWait(ctx, t.Namespace, t.Deployment, want); err != nil {
					return err
				}
			}
			pods := s.connectorNames()
			if err := s.deleteAll(ctx, mtIslandNamespace, "pods", pods...); err != nil {
				return err
			}
			return s.deleteAll(ctx, mtIslandNamespace, "secrets", pods...)
		},
	}
}

// mtIslandServicePods are the Island pods besides the connectors.
var mtIslandServicePods = []string{mtIslandPostgresName, mtIslandGarageName, mtIslandRedisName, mtIslandProxyName}

// islandDownStep deletes island-postgres, island-garage, island-redis and
// island-proxy, with their ConfigMaps and Secrets, island-proxy-auth among them. The hostPath data stays
// until the next start or purge (purge.explicit).
func (s *mtSession) islandDownStep() mtStep {
	return mtStep{
		Name: "island-down",
		Done: func(ctx context.Context) (bool, error) {
			for _, p := range mtIslandServicePods {
				if gone, err := s.absent(ctx, mtIslandNamespace, "pods", p); err != nil || !gone {
					return false, err
				}
			}
			return true, nil
		},
		Run: func(ctx context.Context) error {
			if err := s.deleteAll(ctx, mtIslandNamespace, "pods", mtIslandServicePods...); err != nil {
				return err
			}
			if err := s.deleteAll(ctx, mtIslandNamespace, "configmaps", mtIslandPostgresName, mtIslandGarageName, mtIslandProxyName); err != nil {
				return err
			}
			return s.deleteAll(ctx, mtIslandNamespace, "secrets", mtIslandGarageName, mtIslandRedisName, mtIslandProxyAuth)
		},
	}
}

// markerClearStep clears Vault and Workers KV after every app is back
// (marker.set: "end MUST clear both last" of the cluster changes). It
// writes the closing note first, so a run that stops later in the tail
// can be finished by the next end. A Drill batch other than outage set
// Vault alone, so it clears Vault alone and sends nothing to Cloudflare
// (drill.no-edge).
func (s *mtSession) markerClearStep() mtStep {
	return mtStep{
		Name: "marker-clear",
		Done: func(context.Context) (bool, error) {
			if s.vaultOnlyMarker() {
				return !s.marker.VaultActive, nil
			}
			return !s.marker.VaultActive && !s.marker.KVActive, nil
		},
		Run: func(ctx context.Context) error {
			if err := s.env.Closing.Write(ctx, *s.win); err != nil {
				return err
			}
			if s.vaultOnlyMarker() {
				if err := s.env.Marker.ClearVault(ctx); err != nil {
					return err
				}
				s.marker.VaultActive = false
				return nil
			}
			if err := s.env.Marker.Clear(ctx); err != nil {
				return err
			}
			s.marker.VaultActive, s.marker.KVActive = false, false
			return nil
		},
	}
}

// tailSteps resume the Tether, shut the Precision down and only then switch
// its plug off (wake.plug). They run after the marker is clear; the closing
// note lets end run them again.
func (s *mtSession) tailSteps() []mtStep {
	plugOff := s.plugOff
	return []mtStep{
		{
			Name: "tether-resume",
			Done: func(ctx context.Context) (bool, error) {
				if !s.reached(mtWindowKey, "tether-pause") {
					return true, nil // never paused
				}
				// A Precision with its plug off is down. The timer is still
				// enabled, so it starts at the next boot. An HA error falls
				// through: precision-off reports it.
				if off, err := plugOff(ctx); err == nil && off {
					return true, nil
				}
				return s.tetherActive(ctx)
			},
			Run: func(ctx context.Context) error {
				if _, err := s.nodeRun(ctx, "systemctl", "start", mtTetherTimer); err != nil {
					return fmt.Errorf("%w; the marker is already clear: run `homelab maintenance end` again to resume the Tether and shut the Precision down", err)
				}
				return nil
			},
			Check: func(ctx context.Context) error {
				if active, err := s.tetherActive(ctx); err != nil || !active {
					return fmt.Errorf("%s is not active (err %v)", mtTetherTimer, err)
				}
				return nil
			},
		},
		{
			Name: "precision-off",
			Done: plugOff,
			// A T3 turn running on the Precision keeps it on: its agents
			// switch it off with `homelab precision off` when they are done.
			Run: func(ctx context.Context) error {
				turns, err := mtT3Turns(ctx, s.env.Node, s.env.List.Precision.AgentUser)
				if err != nil {
					return fmt.Errorf("could not tell whether a T3 turn is running on the Precision, so it stays on: %w; run `homelab maintenance end` again", err)
				}
				if len(turns) > 0 {
					s.keptOn = turns
					fmt.Fprintf(s.env.Out, "  T3 turns are running on the Precision (%s): it stays on for its agents, who switch it off with `homelab precision off`.\n", strings.Join(turns, ", "))
					return nil
				}
				return s.powerOff(ctx, "`homelab maintenance end`")
			},
			Check: func(ctx context.Context) error {
				if s.keptOn != nil {
					return nil
				}
				return s.plugOffCheck(ctx, "`homelab maintenance end`")
			},
		},
	}
}

// powerOff shuts the Precision down and only then switches its plug off
// (wake.plug). again is the command to run again after a failure.
func (s *mtSession) powerOff(ctx context.Context, again string) error {
	p := s.list.Precision
	// ssh drops as the box goes down, so the answer is not checked; the
	// wait below is.
	_, _ = s.nodeRun(ctx, "systemctl", "poweroff")
	if err := s.poll(ctx, mtPowerTimeout, p.Node+" to stop", s.precisionDown); err != nil {
		return fmt.Errorf("%w; the plug stays on: run %s again, or shut the Precision down and switch %s off by hand", err, again, p.PlugEntity)
	}
	s.env.Sleep(mtPowerOffGrace)
	return s.env.HA.Call(ctx, "switch.turn_off", p.PlugEntity)
}

// plugOffCheck waits for HA to report the plug off. HA reports the switch's
// new state a few seconds late, so a single read right after turn_off can
// still say "on" (wake.plug).
func (s *mtSession) plugOffCheck(ctx context.Context, again string) error {
	p := s.list.Precision
	if err := s.poll(ctx, mtPlugOffTimeout, p.PlugEntity+" off", s.plugOff); err != nil {
		return fmt.Errorf("%w; switch %s off by hand, then run %s again", err, p.PlugEntity, again)
	}
	return nil
}

// plugOff says whether HA reports the Precision's plug off.
func (s *mtSession) plugOff(ctx context.Context) (bool, error) {
	st, err := s.env.HA.State(ctx, s.list.Precision.PlugEntity)
	return err == nil && st == "off", err
}

// precisionNote ends a window verb's last line: whether the Precision is
// off or was kept on for T3 turns.
func (s *mtSession) precisionNote() string {
	if s.keptOn != nil {
		return "The Precision stays on for its T3 agents."
	}
	return "The Precision is off."
}

// mtPlugOffTimeout is how long precision-off waits for HA to report the
// plug off.
const mtPlugOffTimeout = time.Minute

// precisionDown is true once ssh cannot reach the Precision or the node is
// NotReady. A command that fails on a reachable box (sudo asking for a
// password) does not count: the plug must not cut a running machine.
func (s *mtSession) precisionDown(ctx context.Context) (bool, error) {
	var unreachable *mtNodeUnreachable
	if _, err := s.nodeRun(ctx, "true"); errors.As(err, &unreachable) {
		return true, nil
	}
	ready, err := s.nodeReady(ctx)
	return !ready, err
}

// ---- per app ---------------------------------------------------------------

func (s *mtSession) restoreComment() string { return "homelab-maintenance restore " + s.windowID() }

func (s *mtSession) endAppSteps(app mtApp) []mtStep {
	tw := s.twins[app.key()]
	key, ns := app.key(), app.Namespace
	twin := tw.Deployment.Name
	dbs := s.groupDatabases(app)
	keep := func(run func(context.Context) error) func(context.Context) error {
		return func(ctx context.Context) error {
			if err := run(ctx); err != nil {
				return s.keepTwin(ctx, app, tw, err)
			}
			return nil
		}
	}
	steps := []mtStep{
		{
			Name: "twin-down", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if gone, err := s.absent(ctx, ns, "deployments", twin); err != nil || gone {
					return gone, err
				}
				return s.deploymentAt(ctx, ns, twin, 0)
			},
			Run: func(ctx context.Context) error { return s.scaleAndWait(ctx, ns, twin, 0) },
		},
	}
	// A member's databases come back with its owner's restore-db, which
	// runs after every member's Twin is down (db.group).
	if !app.dbMember() {
		steps = append(steps, mtStep{
			Name: "restore-db", App: key,
			Done: func(ctx context.Context) (bool, error) {
				for _, g := range dbs {
					if need, err := s.dbNeedsRestore(ctx, g.DB); err != nil || need {
						return false, err
					}
				}
				return true, nil
			},
			Run: keep(func(ctx context.Context) error {
				for _, g := range dbs {
					need, err := s.dbNeedsRestore(ctx, g.DB)
					if err != nil {
						return err
					}
					if need {
						if err := s.restoreDB(ctx, g.App, g.DB); err != nil {
							return fmt.Errorf("database %s: %w", g.DB.Name, err)
						}
					}
				}
				return nil
			}),
		})
	}
	return append(steps, []mtStep{
		{
			Name: "restore-pvc", App: key,
			// Done reads live state only: Reached may be past this step
			// from an earlier pass that keepTwin sent back.
			Done: func(ctx context.Context) (bool, error) {
				todo, err := s.copiedPVCs(ctx, ns, tw.PVCCopies)
				return len(todo) == 0, err
			},
			Run: keep(func(ctx context.Context) error {
				todo, err := s.copiedPVCs(ctx, ns, tw.PVCCopies)
				if err != nil {
					return err
				}
				for _, c := range todo {
					orig := strings.TrimSuffix(c.Name, mtTwinSuffix)
					sender, receiver, err := s.holderPods(ctx, app, orig, true, "")
					if err != nil {
						return err
					}
					if err := s.copyPVC(ctx, ns, sender, receiver, true, true); err != nil {
						return fmt.Errorf("volume %s: %w", orig, err)
					}
					if err := s.deleteAll(ctx, ns, "pods", sender, receiver); err != nil {
						return err
					}
				}
				return nil
			}),
		},
		{
			Name: "restore-buckets", App: key,
			Done: func(ctx context.Context) (bool, error) {
				todo, err := s.copiedKeys(ctx, ns, tw.BucketKeys)
				return len(todo) == 0, err
			},
			Run: keep(func(ctx context.Context) error {
				todo, err := s.copiedKeys(ctx, ns, tw.BucketKeys)
				if err != nil {
					return err
				}
				for _, k := range todo {
					buckets, err := s.env.Buckets(ctx, k.AccessKeyID)
					if err != nil {
						return err
					}
					if err := s.mirrorBuckets(ctx, app, k, buckets, "island", "sofia", true); err != nil {
						return fmt.Errorf("key %s: %w", k.AccessKeyID, err)
					}
				}
				return nil
			}),
		},
		{
			Name: "cleanup-app", App: key,
			Done: func(ctx context.Context) (bool, error) { return s.appCleaned(ctx, app, tw) },
			Run:  func(ctx context.Context) error { return s.cleanupApp(ctx, app, tw) },
		},
	}...)
}

// dbNeedsRestore: the island holds a finished copy (its comment) and Sofia
// does not hold this window's restore yet. A database never copied has
// nothing to bring back.
func (s *mtSession) dbNeedsRestore(ctx context.Context, db mtDatabase) (bool, error) {
	out, err := s.sofiaSQL(ctx, "postgres", mtCommentSQL(db.Name))
	if err != nil {
		return false, err
	}
	if strings.TrimSpace(out) == s.restoreComment() {
		return false, nil
	}
	return s.islandDBsCopied(ctx, []mtDatabase{db})
}

// copiedPVCs are the PVC copies that start finished filling. Only those
// are mirrored back: a partial copy must never overwrite Sofia.
func (s *mtSession) copiedPVCs(ctx context.Context, ns string, copies []corev1.PersistentVolumeClaim) ([]corev1.PersistentVolumeClaim, error) {
	var out []corev1.PersistentVolumeClaim
	for _, c := range copies {
		ok, err := s.pvcCopiesDone(ctx, ns, []corev1.PersistentVolumeClaim{c})
		if err != nil {
			return nil, err
		}
		if ok {
			out = append(out, c)
		}
	}
	return out, nil
}

// copiedKeys are the bucket keys whose buckets start finished mirroring.
func (s *mtSession) copiedKeys(ctx context.Context, ns string, keys []mtBucketKey) ([]mtBucketKey, error) {
	var out []mtBucketKey
	for _, k := range keys {
		ok, err := s.bucketsCopied(ctx, ns, []mtBucketKey{k})
		if err != nil {
			return nil, err
		}
		if ok {
			out = append(out, k)
		}
	}
	return out, nil
}

// restoreDB restores the island database into <db>_restore on Sofia with
// 4 parallel jobs from the dump file, compares row counts, then swaps the
// two with connections blocked (end.restore-parallel). The frame goes in
// before the data (db.round-trip). No transaction wraps the restore: it
// fills a database nothing else uses, and a failure drops it (keepTwin).
// The old database stays under the name prewindowName picks until purge.
func (s *mtSession) restoreDB(ctx context.Context, app mtApp, db mtDatabase) error {
	restore := db.Name + "_restore"
	prewindow, err := s.prewindowName(ctx, db.Name)
	if err != nil {
		return err
	}
	if _, err := s.sofiaSQL(ctx, "postgres", fmt.Sprintf("DROP DATABASE IF EXISTS %s WITH (FORCE);\nCREATE DATABASE %s OWNER %s;\n",
		mtIdent(restore), mtIdent(restore), mtIdent(db.Owner))); err != nil {
		return err
	}
	// The island role has the password of the Secret copy; Sofia's may have
	// rotated during the window, so the restore uses the live Secret.
	src, err := s.dbPassword(ctx, app.Namespace, db, true)
	if err != nil {
		return err
	}
	dst, err := s.dbPassword(ctx, app.Namespace, db, false)
	if err != nil {
		return err
	}
	frameOut, err := s.islandSQL(ctx, db.Name, mtDBFrameSQL(db.Owner))
	if err != nil {
		return err
	}
	frame, err := mtParseDBFrame(frameOut)
	if err != nil {
		return err
	}
	if err := s.applyFrame(ctx, s.sofiaSQL, frame, restore); err != nil {
		return err
	}
	image, err := s.postgresImage(ctx)
	if err != nil {
		return err
	}
	script := mtDumpRestoreScript(s.list.Precision.NodeIP, mtSofiaPGHost, db.Owner, db.Name, restore, mtRestoreJobs)
	if err := s.runDBJob(ctx, app, db, mtPodName("mt-job-restore-db", db.Name), image, script, src, dst); err != nil {
		return err
	}
	from, err := s.islandSQL(ctx, db.Name, mtCountsSQL)
	if err != nil {
		return err
	}
	to, err := s.sofiaSQL(ctx, restore, mtCountsSQL)
	if err != nil {
		return err
	}
	if err := mtCompareCounts(mtParseCounts(from), mtParseCounts(to)); err != nil {
		return err
	}
	if _, err := s.sofiaSQL(ctx, "postgres", mtSwapSQL(db.Name, restore, prewindow, s.restoreComment())); err != nil {
		return err
	}
	out, err := s.sofiaSQL(ctx, "postgres", mtCommentSQL(db.Name))
	if err != nil {
		return err
	}
	if strings.TrimSpace(out) != s.restoreComment() {
		return fmt.Errorf("after the swap %s lacks the restore comment", db.Name)
	}
	return nil
}

// mtRestoreJobs are end's pg_restore flags: 4 parallel jobs, which need
// the dump as a file. One transaction took 5 min 44 s for Authentik in the
// first drill.
const mtRestoreJobs = "-j 4 "

// mtPGNameMax is the longest name PostgreSQL keeps; it cuts longer ones.
const mtPGNameMax = 63

// prewindowName picks a free name for the Sofia database a swap replaces:
// <db>_prewindow_<YYYYMMDD>t<HHMMSS> from the time of the restore, then _2,
// _3 and on while a name is taken. Two windows on one day, or a second
// restore in one window after keepTwin, each keep their own copy, and the
// rename never meets a name that exists.
func (s *mtSession) prewindowName(ctx context.Context, db string) (string, error) {
	base := db + "_prewindow_" + s.env.Now().UTC().Format("20060102t150405")
	if len(base)+3 > mtPGNameMax || len(db+"_restore") > mtPGNameMax {
		return "", fmt.Errorf("database name %s is too long for its restore and prewindow copies (PostgreSQL keeps %d bytes)", db, mtPGNameMax)
	}
	out, err := s.sofiaSQL(ctx, "postgres", fmt.Sprintf("SELECT datname FROM pg_database WHERE starts_with(datname, %s) ORDER BY 1;\n", mtLit(base)))
	if err != nil {
		return "", err
	}
	taken := map[string]bool{}
	for _, n := range strings.Fields(out) {
		taken[n] = true
	}
	name := base
	for i := 2; taken[name]; i++ {
		name = fmt.Sprintf("%s_%d", base, i)
	}
	if len(name) > mtPGNameMax {
		return "", fmt.Errorf("no free prewindow name for %s under %d bytes", db, mtPGNameMax)
	}
	return name, nil
}

// mtSwapSQL blocks new connections to both databases, ends the sessions
// (the CNPG exporter connects to every database), and renames them in one
// transaction. psql reads it from stdin, one statement at a time.
func mtSwapSQL(db, restore, prewindow, comment string) string {
	return fmt.Sprintf(`ALTER DATABASE %[1]s ALLOW_CONNECTIONS false;
ALTER DATABASE %[2]s ALLOW_CONNECTIONS false;
SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE datname IN (%[4]s, %[5]s) AND pid <> pg_backend_pid();
BEGIN;
ALTER DATABASE %[1]s RENAME TO %[3]s;
ALTER DATABASE %[2]s RENAME TO %[1]s;
ALTER DATABASE %[1]s ALLOW_CONNECTIONS true;
COMMENT ON DATABASE %[1]s IS %[6]s;
COMMIT;
`, mtIdent(db), mtIdent(restore), mtIdent(prewindow), mtLit(db), mtLit(restore), mtLit(comment))
}

// keepTwin is end.failure-keeps-twin: drop the restore database, let the
// Sofia database take connections again, scale the twin back up, keep the
// island data and stop with the cause.
//
// Once the twin is up it takes writes again, so whatever end already brought
// back to Sofia for this app is stale. Before the twin comes up, keepTwin
// clears this window's restore comment on Sofia and moves the app's progress
// back to "twin", so the next end copies the database, volumes and buckets
// again. If either fails, the twin stays down: a stale restore marked as
// done would lose the writes the twin takes.
func (s *mtSession) keepTwin(ctx context.Context, app mtApp, tw mtTwin, cause error) error {
	var problems, blockers []string
	for _, db := range mtGroupDBList(s.groupDatabases(app)) {
		sql := fmt.Sprintf("DROP DATABASE IF EXISTS %s WITH (FORCE);\nSELECT format('ALTER DATABASE %%I ALLOW_CONNECTIONS true', datname) FROM pg_database WHERE datname = %s\n\\gexec\n",
			mtIdent(db.Name+"_restore"), mtLit(db.Name))
		if _, err := s.sofiaSQL(ctx, "postgres", sql); err != nil {
			problems = append(problems, fmt.Sprintf("drop %s_restore: %v", db.Name, err))
		}
		if _, err := s.sofiaSQL(ctx, "postgres", mtUncommentSQL(db.Name, s.restoreComment())); err != nil {
			blockers = append(blockers, fmt.Sprintf("clear the restore comment of %s: %v", db.Name, err))
		}
	}
	if err := s.updateApp(ctx, app.key(), func(a *mtAppState) { a.Reached = "twin" }); err != nil {
		blockers = append(blockers, fmt.Sprintf("move the progress of %s back to twin: %v", app.key(), err))
	}
	if len(blockers) > 0 {
		problems = append(problems, blockers...)
		return fmt.Errorf("%w; the twin of %s stays down, because the restore could not be marked stale: %s", cause, app.key(), strings.Join(problems, "; "))
	}
	if err := s.scaleAndWait(ctx, app.Namespace, tw.Deployment.Name, 1); err != nil {
		problems = append(problems, fmt.Sprintf("scale the twin back up: %v", err))
	}
	if len(problems) > 0 {
		return fmt.Errorf("%w; then keeping the twin failed too: %s", cause, strings.Join(problems, "; "))
	}
	return fmt.Errorf("%w; the twin serves %s again and the island data stays: fix the cause, then run `homelab maintenance end` again", cause, app.key())
}

// mtUncommentSQL clears db's comment when it is this window's restore
// comment, so dbNeedsRestore asks for the restore again.
func mtUncommentSQL(db, comment string) string {
	return fmt.Sprintf("SELECT format('COMMENT ON DATABASE %%I IS NULL', datname) FROM pg_database WHERE datname = %s AND shobj_description(oid, 'pg_database') = %s\n\\gexec\n",
		mtLit(db), mtLit(comment))
}

// appCleaned: the twin and its copies are gone, Sofia runs at its recorded
// replicas and the recorded CronJobs run again.
func (s *mtSession) appCleaned(ctx context.Context, app mtApp, tw mtTwin) (bool, error) {
	ns := app.Namespace
	checks := map[string][]mtNamed{"deployments": {{ns, tw.Deployment.Name}}}
	if tw.NetworkPolicy.Name != "" {
		checks["networkpolicies"] = []mtNamed{{ns, tw.NetworkPolicy.Name}}
	}
	_, jobSecrets := s.jobObjects(app, "")
	checks["secrets"] = append(jobSecrets, s.secretCopiesOf(app)...)
	for _, c := range tw.PVCCopies {
		checks["persistentvolumeclaims"] = append(checks["persistentvolumeclaims"], mtNamed{ns, c.Name})
	}
	for _, resource := range slices.Sorted(maps.Keys(checks)) {
		if ok, err := s.allAbsent(ctx, resource, checks[resource]); err != nil || !ok {
			return false, err
		}
	}
	return s.sofiaBack(ctx, app)
}

// sofiaBack: Sofia runs at its recorded replicas (if any were recorded),
// with every Deployment the app stopped for its group, Sablier manages
// them again if start turned that off, and no recorded CronJob is
// suspended. A group member records nothing: its owner brings it back.
func (s *mtSession) sofiaBack(ctx context.Context, app mtApp) (bool, error) {
	st := s.win.Apps[app.key()]
	if st.Recorded {
		if ok, err := s.deploymentAt(ctx, app.Namespace, app.Deployment, st.Replicas); err != nil || !ok {
			return false, err
		}
	}
	for _, ref := range slices.Sorted(maps.Keys(st.Stopped)) {
		ns, name := mtRefIn(app.Namespace, ref)
		if ok, err := s.deploymentAt(ctx, ns, name, st.Stopped[ref]); err != nil || !ok {
			return false, err
		}
	}
	sablier := st.StoppedSablier
	if st.Sablier {
		sablier = append([]string{app.Deployment}, sablier...)
	}
	for _, ref := range sablier {
		ns, name := mtRefIn(app.Namespace, ref)
		d, err := s.deployment(ctx, ns, name)
		if err != nil {
			return false, err
		}
		if d.Labels[mtSablierEnable] != "true" {
			return false, nil
		}
	}
	for _, ref := range st.CronJobs {
		ns, name := mtRefIn(app.Namespace, ref)
		cj, err := s.cronJob(ctx, ns, name)
		if err != nil {
			return false, err
		}
		if cj.Spec.Suspend != nil && *cj.Spec.Suspend {
			return false, nil
		}
	}
	return true, nil
}

// bringSofiaBack scales Sofia to its recorded replicas, 0 included, then
// the Deployments it stopped for its group, gives them back to Sablier
// and resumes the recorded CronJobs.
func (s *mtSession) bringSofiaBack(ctx context.Context, app mtApp) error {
	st := s.win.Apps[app.key()]
	if st.Recorded {
		if err := s.scaleAndWait(ctx, app.Namespace, app.Deployment, st.Replicas); err != nil {
			return err
		}
	}
	for _, ref := range slices.Sorted(maps.Keys(st.Stopped)) {
		ns, name := mtRefIn(app.Namespace, ref)
		if err := s.scaleAndWait(ctx, ns, name, st.Stopped[ref]); err != nil {
			return err
		}
	}
	sablier := st.StoppedSablier
	if st.Sablier {
		sablier = append([]string{app.Deployment}, sablier...)
	}
	for _, ref := range sablier {
		ns, name := mtRefIn(app.Namespace, ref)
		if err := s.env.Kube.Patch(ctx, ns, "deployments", name, mtLabelPatch(mtSablierEnable, "true")); err != nil {
			return err
		}
	}
	for _, ref := range st.CronJobs {
		ns, name := mtRefIn(app.Namespace, ref)
		if err := s.env.Kube.Patch(ctx, ns, "cronjobs", name, mtSuspendPatch(false)); err != nil {
			return err
		}
	}
	return nil
}

func (s *mtSession) cleanupApp(ctx context.Context, app mtApp, tw mtTwin) error {
	ns := app.Namespace
	if err := s.deleteAll(ctx, ns, "deployments", tw.Deployment.Name); err != nil {
		return err
	}
	if tw.NetworkPolicy.Name != "" {
		if err := s.deleteAll(ctx, ns, "networkpolicies", tw.NetworkPolicy.Name); err != nil {
			return err
		}
	}
	_, jobSecrets := s.jobObjects(app, "")
	if err := s.deleteNamed(ctx, "secrets", append(jobSecrets, s.secretCopiesOf(app)...)); err != nil {
		return err
	}
	for _, c := range tw.PVCCopies {
		if err := s.deleteAll(ctx, ns, "persistentvolumeclaims", c.Name); err != nil {
			return err
		}
	}
	return s.bringSofiaBack(ctx, app)
}
