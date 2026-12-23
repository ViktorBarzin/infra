package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/url"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
)

// mtSablierEnable is the Deployment label Sablier's scale-to-zero reads.
const mtSablierEnable = "sablier.enable"

// mtLabelPatch sets one label on an object's metadata.
func mtLabelPatch(key, value string) []byte {
	b, _ := json.Marshal(map[string]map[string]map[string]string{"metadata": {"labels": {key: value}}})
	return b
}

// mtStart opens a Maintenance window, or resumes the open one (spec 005
// start.order, start.resumable, marker.set, wake.plug; design section 5).
func mtStart(ctx context.Context, env mtWindowEnv) error {
	st, err := env.Marker.Read(ctx)
	if err != nil {
		return fmt.Errorf("read the window marker: %w", err)
	}
	s := &mtSession{env: env, marker: st}
	resume := (st.VaultActive || st.KVActive) && st.Window != nil
	if resume {
		w := *st.Window
		list, err := parseMtList([]byte(w.ListYAML))
		if err != nil {
			return fmt.Errorf("the open window's list: %w", err)
		}
		s.list, s.win, s.moved = list, &w, w.Set
		if past := s.appsPastTwin(); len(past) > 0 {
			return fmt.Errorf("end has already started to bring back %s, so its island copy is no longer current and start cannot resume this window: run `homelab maintenance end` to finish it, or `homelab maintenance abort`", strings.Join(past, ", "))
		}
		fmt.Fprintf(env.Out, "Resuming the maintenance window opened at %s.\n", s.windowID())
	} else {
		s.list = env.List
		s.win = &mtWindow{StartedAt: env.Now().UTC().Truncate(time.Second), ListYAML: string(env.ListYAML)}
		fmt.Fprintf(env.Out, "Opening a maintenance window at %s.\n", s.windowID())
	}
	if s.win.Apps == nil {
		s.win.Apps = map[string]mtAppState{}
	}
	if s.win.ConnectorReplicas == nil {
		s.win.ConnectorReplicas = map[string]int32{}
	}
	if strings.TrimSpace(s.list.Precision.PlugEntity) == "" {
		return fmt.Errorf("precision.plug_entity is empty in %s: start cannot wake the Precision", mtListFile)
	}
	if resume {
		if err := s.loadTwins(ctx); err != nil {
			return err
		}
	} else {
		if err := s.plan(ctx); err != nil {
			return err
		}
		if err := s.dbPreflight(ctx); err != nil {
			return err
		}
	}
	// The apps run in tier order, so their databases copy highest tier
	// first and Authentik before every app that signs in through it
	// (start.db-order).
	steps := s.startWindowSteps()
	for _, app := range s.moved {
		steps = append(steps, s.startAppSteps(app)...)
	}
	steps = append(steps, s.startEdgeSteps()...)
	if err := mtRunSteps(ctx, steps, s.record(ctx), env.Out); err != nil {
		return err
	}
	fmt.Fprintln(env.Out, "R730 safe to shut down")
	return nil
}

// plan runs check's logic once for a new window. Any blocker refuses start
// before the first write. The moved set and its Twins come from that one
// read of the cluster, and the set is saved in the window record.
func (s *mtSession) plan(ctx context.Context) error {
	if s.env.Plan == nil {
		return fmt.Errorf("preflight: no plan source")
	}
	rep, err := s.env.Plan(ctx)
	if err != nil {
		return fmt.Errorf("preflight: %w", err)
	}
	var lines []string
	for _, b := range mtStartBlockers(rep.Blockers, s.list.Precision.Node) {
		lines = append(lines, b.App+": "+b.Reason)
	}
	if len(lines) > 0 {
		return fmt.Errorf("preflight: %d blocker(s); `homelab maintenance check` shows them:\n  %s", len(lines), strings.Join(lines, "\n  "))
	}
	s.twins = map[string]mtTwin{}
	for _, a := range rep.Apps {
		s.twins[a.Twin.App.key()] = a.Twin
	}
	for _, a := range rep.Set.Moved {
		if _, ok := s.twins[a.key()]; !ok {
			return fmt.Errorf("preflight: the plan has no Twin for %s", a.key())
		}
	}
	s.moved = rep.Set.Moved
	s.win.Set = rep.Set.Moved
	return nil
}

// appsPastTwin names the apps that end has moved past their twin step. A
// resumed start would put such an app back on its Twin with the island copy
// of the first move, which no longer holds the writes Sofia took since
// (start.resumable).
func (s *mtSession) appsPastTwin() []string {
	twin := mtStepIndex(mtAppOrder, "twin")
	var past []string
	for _, a := range s.moved {
		if r := s.win.Apps[a.key()].Reached; mtStepIndex(mtAppOrder, r) > twin {
			past = append(past, fmt.Sprintf("%s (reached %s)", a.key(), r))
		}
	}
	return past
}

// mtDBPreflightTag marks the preflight query, so a reader of the Postgres
// log (and the test fake) can tell it apart.
const mtDBPreflightTag = "-- homelab-maintenance db preflight"

// mtDBPreflightSQL lists, one per line, what the round trip of database db
// would fail on or lose. The island restore runs as the owner, a
// non-superuser, so it cannot make an extension, an object of another role,
// or a privilege another role granted. end swaps in a database made with a
// plain CREATE DATABASE from a dump without --create, so the database's own
// ACL, settings and comment would not come back. A privilege for PUBLIC and
// the PostgreSQL 15+ public schema (owned by pg_database_owner) pass.
func mtDBPreflightSQL(owner string) string {
	return mtDBPreflightTag + `
WITH o AS (SELECT ` + mtLit(owner) + `::name AS owner),
us AS (SELECT oid, nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'),
x AS (
  SELECT 'schema ' || us.nspname AS what, n.nspacl AS acl FROM pg_namespace n JOIN us ON us.oid = n.oid
  UNION ALL SELECT 'relation ' || us.nspname || '.' || c.relname, c.relacl FROM pg_class c JOIN us ON us.oid = c.relnamespace
  UNION ALL SELECT 'function ' || us.nspname || '.' || p.proname, p.proacl FROM pg_proc p JOIN us ON us.oid = p.pronamespace
  UNION ALL SELECT 'type ' || us.nspname || '.' || t.typname, t.typacl FROM pg_type t JOIN us ON us.oid = t.typnamespace
  UNION ALL SELECT 'default privileges of ' || pg_get_userbyid(d.defaclrole), d.defaclacl FROM pg_default_acl d
)
SELECT 'extension ' || extname FROM pg_extension WHERE extname <> 'plpgsql'
UNION ALL
SELECT 'database owned by ' || pg_get_userbyid(datdba) FROM pg_database, o
  WHERE datname = current_database() AND pg_get_userbyid(datdba) <> o.owner
UNION ALL
SELECT 'database ACL ' || datacl::text FROM pg_database
  WHERE datname = current_database() AND datacl IS NOT NULL
  AND (SELECT array_agg(a::text ORDER BY a::text) FROM unnest(datacl) a)
    IS DISTINCT FROM (SELECT array_agg(a::text ORDER BY a::text) FROM unnest(acldefault('d', datdba)) a)
UNION ALL
SELECT 'database setting ' || array_to_string(s.setconfig, ',') FROM pg_db_role_setting s JOIN pg_database d ON d.oid = s.setdatabase
  WHERE d.datname = current_database()
UNION ALL
SELECT 'database comment ' || quote_literal(c) FROM (
  SELECT shobj_description(oid, 'pg_database') AS c FROM pg_database WHERE datname = current_database()) dc
  WHERE c IS NOT NULL AND c NOT LIKE 'homelab-maintenance %'
UNION ALL
SELECT 'schema ' || us.nspname || ' owned by ' || pg_get_userbyid(n.nspowner) FROM pg_namespace n JOIN us ON us.oid = n.oid, o
  WHERE pg_get_userbyid(n.nspowner) NOT IN (o.owner, 'pg_database_owner')
UNION ALL
SELECT 'relation ' || us.nspname || '.' || c.relname || ' owned by ' || pg_get_userbyid(c.relowner) FROM pg_class c JOIN us ON us.oid = c.relnamespace, o
  WHERE c.relkind IN ('r', 'p', 'v', 'm', 'S', 'f') AND pg_get_userbyid(c.relowner) <> o.owner
UNION ALL
SELECT 'function ' || us.nspname || '.' || p.proname || ' owned by ' || pg_get_userbyid(p.proowner) FROM pg_proc p JOIN us ON us.oid = p.pronamespace, o
  WHERE pg_get_userbyid(p.proowner) <> o.owner
UNION ALL
SELECT 'type ' || us.nspname || '.' || t.typname || ' owned by ' || pg_get_userbyid(t.typowner) FROM pg_type t JOIN us ON us.oid = t.typnamespace, o
  WHERE t.typrelid = 0 AND pg_get_userbyid(t.typowner) <> o.owner
UNION ALL
SELECT DISTINCT 'privilege from ' || pg_get_userbyid(a.grantor) || ' for '
    || CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END || ' on ' || x.what
  FROM x CROSS JOIN LATERAL aclexplode(x.acl) a, o
  WHERE x.acl IS NOT NULL
  AND ((a.grantee <> 0 AND pg_get_userbyid(a.grantee) NOT IN (o.owner, 'pg_database_owner'))
    OR pg_get_userbyid(a.grantor) NOT IN (o.owner, 'pg_database_owner'));
`
}

// dbPreflight runs mtDBPreflightSQL on Sofia for every database of every
// app, before any change. Each line it prints refuses start.
func (s *mtSession) dbPreflight(ctx context.Context) error {
	var problems []string
	for _, app := range s.moved {
		for _, db := range s.twins[app.key()].Databases {
			out, err := s.sofiaSQL(ctx, db.Name, mtDBPreflightSQL(db.Owner))
			if err != nil {
				return fmt.Errorf("%s: database %s preflight: %w", app.key(), db.Name, err)
			}
			for _, line := range strings.Split(out, "\n") {
				if line = strings.TrimSpace(line); line != "" {
					problems = append(problems, fmt.Sprintf("%s: database %s: %s", app.key(), db.Name, line))
				}
			}
		}
	}
	if len(problems) > 0 {
		return fmt.Errorf("these databases would not survive the copy to the island and back:\n  %s", strings.Join(problems, "\n  "))
	}
	return nil
}

// ---- window-wide steps before the apps -------------------------------------

func (s *mtSession) startWindowSteps() []mtStep {
	p := s.list.Precision
	return []mtStep{
		{
			// The marker comes first, before any other write (marker.set).
			Name: "marker",
			Done: func(context.Context) (bool, error) { return s.marker.VaultActive && s.marker.KVActive, nil },
			Run: func(ctx context.Context) error {
				if err := s.env.Marker.Set(ctx, *s.win); err != nil {
					return err
				}
				s.marker.VaultActive, s.marker.KVActive = true, true
				return nil
			},
		},
		{
			Name: "wake",
			Done: s.nodeReady,
			Run:  func(ctx context.Context) error { return s.env.HA.Call(ctx, "switch.turn_on", p.PlugEntity) },
			Check: func(ctx context.Context) error {
				if err := s.poll(ctx, mtWakeTimeout, "node Ready", s.nodeReady); err != nil {
					return fmt.Errorf("%s is not in the cluster: not Ready %s after %s turned on (%w)", p.Node, mtWakeTimeout, p.PlugEntity, err)
				}
				return nil
			},
		},
		{
			Name: "tether-pause",
			Done: func(ctx context.Context) (bool, error) {
				active, err := s.tetherActive(ctx)
				return !active, err
			},
			Run: func(ctx context.Context) error {
				_, err := s.nodeRun(ctx, "systemctl", "stop", mtTetherTimer)
				return err
			},
			Check: func(ctx context.Context) error {
				if active, err := s.tetherActive(ctx); err != nil || active {
					return fmt.Errorf("%s is still active (err %v)", mtTetherTimer, err)
				}
				return nil
			},
		},
		{
			Name: "island-base",
			Done: func(ctx context.Context) (bool, error) {
				stamp, err := s.islandStamp(ctx)
				if err != nil || stamp != s.windowID() {
					return false, err
				}
				return s.allPodsReady(ctx, mtIslandNamespace, mtIslandPostgresName, mtIslandGarageName)
			},
			Run: s.islandBase,
			Check: func(ctx context.Context) error {
				return s.waitPods(ctx, mtIslandNamespace, mtIslandPostgresName, mtIslandGarageName)
			},
		},
		{
			// island-redis and island-proxy come before the first Twin: the
			// Twins call them by name as they start (island.services).
			Name: "island-services",
			Done: func(ctx context.Context) (bool, error) {
				return s.allPodsReady(ctx, mtIslandNamespace, mtIslandRedisName, mtIslandProxyName)
			},
			Run: s.islandServices,
			Check: func(ctx context.Context) error {
				return s.waitPods(ctx, mtIslandNamespace, mtIslandRedisName, mtIslandProxyName)
			},
		},
	}
}

// podCIDRs are the Calico IPv4 pod pools: the addresses the Twins call
// from, including blocks Calico claims for the Precision after this read.
func (s *mtSession) podCIDRs(ctx context.Context) ([]string, error) {
	raw, err := s.env.Kube.List(ctx, "", "ippools.crd.projectcalico.org", "")
	if err != nil {
		return nil, err
	}
	return mtParsePodPools(raw)
}

// islandServices starts island-redis with Sofia's ACL users and
// island-proxy with the full Caddyfile.
func (s *mtSession) islandServices(ctx context.Context) error {
	p := s.islandParams()
	pod, err := s.sofiaRedisPod(ctx)
	if err != nil {
		return err
	}
	p.RedisImage = mtContainerImage(pod.Spec, "redis")
	if p.PodCIDRs, err = s.podCIDRs(ctx); err != nil {
		return err
	}
	acl, err := s.exec(ctx, mtRedisNamespace, pod.Name, "redis", "", "cat", mtRedisACLPath)
	if err != nil {
		return fmt.Errorf("read the Sofia Redis ACL users: %w", err)
	}
	sec, err := mtIslandRedisSecret([]byte(acl))
	if err != nil {
		return err
	}
	cm, proxy, err := mtIslandProxy(p, s.moved)
	if err != nil {
		return err
	}
	sofia := map[string]corev1.Secret{}
	for _, ref := range mtIslandBasicAuthSecrets(s.moved) {
		ns, name, _ := strings.Cut(ref, "/")
		got, err := mtGetInto[corev1.Secret](ctx, s.env.Kube, ns, "secrets", name)
		if err != nil {
			return fmt.Errorf("basic-auth Secret %s: %w", ref, err)
		}
		sofia[ref] = got
	}
	auth, err := mtIslandProxyAuthSecret(sofia)
	if err != nil {
		return err
	}
	for _, err := range []error{
		mtApply(ctx, s.env.Kube, sec), mtApply(ctx, s.env.Kube, mtIslandRedis(p)),
		mtApply(ctx, s.env.Kube, auth), mtApply(ctx, s.env.Kube, cm), mtApply(ctx, s.env.Kube, proxy),
	} {
		if err != nil {
			return err
		}
	}
	return nil
}

// mtRedisService is the Sofia Redis Service apps use; its selector finds
// the pod whose ACL file start copies.
const mtRedisService = "redis-master"

// sofiaRedisPod is the first running pod behind Service redis/redis-master.
func (s *mtSession) sofiaRedisPod(ctx context.Context) (corev1.Pod, error) {
	svc, err := mtGetInto[corev1.Service](ctx, s.env.Kube, mtRedisNamespace, "services", mtRedisService)
	if err != nil {
		return corev1.Pod{}, fmt.Errorf("Service %s/%s: %w", mtRedisNamespace, mtRedisService, err)
	}
	raw, err := json.Marshal(svc.Spec.Selector)
	if err != nil {
		return corev1.Pod{}, err
	}
	sel, err := labelSelectorFromService(string(raw))
	if err != nil {
		return corev1.Pod{}, err
	}
	pods, err := mtListInto[corev1.Pod](ctx, s.env.Kube, mtRedisNamespace, "pods", sel)
	if err != nil {
		return corev1.Pod{}, err
	}
	sort.Slice(pods, func(i, j int) bool { return pods[i].Name < pods[j].Name })
	for _, p := range pods {
		if p.Status.Phase == corev1.PodRunning {
			return p, nil
		}
	}
	return corev1.Pod{}, fmt.Errorf("Service %s/%s selects no running pod", mtRedisNamespace, mtRedisService)
}

func (s *mtSession) islandStamp(ctx context.Context) (string, error) {
	out, err := s.nodeRun(ctx, "sh", "-c", "cat "+mtIslandRoot+"/WINDOW 2>/dev/null || true")
	return strings.TrimSpace(out), err
}

// islandParams reads the island's inputs that need no live call.
func (s *mtSession) islandParams() mtIslandParams {
	p := s.list.Precision
	return mtIslandParams{Node: p.Node, NodeIP: p.NodeIP, StartedAt: s.win.StartedAt, SofiaTraefik: p.SofiaTraefik}
}

// islandBase wipes island data left by an earlier window, then creates
// island-postgres and island-garage. A re-run inside the same window finds
// its own stamp and wipes nothing.
func (s *mtSession) islandBase(ctx context.Context) error {
	stamp, err := s.islandStamp(ctx)
	if err != nil {
		return err
	}
	if stamp != s.windowID() {
		if err := s.deleteAll(ctx, mtIslandNamespace, "pods", mtIslandPostgresName, mtIslandGarageName, mtIslandRedisName, mtIslandProxyName); err != nil {
			return err
		}
		if _, err := s.nodeRun(ctx, "rm", "-rf", mtIslandRoot+"/postgres", mtIslandRoot+"/garage"); err != nil {
			return err
		}
		if _, err := s.nodeRun(ctx, "mkdir", "-p", mtIslandRoot); err != nil {
			return err
		}
		if _, err := s.nodeRun(ctx, "sh", "-c", `printf '%s' "$1" > "$0"`, mtIslandRoot+"/WINDOW", s.windowID()); err != nil {
			return err
		}
	}
	if gone, err := s.absent(ctx, mtIslandNamespace, "secrets", mtIslandGarageName); err != nil {
		return err
	} else if gone {
		rpc, err := mtRandomHex(32)
		if err != nil {
			return err
		}
		token, err := mtRandomHex(32)
		if err != nil {
			return err
		}
		if err := mtApply(ctx, s.env.Kube, mtIslandGarageSecret(rpc, token)); err != nil {
			return err
		}
	}
	p := s.islandParams()
	if p.PostgresImage, err = s.postgresImage(ctx); err != nil {
		return err
	}
	garage, err := s.deployment(ctx, "garage", "garage")
	if err != nil {
		return fmt.Errorf("deployment garage/garage: %w", err)
	}
	p.GarageImage = mtContainerImage(garage.Spec.Template.Spec, "garage")
	if p.PodCIDRs, err = s.podCIDRs(ctx); err != nil {
		return err
	}
	pgCM, pgPod := mtIslandPostgres(p)
	gCM, gPod := mtIslandGarage(p)
	for _, err := range []error{
		mtApply(ctx, s.env.Kube, pgCM), mtApply(ctx, s.env.Kube, pgPod),
		mtApply(ctx, s.env.Kube, gCM), mtApply(ctx, s.env.Kube, gPod),
	} {
		if err != nil {
			return err
		}
	}
	return nil
}

func mtRandomHex(n int) (string, error) {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		return "", err
	}
	return hex.EncodeToString(b), nil
}

// mtContainerImage is the named container's image, or the first one's.
func mtContainerImage(spec corev1.PodSpec, name string) string {
	for _, c := range spec.Containers {
		if c.Name == name {
			return c.Image
		}
	}
	if len(spec.Containers) > 0 {
		return spec.Containers[0].Image
	}
	return ""
}

// ---- per app ---------------------------------------------------------------

func (s *mtSession) startAppSteps(app mtApp) []mtStep {
	tw := s.twins[app.key()]
	key := app.key()
	ns := app.Namespace
	return []mtStep{
		{
			Name: "secret-copies", App: key,
			Done: func(ctx context.Context) (bool, error) {
				for _, c := range tw.SecretCopies {
					if gone, err := s.absent(ctx, ns, "secrets", c.Name); err != nil || gone {
						return false, err
					}
				}
				return true, nil
			},
			// Only missing copies are applied: a copy is taken once, at start.
			Run: func(ctx context.Context) error {
				for _, c := range tw.SecretCopies {
					gone, err := s.absent(ctx, ns, "secrets", c.Name)
					if err != nil {
						return err
					}
					if gone {
						if err := mtApply(ctx, s.env.Kube, c); err != nil {
							return err
						}
					}
				}
				return nil
			},
		},
		{
			Name: "suspend-cronjobs", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if !mtContainsAll(s.win.Apps[key].CronJobs, tw.CronJobs) {
					return false, nil
				}
				return s.cronJobsSuspendedIdle(ctx, ns, tw.CronJobs)
			},
			Run: func(ctx context.Context) error {
				if err := s.updateApp(ctx, key, func(a *mtAppState) { a.CronJobs = mtUnion(a.CronJobs, tw.CronJobs) }); err != nil {
					return err
				}
				for _, cj := range tw.CronJobs {
					if err := s.env.Kube.Patch(ctx, ns, "cronjobs", cj, mtSuspendPatch(true)); err != nil {
						return err
					}
				}
				return nil
			},
			Check: func(ctx context.Context) error {
				return s.poll(ctx, mtJobTimeout, "CronJobs of "+key+" idle", func(ctx context.Context) (bool, error) {
					return s.cronJobsSuspendedIdle(ctx, ns, tw.CronJobs)
				})
			},
		},
		{
			// Sofia Traefik's Sablier middleware would scale a parked app back
			// up while its Twin holds the data, so start turns Sablier off for
			// it and end turns it back on.
			Name: "sablier-off", App: key,
			Done: func(ctx context.Context) (bool, error) {
				d, err := s.deployment(ctx, ns, app.Deployment)
				if err != nil {
					return false, err
				}
				return d.Labels[mtSablierEnable] != "true", nil
			},
			Run: func(ctx context.Context) error {
				if err := s.updateApp(ctx, key, func(a *mtAppState) { a.Sablier = true }); err != nil {
					return err
				}
				return s.env.Kube.Patch(ctx, ns, "deployments", app.Deployment, mtLabelPatch(mtSablierEnable, "false"))
			},
		},
		{
			// The replicas are recorded once, 0 included: a Sablier-parked app
			// goes back to 0 at end. Its Twin still runs at 1. The held
			// Deployments stop first, before the copy.
			Name: "scale-down", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if !s.win.Apps[key].Recorded {
					return false, nil
				}
				for _, name := range mtHeldWith(app) {
					if ok, err := s.deploymentAt(ctx, ns, name, 0); err != nil || !ok {
						return false, err
					}
				}
				return s.deploymentAt(ctx, ns, app.Deployment, 0)
			},
			Run: func(ctx context.Context) error {
				if !s.win.Apps[key].Recorded {
					d, err := s.deployment(ctx, ns, app.Deployment)
					if err != nil {
						return err
					}
					r := mtSpecReplicas(d)
					held := map[string]int32{}
					for _, name := range mtHeldWith(app) {
						h, err := s.deployment(ctx, ns, name)
						if err != nil {
							return fmt.Errorf("deployment %s/%s: %w", ns, name, err)
						}
						held[name] = mtSpecReplicas(h)
					}
					if err := s.updateApp(ctx, key, func(a *mtAppState) { a.Replicas, a.Recorded, a.Held = r, true, held }); err != nil {
						return err
					}
				}
				for _, name := range mtHeldWith(app) {
					if err := s.scaleAndWait(ctx, ns, name, 0); err != nil {
						return err
					}
				}
				return s.scaleAndWait(ctx, ns, app.Deployment, 0)
			},
		},
		{
			Name: "copy-db", App: key,
			Done: func(ctx context.Context) (bool, error) { return s.islandDBsCopied(ctx, tw.Databases) },
			Run: func(ctx context.Context) error {
				for _, db := range tw.Databases {
					if err := s.copyDB(ctx, app, db); err != nil {
						return fmt.Errorf("database %s: %w", db.Name, err)
					}
				}
				return nil
			},
			Check: func(ctx context.Context) error {
				if ok, err := s.islandDBsCopied(ctx, tw.Databases); err != nil || !ok {
					return fmt.Errorf("an island database lacks its copy comment (err %v)", err)
				}
				return nil
			},
		},
		{
			Name: "copy-pvc", App: key,
			Done: func(ctx context.Context) (bool, error) { return s.pvcCopiesDone(ctx, ns, tw.PVCCopies) },
			Run: func(ctx context.Context) error {
				for _, c := range tw.PVCCopies {
					if err := s.copyPVCToIsland(ctx, app, c); err != nil {
						return fmt.Errorf("volume %s: %w", strings.TrimSuffix(c.Name, mtTwinSuffix), err)
					}
				}
				return nil
			},
		},
		{
			Name: "copy-buckets", App: key,
			Done: func(ctx context.Context) (bool, error) { return s.bucketsCopied(ctx, ns, tw.BucketKeys) },
			Run: func(ctx context.Context) error {
				for _, k := range tw.BucketKeys {
					if err := s.copyBucketsToIsland(ctx, app, k); err != nil {
						return fmt.Errorf("key %s: %w", k.AccessKeyID, err)
					}
				}
				return nil
			},
		},
		{
			// A Twin the scheduler leaves Pending is not a failure: the
			// placement step reports it (tier.placement).
			Name: "twin", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if tw.NetworkPolicy.Name != "" {
					if gone, err := s.absent(ctx, ns, "networkpolicies", tw.NetworkPolicy.Name); err != nil || gone {
						return false, err
					}
				}
				ph, err := s.twinPhase(ctx, app, tw)
				return ph != mtTwinStarting, err
			},
			Run: func(ctx context.Context) error {
				if tw.NetworkPolicy.Name != "" {
					if err := mtApply(ctx, s.env.Kube, tw.NetworkPolicy); err != nil {
						return err
					}
				}
				return mtApply(ctx, s.env.Kube, tw.Deployment)
			},
			Check: func(ctx context.Context) error {
				return s.poll(ctx, mtReadyTimeout, "twin "+tw.Deployment.Name+" available or Pending", func(ctx context.Context) (bool, error) {
					ph, err := s.twinPhase(ctx, app, tw)
					return ph != mtTwinStarting, err
				})
			},
		},
	}
}

func mtContainsAll(have, want []string) bool {
	for _, w := range want {
		if !mtContainsFold(have, w) {
			return false
		}
	}
	return true
}

func mtUnion(a, b []string) []string {
	out := append([]string(nil), a...)
	for _, x := range b {
		if !mtContainsFold(out, x) {
			out = append(out, x)
		}
	}
	return out
}

func (s *mtSession) cronJobsSuspendedIdle(ctx context.Context, ns string, names []string) (bool, error) {
	for _, n := range names {
		cj, err := s.cronJob(ctx, ns, n)
		if err != nil {
			return false, err
		}
		if cj.Spec.Suspend == nil || !*cj.Spec.Suspend || len(cj.Status.Active) > 0 {
			return false, nil
		}
	}
	return true, nil
}

func (s *mtSession) copyComment() string { return "homelab-maintenance copy " + s.windowID() }

func (s *mtSession) islandDBsCopied(ctx context.Context, dbs []mtDatabase) (bool, error) {
	for _, db := range dbs {
		out, err := s.islandSQL(ctx, "postgres", mtCommentSQL(db.Name))
		if err != nil {
			return false, err
		}
		if strings.TrimSpace(out) != s.copyComment() {
			return false, nil
		}
	}
	return true, nil
}

// copyDB creates the owner role and an empty database in island-postgres,
// dumps the Sofia database into it from a pod on the Precision, compares
// row counts and marks the copy with a comment. The island role gets the
// password of the Twin's Secret copy.
func (s *mtSession) copyDB(ctx context.Context, app mtApp, db mtDatabase) error {
	src, err := s.dbPassword(ctx, app.Namespace, db, false)
	if err != nil {
		return err
	}
	dst, err := s.dbPassword(ctx, app.Namespace, db, true)
	if err != nil {
		return err
	}
	role := mtIdent(db.Owner)
	setup := fmt.Sprintf(`DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = %s) THEN CREATE ROLE %s LOGIN; END IF; END$$;
ALTER ROLE %s LOGIN PASSWORD %s;
DROP DATABASE IF EXISTS %s WITH (FORCE);
CREATE DATABASE %s OWNER %s;
`, mtLit(db.Owner), role, role, mtLit(string(dst)), mtIdent(db.Name), mtIdent(db.Name), role)
	if _, err := s.islandSQL(ctx, "postgres", setup); err != nil {
		return err
	}
	image, err := s.postgresImage(ctx)
	if err != nil {
		return err
	}
	script := fmt.Sprintf(`set -eo pipefail
PGPASSWORD="$SRC_PASSWORD" pg_dump -Fc -h %s -U %s -d %s | PGPASSWORD="$DST_PASSWORD" pg_restore --exit-on-error -h %s -U %s -d %s`,
		mtSofiaPGHost, shellQuote(db.Owner), shellQuote(db.Name), s.list.Precision.NodeIP, shellQuote(db.Owner), shellQuote(db.Name))
	if err := s.runDBJob(ctx, app, db, mtPodName("mt-job-copy-db", db.Name), image, script, src, dst); err != nil {
		return err
	}
	from, err := s.sofiaSQL(ctx, db.Name, mtCountsSQL)
	if err != nil {
		return err
	}
	to, err := s.islandSQL(ctx, db.Name, mtCountsSQL)
	if err != nil {
		return err
	}
	if err := mtCompareCounts(mtParseCounts(from), mtParseCounts(to)); err != nil {
		return err
	}
	_, err = s.islandSQL(ctx, "postgres", fmt.Sprintf("COMMENT ON DATABASE %s IS %s;\n", mtIdent(db.Name), mtLit(s.copyComment())))
	return err
}

// runDBJob runs a pg_dump | pg_restore job pod with the two passwords in a
// transient Secret, and deletes the Secret afterwards, whatever the job did.
func (s *mtSession) runDBJob(ctx context.Context, app mtApp, db mtDatabase, name, image, script string, src, dst []byte) error {
	if err := s.dbSecret(ctx, app, db, src, dst); err != nil {
		return err
	}
	secret := mtDBSecretName(db)
	env := []corev1.EnvVar{mtSecretEnv("SRC_PASSWORD", secret, "SRC_PASSWORD"), mtSecretEnv("DST_PASSWORD", secret, "DST_PASSWORD")}
	uid := int64(26)
	pod := s.helperPod(app, name, image, []string{"bash", "-c", script}, env, nil, nil, true, &uid)
	jobErr := s.runJob(ctx, pod)
	if err := s.deleteAll(ctx, app.Namespace, "secrets", secret); err != nil && jobErr == nil {
		return err
	}
	return jobErr
}

func (s *mtSession) pvcCopiesDone(ctx context.Context, ns string, copies []corev1.PersistentVolumeClaim) (bool, error) {
	for _, c := range copies {
		pvc, err := mtGetInto[corev1.PersistentVolumeClaim](ctx, s.env.Kube, ns, "persistentvolumeclaims", c.Name)
		if err != nil {
			if mtIsNotFound(err) {
				return false, nil
			}
			return false, err
		}
		if pvc.Annotations[mtCopiedNote] != s.windowID() {
			return false, nil
		}
	}
	return true, nil
}

// copyPVCToIsland fills a PVC copy on the Precision from the Sofia volume
// and marks it copied.
func (s *mtSession) copyPVCToIsland(ctx context.Context, app mtApp, c corev1.PersistentVolumeClaim) error {
	if gone, err := s.absent(ctx, app.Namespace, "persistentvolumeclaims", c.Name); err != nil {
		return err
	} else if gone {
		if err := mtApply(ctx, s.env.Kube, c); err != nil {
			return err
		}
	}
	orig := strings.TrimSuffix(c.Name, mtTwinSuffix)
	sender, receiver, err := s.holderPods(ctx, app, orig, false)
	if err != nil {
		return err
	}
	if err := s.copyPVC(ctx, app.Namespace, sender, receiver, false); err != nil {
		return err
	}
	note, err := mtAnnotatePatch(mtCopiedNote, s.windowID())
	if err != nil {
		return err
	}
	if err := s.env.Kube.Patch(ctx, app.Namespace, "persistentvolumeclaims", c.Name, note); err != nil {
		return err
	}
	return s.deleteAll(ctx, app.Namespace, "pods", sender, receiver)
}

func (s *mtSession) bucketsCopied(ctx context.Context, ns string, keys []mtBucketKey) (bool, error) {
	for _, k := range keys {
		sec, err := mtGetInto[corev1.Secret](ctx, s.env.Kube, ns, "secrets", k.Secret+mtTwinSuffix)
		if err != nil {
			if mtIsNotFound(err) {
				return false, nil
			}
			return false, err
		}
		if sec.Annotations[mtBucketsNote] != s.windowID() {
			return false, nil
		}
	}
	return true, nil
}

func (s *mtSession) garage(ctx context.Context, argv ...string) (string, error) {
	return s.exec(ctx, mtIslandNamespace, mtIslandGarageName, "garage", "", append([]string{"/garage"}, argv...)...)
}

// copyBucketsToIsland imports the app's key into island-garage, creates
// its buckets with read and write for that key, and mirrors them.
func (s *mtSession) copyBucketsToIsland(ctx context.Context, app mtApp, k mtBucketKey) error {
	copyName := k.Secret + mtTwinSuffix
	id, err := s.secretValue(ctx, app.Namespace, copyName, k.IDKey)
	if err != nil {
		return err
	}
	secret, err := s.secretValue(ctx, app.Namespace, copyName, k.SecretKey)
	if err != nil {
		return err
	}
	buckets, err := s.env.Buckets(ctx, k.AccessKeyID)
	if err != nil {
		return err
	}
	if _, err := s.garage(ctx, "key", "info", string(id)); err != nil {
		if _, err := s.garage(ctx, "key", "import", "--yes", "-n", "maintenance-"+app.Namespace, string(id), string(secret)); err != nil {
			return err
		}
	}
	for _, b := range buckets {
		if _, err := s.garage(ctx, "bucket", "info", b); err != nil {
			if _, err := s.garage(ctx, "bucket", "create", b); err != nil {
				return err
			}
		}
		if _, err := s.garage(ctx, "bucket", "allow", "--read", "--write", b, "--key", string(id)); err != nil {
			return err
		}
	}
	if err := s.mirrorBuckets(ctx, app, k, buckets, "sofia", "island"); err != nil {
		return err
	}
	note, err := mtAnnotatePatch(mtBucketsNote, s.windowID())
	if err != nil {
		return err
	}
	return s.env.Kube.Patch(ctx, app.Namespace, "secrets", copyName, note)
}

// ---- window-wide steps after the apps --------------------------------------

func (s *mtSession) startEdgeSteps() []mtStep {
	tunnels := s.usedTunnels()
	var connectors []string
	for _, t := range tunnels {
		connectors = append(connectors, mtIslandConnectorName(t))
	}
	return []mtStep{
		{Name: "placement", Run: s.placement},
		{
			Name: "island-edge",
			Done: func(ctx context.Context) (bool, error) { return s.allPodsReady(ctx, mtIslandNamespace, connectors...) },
			Run:  s.islandEdge,
			Check: func(ctx context.Context) error {
				return s.waitPods(ctx, mtIslandNamespace, connectors...)
			},
		},
		{Name: "local-gate", Run: s.localGate},
		{
			Name: "sofia-connectors-off",
			Done: func(ctx context.Context) (bool, error) {
				for _, t := range tunnels {
					if _, ok := s.win.ConnectorReplicas[t]; !ok {
						return false, nil
					}
					tun := s.list.Tunnels[t]
					if ok, err := s.deploymentAt(ctx, tun.Namespace, tun.Deployment, 0); err != nil || !ok {
						return false, err
					}
				}
				return true, nil
			},
			Run: s.sofiaConnectorsOff,
		},
		{Name: "public-gate", Run: s.publicGate},
	}
}

// mtTwinPhase is where a Twin stands for the placement step.
type mtTwinPhase int

const (
	mtTwinStarting  mtTwinPhase = iota
	mtTwinAvailable             // its pod is up
	mtTwinPending               // the scheduler found no room and preempts nothing for it
)

// mtTwinSelector lists a Twin's pods and not its helper pods, which lack
// island-twin.
func mtTwinSelector(app mtApp) string {
	return mtTwinLabel + "=true," + mtAppLabel + "=" + mtAppLabelValue(app)
}

// twinPhase reads the Twin. A Deployment that cannot create its pod (a
// quota, an admission webhook) is an error at once, quoting why.
func (s *mtSession) twinPhase(ctx context.Context, app mtApp, tw mtTwin) (mtTwinPhase, error) {
	d, err := s.deployment(ctx, app.Namespace, tw.Deployment.Name)
	if mtIsNotFound(err) {
		return mtTwinStarting, nil
	}
	if err != nil {
		return mtTwinStarting, err
	}
	for _, c := range d.Status.Conditions {
		if c.Type == appsv1.DeploymentReplicaFailure && c.Status == corev1.ConditionTrue {
			return mtTwinStarting, fmt.Errorf("twin %s/%s cannot create its pod: %s: %s", app.Namespace, tw.Deployment.Name, c.Reason, c.Message)
		}
	}
	if mtSpecReplicas(d) == 1 && d.Status.AvailableReplicas >= 1 && d.Status.UpdatedReplicas >= 1 {
		return mtTwinAvailable, nil
	}
	pods, err := mtListInto[corev1.Pod](ctx, s.env.Kube, app.Namespace, "pods", mtTwinSelector(app))
	if err != nil {
		return mtTwinStarting, err
	}
	for _, p := range pods {
		if mtPodUnschedulable(p) {
			return mtTwinPending, nil
		}
	}
	return mtTwinStarting, nil
}

// mtPodUnschedulable: Pending, PodScheduled False for Unschedulable, and
// no node nominated, so no preemption is under way for it.
func mtPodUnschedulable(p corev1.Pod) bool {
	if p.Status.Phase != corev1.PodPending || p.Status.NominatedNodeName != "" {
		return false
	}
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodScheduled && c.Status == corev1.ConditionFalse && c.Reason == corev1.PodReasonUnschedulable {
			return true
		}
	}
	return false
}

// placement lets the scheduler settle (tier.placement): each Twin must be
// Available or Pending within mtPlacementTimeout. A higher tier may have
// preempted a lower one since its own step. The Pending Twins go into the
// window record and the output; a Twin still starting fails the step.
func (s *mtSession) placement(ctx context.Context) error {
	var starting, pending []string
	err := s.poll(ctx, mtPlacementTimeout, "Twins placed", func(ctx context.Context) (bool, error) {
		starting, pending = nil, nil
		for _, a := range s.moved {
			ph, err := s.twinPhase(ctx, a, s.twins[a.key()])
			if err != nil {
				return false, err
			}
			switch ph {
			case mtTwinStarting:
				starting = append(starting, a.key())
			case mtTwinPending:
				pending = append(pending, a.key())
			}
		}
		return len(starting) == 0, nil
	})
	if err != nil {
		if len(starting) > 0 {
			return fmt.Errorf("%w; scheduled but not available: %s", err, strings.Join(starting, ", "))
		}
		return err
	}
	sort.Strings(pending)
	if strings.Join(pending, ",") != strings.Join(s.win.Pending, ",") {
		s.win.Pending = pending
		if err := s.env.Marker.Save(ctx, *s.win); err != nil {
			return err
		}
	}
	if len(pending) == 0 {
		fmt.Fprintln(s.env.Out, "  Pending Twins: none")
	} else {
		fmt.Fprintf(s.env.Out, "  Pending Twins: %s\n", strings.Join(pending, ", "))
	}
	return nil
}

func (s *mtSession) tunnel(name string) (mtTunnel, error) {
	t, ok := s.list.Tunnels[name]
	if !ok {
		return mtTunnel{}, fmt.Errorf("tunnel %q is not in the list's tunnels", name)
	}
	return t, nil
}

// islandEdge copies each tunnel token into island and starts the island
// connectors. island-proxy already runs (island-services).
func (s *mtSession) islandEdge(ctx context.Context) error {
	p := s.islandParams()
	for _, name := range s.usedTunnels() {
		t, err := s.tunnel(name)
		if err != nil {
			return err
		}
		token, err := s.secretValue(ctx, t.Namespace, t.Secret, t.Key)
		if err != nil {
			return err
		}
		if err := mtApply(ctx, s.env.Kube, mtIslandConnectorSecret(name, token)); err != nil {
			return err
		}
		d, err := s.deployment(ctx, t.Namespace, t.Deployment)
		if err != nil {
			return err
		}
		p.ConnectorImage = mtContainerImage(d.Spec.Template.Spec, "cloudflared")
		if err := mtApply(ctx, s.env.Kube, mtIslandConnector(p, name, t)); err != nil {
			return err
		}
	}
	return nil
}

// mtLocalURL splits a probe URL into the Host header and the path.
func mtLocalURL(raw string) (string, string, error) {
	u, err := url.Parse(raw)
	if err != nil || u.Host == "" {
		return "", "", fmt.Errorf("unlisted_probe %q is not a URL", raw)
	}
	path := u.EscapedPath()
	if path == "" {
		path = "/"
	}
	if u.RawQuery != "" {
		path += "?" + u.RawQuery
	}
	return u.Host, path, nil
}

// mtProbe is one gate request and its answer. redirect is curl's
// %{redirect_url}, local gate only.
type mtProbe struct {
	what     string
	code     int
	redirect string
	err      error
}

// mtJudge says what is wrong with a moved host's answer, "" when nothing.
// About 40 apps cannot all answer 200 at "/": an API answers 404, a
// forward-auth host 302, www.tatkovagradina.com a 301 from the Cloudflare
// edge. Any answer from 100 to 499 proves the path reaches the app; no
// answer and 5xx do not.
func mtJudge(p mtProbe) string {
	switch {
	case p.err != nil:
		return fmt.Sprintf("%s: %v", p.what, p.err)
	case p.code < 100 || p.code >= 500:
		return fmt.Sprintf("%s answered %d", p.what, p.code)
	}
	return ""
}

// mtJudgeStrict wants exactly 200: the unlisted probe and Authentik's health.
func mtJudgeStrict(p mtProbe) string {
	if p.err == nil && p.code != 200 {
		return fmt.Sprintf("%s answered %d, want 200", p.what, p.code)
	}
	return mtJudge(p)
}

// mtJudgeSignIn wants the outpost's redirect to sign in: 302 to the
// outpost start path or to Authentik's host (island.forward-auth).
func mtJudgeSignIn(p mtProbe, authentikHost string) string {
	if bad := mtJudge(p); bad != "" {
		return bad
	}
	if p.code != 302 || !(strings.Contains(p.redirect, mtOutpostPrefix+"/") || (authentikHost != "" && strings.Contains(p.redirect, authentikHost))) {
		return fmt.Sprintf("%s answered %d to %q, want 302 to Authentik sign-in", p.what, p.code, p.redirect)
	}
	return ""
}

// mtGateHost is a moved host the gates ask for "/".
type mtGateHost struct {
	Host        string
	ForwardAuth bool
}

// gateHosts are the moved hosts the Island serves, without those whose
// "/" goes to a Pending Twin (or, with no "/" route, whose every route
// does), and without those whose "/" stays in Sofia, where island-proxy
// answers 503 (move.partial-host).
func (s *mtSession) gateHosts() []mtGateHost {
	pending := map[string]bool{}
	for _, k := range s.win.Pending {
		pending[k] = true
	}
	type info struct {
		root, rootFwd, allPending bool
		rootPending, closedRoot   bool
	}
	hosts := map[string]*info{}
	for _, a := range s.moved {
		for _, r := range a.Routes {
			if r.Tunnel == "" {
				continue
			}
			h := hosts[r.Host]
			if h == nil {
				h = &info{allPending: true}
				hosts[r.Host] = h
			}
			h.allPending = h.allPending && pending[a.key()]
			if mtRoutePath(r) == "/" && !mtRouteExact(r) {
				h.root = true
				h.rootFwd = h.rootFwd || r.Auth == mtAuthForward
				h.rootPending = h.rootPending || pending[a.key()]
			}
		}
	}
	for _, a := range s.moved {
		for _, r := range a.Closed {
			if h := hosts[r.Host]; h != nil && r.Tunnel != "" && mtRoutePath(r) == "/" && !mtRouteExact(r) {
				h.closedRoot = true
			}
		}
	}
	var out []mtGateHost
	for _, name := range sortedKeys(hosts) {
		h := hosts[name]
		if (h.root && h.rootPending) || (!h.root && (h.allPending || h.closedRoot)) {
			continue
		}
		out = append(out, mtGateHost{Host: name, ForwardAuth: h.rootFwd})
	}
	return out
}

// mtAuthentikHealthPath answers 200 once Authentik's server is ready.
const mtAuthentikHealthPath = "/-/health/ready/"

// authentikHost is the host of the Authentik Twin's "/" route, "" when it
// does not move or is Pending.
func (s *mtSession) authentikHost() string {
	for _, a := range s.moved {
		if !mtIsAuthentikApp(a) || slices.Contains(s.win.Pending, a.key()) {
			continue
		}
		for _, r := range a.Routes {
			if r.Tunnel != "" && mtRoutePath(r) == "/" {
				return r.Host
			}
		}
	}
	return ""
}

// localGate asks island-proxy on the Precision, as a connector would, for
// "/" on every moved host (mtJudge), for the sign-in redirect on
// forward-auth hosts, for Authentik's health and for the unlisted probe.
// On one forward-auth host it sends a forged X-Authentik-Username, which
// must still be sent to sign in.
func (s *mtSession) localGate(ctx context.Context) error {
	ask := func(host, path string, headers ...string) (mtProbe, error) {
		argv := []string{"curl", "-sk", "-o", "/dev/null", "-w", "%{http_code} %{redirect_url}", "--max-time", "20",
			"--connect-to", "::127.0.0.1:443", "https://" + mtTraefikName + path, "-H", "Host: " + host}
		for _, h := range headers {
			argv = append(argv, "-H", h)
		}
		out, err := s.nodeRun(ctx, argv...)
		if err != nil {
			return mtProbe{}, err
		}
		p := mtProbe{what: host + path}
		codeStr, redirect, _ := strings.Cut(strings.TrimSpace(out), " ")
		code, cerr := strconv.Atoi(codeStr)
		if cerr != nil || code == 0 {
			p.err = fmt.Errorf("no HTTP answer (curl wrote %q)", strings.TrimSpace(out))
		}
		p.code, p.redirect = code, strings.TrimSpace(redirect)
		return p, nil
	}
	akHost := s.authentikHost()
	var bad []string
	add := func(msg string) {
		if msg != "" {
			bad = append(bad, msg)
		}
	}
	forged := false
	for _, h := range s.gateHosts() {
		p, err := ask(h.Host, "/")
		if err != nil {
			return err
		}
		if !h.ForwardAuth {
			add(mtJudge(p))
			continue
		}
		add(mtJudgeSignIn(p, akHost))
		if !forged {
			forged = true
			p, err := ask(h.Host, "/", "X-Authentik-Username: x")
			if err != nil {
				return err
			}
			p.what += " with a forged X-Authentik-Username"
			add(mtJudgeSignIn(p, akHost))
		}
	}
	if akHost != "" {
		p, err := ask(akHost, mtAuthentikHealthPath)
		if err != nil {
			return err
		}
		add(mtJudgeStrict(p))
	}
	host, path, err := mtLocalURL(s.list.Precision.UnlistedProbe)
	if err != nil {
		return err
	}
	p, err := ask(host, path)
	if err != nil {
		return err
	}
	add(mtJudgeStrict(p))
	if len(bad) > 0 {
		return fmt.Errorf("island-proxy: %s", strings.Join(bad, "; "))
	}
	return nil
}

// sofiaConnectorsOff records the Sofia connectors' replicas, then scales
// them to 0, so the island connectors are the only path.
func (s *mtSession) sofiaConnectorsOff(ctx context.Context) error {
	for _, name := range s.usedTunnels() {
		t, err := s.tunnel(name)
		if err != nil {
			return err
		}
		if _, ok := s.win.ConnectorReplicas[name]; !ok {
			d, err := s.deployment(ctx, t.Namespace, t.Deployment)
			if err != nil {
				return err
			}
			s.win.ConnectorReplicas[name] = mtSpecReplicas(d)
			if err := s.env.Marker.Save(ctx, *s.win); err != nil {
				return err
			}
		}
	}
	for _, name := range s.usedTunnels() {
		t := s.list.Tunnels[name]
		if err := s.scaleAndWait(ctx, t.Namespace, t.Deployment, 0); err != nil {
			return err
		}
	}
	return nil
}

// connectorRequests reads cloudflared_tunnel_total_requests from an island
// connector's metrics on the Precision's loopback.
func (s *mtSession) connectorRequests(ctx context.Context, port int) (float64, error) {
	out, err := s.nodeRun(ctx, "curl", "-s", "--max-time", "10", fmt.Sprintf("http://127.0.0.1:%d/metrics", port))
	if err != nil {
		return 0, err
	}
	return mtParseCounter(out, "cloudflared_tunnel_total_requests")
}

// mtParseCounter sums the samples of one Prometheus metric.
func mtParseCounter(text, metric string) (float64, error) {
	var sum float64
	found := false
	for _, line := range strings.Split(text, "\n") {
		if !strings.HasPrefix(line, metric) {
			continue
		}
		rest := strings.TrimPrefix(line, metric)
		if rest != "" && rest[0] != ' ' && rest[0] != '{' {
			continue
		}
		f := strings.Fields(line)
		v, err := strconv.ParseFloat(f[len(f)-1], 64)
		if err != nil {
			return 0, fmt.Errorf("%s: %w", metric, err)
		}
		sum += v
		found = true
	}
	if !found {
		return 0, fmt.Errorf("no %s in the metrics", metric)
	}
	return sum, nil
}

// publicGate proves the public path runs through the island: each moved
// host answers (mtJudge), Authentik's health and the unlisted probe answer
// 200 through Cloudflare, and each island connector counted requests.
func (s *mtSession) publicGate(ctx context.Context) error {
	tunnels := s.usedTunnels()
	before := map[string]float64{}
	for _, name := range tunnels {
		n, err := s.connectorRequests(ctx, s.list.Tunnels[name].MetricsPort)
		if err != nil {
			return fmt.Errorf("%s: %w", mtIslandConnectorName(name), err)
		}
		before[name] = n
	}
	get := func(u string) mtProbe {
		code, _, err := s.env.Public(ctx, u)
		return mtProbe{what: u, code: code, err: err}
	}
	var bad []string
	add := func(msg string) {
		if msg != "" {
			bad = append(bad, msg)
		}
	}
	for _, h := range s.gateHosts() {
		add(mtJudge(get("https://" + h.Host + "/")))
	}
	if ak := s.authentikHost(); ak != "" {
		add(mtJudgeStrict(get("https://" + ak + mtAuthentikHealthPath)))
	}
	add(mtJudgeStrict(get(s.list.Precision.UnlistedProbe)))
	for _, name := range tunnels {
		n, err := s.connectorRequests(ctx, s.list.Tunnels[name].MetricsPort)
		if err != nil {
			return fmt.Errorf("%s: %w", mtIslandConnectorName(name), err)
		}
		if n <= before[name] {
			bad = append(bad, fmt.Sprintf("%s served no request (%.0f before and after)", mtIslandConnectorName(name), n))
		}
	}
	if len(bad) > 0 {
		return fmt.Errorf("public gate: %s", strings.Join(bad, "; "))
	}
	return nil
}
