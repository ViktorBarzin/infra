package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
)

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
		s.list, s.win = list, &w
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
	if !resume && env.Preflight != nil {
		if err := env.Preflight(ctx); err != nil {
			return fmt.Errorf("preflight: %w", err)
		}
	}
	if err := s.loadTwins(ctx, !resume); err != nil {
		return err
	}
	if !resume {
		if err := s.dbPreflight(ctx); err != nil {
			return err
		}
	}
	steps := s.startWindowSteps()
	for _, app := range s.list.Apps {
		steps = append(steps, s.startAppSteps(app)...)
	}
	steps = append(steps, s.startEdgeSteps()...)
	if err := mtRunSteps(ctx, steps, s.record(ctx), env.Out); err != nil {
		return err
	}
	fmt.Fprintln(env.Out, "R730 safe to shut down")
	return nil
}

// appsPastTwin names the apps that end has moved past their twin step. A
// resumed start would put such an app back on its Twin with the island copy
// of the first move, which no longer holds the writes Sofia took since
// (start.resumable).
func (s *mtSession) appsPastTwin() []string {
	twin := mtStepIndex(mtAppOrder, "twin")
	var past []string
	for _, a := range s.list.Apps {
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
	for _, app := range s.list.Apps {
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
	}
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
		if err := s.deleteAll(ctx, mtIslandNamespace, "pods", mtIslandPostgresName, mtIslandGarageName); err != nil {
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
	blocks, err := s.env.Kube.List(ctx, "", "blockaffinities.crd.projectcalico.org", "")
	if err != nil {
		return err
	}
	if p.CalicoBlocks, err = mtParseCalicoBlocks(blocks, p.Node); err != nil {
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
			Name: "scale-down", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if s.win.Apps[key].Replicas == 0 {
					return false, nil
				}
				return s.deploymentAt(ctx, ns, app.Deployment, 0)
			},
			Run: func(ctx context.Context) error {
				if s.win.Apps[key].Replicas == 0 {
					d, err := s.deployment(ctx, ns, app.Deployment)
					if err != nil {
						return err
					}
					r := mtSpecReplicas(d)
					if r == 0 {
						r = 1
						fmt.Fprintf(s.env.Out, "  %s was at 0 replicas; end will bring it back at 1\n", key)
					}
					if err := s.updateApp(ctx, key, func(a *mtAppState) { a.Replicas = r }); err != nil {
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
			Name: "twin", App: key,
			Done: func(ctx context.Context) (bool, error) {
				if gone, err := s.absent(ctx, ns, "networkpolicies", tw.NetworkPolicy.Name); err != nil || gone {
					return false, err
				}
				return s.deploymentAt(ctx, ns, tw.Deployment.Name, 1)
			},
			Run: func(ctx context.Context) error {
				if err := mtApply(ctx, s.env.Kube, tw.NetworkPolicy); err != nil {
					return err
				}
				return mtApply(ctx, s.env.Kube, tw.Deployment)
			},
			Check: func(ctx context.Context) error {
				return s.poll(ctx, mtReadyTimeout, "twin "+tw.Deployment.Name+" available", func(ctx context.Context) (bool, error) {
					return s.deploymentAt(ctx, ns, tw.Deployment.Name, 1)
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
// row counts and marks the copy with a comment.
func (s *mtSession) copyDB(ctx context.Context, app mtApp, db mtDatabase) error {
	copyName := db.Secret + mtTwinSuffix
	key, password, err := s.singleKey(ctx, app.Namespace, copyName)
	if err != nil {
		return err
	}
	role := mtIdent(db.Owner)
	setup := fmt.Sprintf(`DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = %s) THEN CREATE ROLE %s LOGIN; END IF; END$$;
ALTER ROLE %s LOGIN PASSWORD %s;
DROP DATABASE IF EXISTS %s WITH (FORCE);
CREATE DATABASE %s OWNER %s;
`, mtLit(db.Owner), role, role, mtLit(string(password)), mtIdent(db.Name), mtIdent(db.Name), role)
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
	env := []corev1.EnvVar{mtSecretEnv("SRC_PASSWORD", db.Secret, key), mtSecretEnv("DST_PASSWORD", copyName, key)}
	uid := int64(26)
	pod := s.helperPod(app, mtPodName("mt-job-copy-db", db.Name), image, []string{"bash", "-c", script}, env, nil, nil, true, &uid)
	if err := s.runJob(ctx, pod); err != nil {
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
	edgePods := []string{mtIslandProxyName}
	for _, t := range tunnels {
		edgePods = append(edgePods, mtIslandConnectorName(t))
	}
	return []mtStep{
		{
			Name: "island-edge",
			Done: func(ctx context.Context) (bool, error) { return s.allPodsReady(ctx, mtIslandNamespace, edgePods...) },
			Run:  s.islandEdge,
			Check: func(ctx context.Context) error {
				return s.waitPods(ctx, mtIslandNamespace, edgePods...)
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

func (s *mtSession) tunnel(name string) (mtTunnel, error) {
	t, ok := s.list.Tunnels[name]
	if !ok {
		return mtTunnel{}, fmt.Errorf("tunnel %q is not in the list's tunnels", name)
	}
	return t, nil
}

// islandEdge copies each tunnel token into island and starts island-proxy
// and the island connectors.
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
	cm, pod, err := mtIslandProxy(p, s.list.Apps)
	if err != nil {
		return err
	}
	if err := mtApply(ctx, s.env.Kube, cm); err != nil {
		return err
	}
	return mtApply(ctx, s.env.Kube, pod)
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

// mtProbe is one gate request and its answer.
type mtProbe struct {
	what string
	code int
	err  error
}

func mtIsRedirect(code int) bool {
	switch code {
	case 301, 302, 303, 307, 308:
		return true
	}
	return false
}

// mtJudgeHosts judges the answers for one app's hosts. Each host must answer
// 200, except that a host may answer a redirect while another host of the
// same app answers 200. www.tatkovagradina.com is the case: the Cloudflare
// edge sends it to the apex with a 301 (stacks/tatkovagradina/domain.tf,
// com_redirect), so it never reaches a tunnel. The gates do not follow
// redirects and do not see Location, so the target is not checked.
func mtJudgeHosts(probes []mtProbe) []string {
	served := false
	for _, p := range probes {
		served = served || (p.err == nil && p.code == 200)
	}
	var bad []string
	for _, p := range probes {
		switch {
		case p.err != nil:
			bad = append(bad, fmt.Sprintf("%s: %v", p.what, p.err))
		case p.code == 200, served && mtIsRedirect(p.code):
		default:
			bad = append(bad, fmt.Sprintf("%s answered %d", p.what, p.code))
		}
	}
	return bad
}

// localGate asks island-proxy on the Precision, as a connector would, for
// every listed host and for the unlisted probe (mtJudgeHosts says what
// passes).
func (s *mtSession) localGate(ctx context.Context) error {
	ask := func(host, path string) (mtProbe, error) {
		out, err := s.nodeRun(ctx, "curl", "-sk", "-o", "/dev/null", "-w", "%{http_code}", "--max-time", "20",
			"--connect-to", "::127.0.0.1:443", "https://"+mtTraefikName+path, "-H", "Host: "+host)
		if err != nil {
			return mtProbe{}, err
		}
		p := mtProbe{what: host + path}
		code, cerr := strconv.Atoi(strings.TrimSpace(out))
		if cerr != nil || code == 0 {
			p.err = fmt.Errorf("no HTTP answer (curl wrote %q)", strings.TrimSpace(out))
		}
		p.code = code
		return p, nil
	}
	var bad []string
	for _, a := range s.list.Apps {
		var probes []mtProbe
		for _, h := range a.Hosts {
			p, err := ask(h, "/")
			if err != nil {
				return err
			}
			probes = append(probes, p)
		}
		bad = append(bad, mtJudgeHosts(probes)...)
	}
	host, path, err := mtLocalURL(s.list.Precision.UnlistedProbe)
	if err != nil {
		return err
	}
	p, err := ask(host, path)
	if err != nil {
		return err
	}
	if p.err == nil && p.code != 200 {
		p.err = fmt.Errorf("answered %d", p.code)
	}
	if p.err != nil {
		bad = append(bad, fmt.Sprintf("%s: %v", p.what, p.err))
	}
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

// publicGate proves the public path runs through the island: each listed
// host (as mtJudgeHosts allows) and the unlisted probe answer 200 through
// Cloudflare, and each island connector counted requests.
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
	for _, a := range s.list.Apps {
		var probes []mtProbe
		for _, h := range a.Hosts {
			probes = append(probes, get("https://"+h+"/"))
		}
		bad = append(bad, mtJudgeHosts(probes)...)
	}
	if p := get(s.list.Precision.UnlistedProbe); p.err != nil {
		bad = append(bad, fmt.Sprintf("%s: %v", p.what, p.err))
	} else if p.code != 200 {
		bad = append(bad, fmt.Sprintf("%s answered %d", p.what, p.code))
	}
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
