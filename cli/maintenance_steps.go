package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"sort"
	"strings"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// The window verbs (start, end, abort) are lists of mtStep. Each step reads
// live state to see whether its result is already in place, so a verb that
// stopped can run again and skip what is done (start.resumable).

// mtStep is one idempotent step. Done reads live state and says whether the
// step's result is already in place; Run makes the change; Check proves Run
// worked. A step with App "" is window-wide.
type mtStep struct {
	Name  string
	App   string
	Done  func(ctx context.Context) (bool, error)
	Run   func(ctx context.Context) error
	Check func(ctx context.Context) error
}

func (s mtStep) label() string {
	if s.App == "" {
		return "window"
	}
	return s.App
}

// mtRunSteps runs steps in order. A step whose Done reports true is not run
// again. After Run and Check pass, record saves progress. The first error
// stops the run and names the step and the app; earlier steps stay in place
// for abort (start.order).
func mtRunSteps(ctx context.Context, steps []mtStep, record func(mtStep) error, log io.Writer) error {
	for _, s := range steps {
		fail := func(err error) error { return fmt.Errorf("step %s (%s): %w", s.Name, s.label(), err) }
		if err := ctx.Err(); err != nil {
			return fail(err)
		}
		done := false
		if s.Done != nil {
			d, err := s.Done(ctx)
			if err != nil {
				return fail(err)
			}
			done = d
		}
		if done {
			fmt.Fprintf(log, "  %-22s %-32s already done\n", s.Name, s.label())
		} else {
			fmt.Fprintf(log, "  %-22s %-32s running\n", s.Name, s.label())
			if s.Run != nil {
				if err := s.Run(ctx); err != nil {
					return fail(err)
				}
			}
			if s.Check != nil {
				if err := s.Check(ctx); err != nil {
					return fail(fmt.Errorf("check: %w", err))
				}
			}
		}
		if record != nil {
			if err := record(s); err != nil {
				return fail(fmt.Errorf("save progress: %w", err))
			}
		}
	}
	return nil
}

// mtWindowEnv is everything the window verbs touch outside their own logic.
// Main builds it from the real adapters; tests build it from fakes.
type mtWindowEnv struct {
	List     mtList
	ListYAML []byte
	Kube     mtKube
	Marker   mtMarker
	HA       mtHA
	Node     mtNode
	Public   mtPublicGet
	Now      func() time.Time
	Sleep    func(time.Duration)
	Out      io.Writer
	// Closing keeps a window whose marker is clear until its last steps on
	// the Precision finish, so end can run again after the marker is gone.
	Closing mtClosingNote
	// Plan is the check verb's logic: the moved set, each Twin and what
	// blocks a window. start runs it once for a new window.
	Plan func(ctx context.Context) (mtCheckReport, error)
	// Twins builds the Twins of the saved moved set from one read of the
	// live cluster, keyed by mtApp.key(). resume, end and abort use it.
	Twins func(ctx context.Context, list mtList, apps []mtApp) (map[string]mtTwin, []mtBlocker, error)
	// Buckets lists the Garage buckets a key may write.
	Buckets func(ctx context.Context, accessKeyID string) ([]string, error)
	// Quiet is the quiet gate (start.quiet-gate): an error names the
	// other users active on the devvm, or says it cannot tell. start and
	// drill outage skip it when DespiteUsers is set.
	Quiet        func(ctx context.Context) error
	DespiteUsers bool
	// Drills keeps each Drill batch's last result (drill.ladder).
	Drills mtDrillRecords
}

// Progress names. A window-wide step records under mtWindowKey in
// mtWindow.Apps; an app's under mtApp.key(). Reached only moves forward.
const mtWindowKey = "window"

// A Twin trial runs trial-wait in place of placement and trial-teardown
// and island-wipe among the close steps; drill outage runs outage-cut and
// outage-hold after public-gate. trial-copy and trial-twin are a trial's
// only app steps, so they come last: abort and resume read the order of
// a real window's steps alone.
var mtWindowOrder = []string{
	"marker", "wake", "tether-pause", "island-base", "island-services", "placement", "trial-wait", "island-edge", "local-gate", "sofia-connectors-off", "public-gate",
	"outage-cut", "outage-hold", "trial-teardown",
	"connectors-back", "island-down", "island-wipe", "marker-clear", "tether-resume", "precision-off", "closing-clear",
}

var mtAppOrder = []string{
	"secret-copies", "suspend-cronjobs", "sablier-off", "scale-down", "copy-db", "copy-pvc", "copy-buckets", "twin",
	"twin-down", "restore-db", "restore-pvc", "restore-buckets", "cleanup-app", "undo-app",
	"trial-copy", "trial-twin",
}

func mtStepIndex(order []string, step string) int {
	for i, s := range order {
		if s == step {
			return i
		}
	}
	return -1
}

func mtOrderFor(key string) []string {
	if key == mtWindowKey {
		return mtWindowOrder
	}
	return mtAppOrder
}

const (
	mtTetherTimer  = "physical-node-tether.timer"
	mtWakeTimeout  = 15 * time.Minute
	mtReadyTimeout = 10 * time.Minute
	mtJobTimeout   = 30 * time.Minute
	mtPowerTimeout = 5 * time.Minute
	// mtPlacementTimeout is how long start lets the scheduler settle the
	// Twins (tier.placement).
	mtPlacementTimeout = 5 * time.Minute
	mtPollEvery        = 5 * time.Second
	mtPowerOffGrace    = 30 * time.Second
	mtCopiedNote       = "maintenance.viktorbarzin.me/copied"
	mtBucketsNote      = "maintenance.viktorbarzin.me/buckets-copied"
	mtSofiaPGHost      = "postgresql.dbaas.svc.cluster.local"
	mtSofiaGarageURL   = "http://garage.garage.svc.cluster.local:3900"
)

// mtSession is one run of a window verb.
type mtSession struct {
	env  mtWindowEnv
	list mtList
	win  *mtWindow
	// moved is the window's moved set in start order (Authentik, then
	// restart group, then key): the plan's for a new window, the saved
	// win.Set after that.
	moved []mtApp
	twins map[string]mtTwin
	// marker is the marker as the verb found it, kept current by the marker
	// steps, so each Cloudflare call is made once.
	marker mtMarkerState
	// A Drill batch's Protected-host probes (drill.pass): armed once
	// armDrill wraps Sleep, drillLast the last probe, drifted the hosts
	// already noted.
	armed     bool
	drillLast time.Time
	drifted   map[string]bool
	// keptOn are the T3 threads precision-off found running on the
	// Precision, so it left the Precision on (see tailSteps).
	keptOn []string
}

// windowID is the window's start time, which names its copies and stamps.
func (s *mtSession) windowID() string { return s.win.StartedAt.UTC().Format(time.RFC3339) }

func (s *mtSession) reached(key, step string) bool {
	order := mtOrderFor(key)
	cur := mtStepIndex(order, s.win.Apps[key].Reached)
	return cur >= 0 && cur >= mtStepIndex(order, step)
}

// record saves progress after a step. It never moves Reached back, and it
// writes nothing when Reached does not change. Once the marker is cleared,
// progress stays in memory: Marker.Save would open the window again.
func (s *mtSession) record(ctx context.Context) func(mtStep) error {
	return func(st mtStep) error {
		// A Drill batch probes its Protected hosts between steps too.
		s.protectedTick(ctx)
		key := st.App
		if key == "" {
			key = mtWindowKey
		}
		order := mtOrderFor(key)
		if mtStepIndex(order, st.Name) <= mtStepIndex(order, s.win.Apps[key].Reached) {
			return nil
		}
		a := s.win.Apps[key]
		a.Reached = st.Name
		s.win.Apps[key] = a
		if s.reached(mtWindowKey, "marker-clear") {
			return nil
		}
		return s.env.Marker.Save(ctx, *s.win)
	}
}

func (s *mtSession) updateApp(ctx context.Context, key string, fn func(*mtAppState)) error {
	a := s.win.Apps[key]
	fn(&a)
	s.win.Apps[key] = a
	return s.env.Marker.Save(ctx, *s.win)
}

// loadTwins builds the Twins of the saved moved set from one read of the
// cluster. resume, end and abort only need the names and data lists, so a
// blocker does not stop them.
func (s *mtSession) loadTwins(ctx context.Context) error {
	twins, _, err := s.env.Twins(ctx, s.list, s.moved)
	if err != nil {
		return fmt.Errorf("build the Twins: %w", err)
	}
	for _, a := range s.moved {
		if _, ok := twins[a.key()]; !ok {
			return fmt.Errorf("build the Twins: no Twin for %s", a.key())
		}
	}
	s.twins = twins
	return nil
}

// usedTunnels are the tunnels that serve a moved host, sorted.
func (s *mtSession) usedTunnels() []string {
	seen := map[string]bool{}
	for _, a := range s.moved {
		for _, r := range a.Routes {
			if r.Tunnel != "" {
				seen[r.Tunnel] = true
			}
		}
	}
	out := make([]string, 0, len(seen))
	for t := range seen {
		out = append(out, t)
	}
	sort.Strings(out)
	return out
}

// ---- waiting ---------------------------------------------------------------

// poll calls cond until it is true or timeout passes. A not-found answer
// counts as "not yet".
func (s *mtSession) poll(ctx context.Context, timeout time.Duration, what string, cond func(context.Context) (bool, error)) error {
	deadline := s.env.Now().Add(timeout)
	for {
		ok, err := cond(ctx)
		if err != nil && !errors.Is(err, errMtNotFound) {
			return fmt.Errorf("%s: %w", what, err)
		}
		if ok {
			return nil
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if !s.env.Now().Before(deadline) {
			return fmt.Errorf("%s: not reached after %s", what, timeout)
		}
		s.env.Sleep(mtPollEvery)
	}
}

// nodeReady says whether the Precision is a Ready node; a node not in the
// cluster is not Ready.
func (s *mtSession) nodeReady(ctx context.Context) (bool, error) {
	n, err := mtGetInto[corev1.Node](ctx, s.env.Kube, "", "nodes", s.list.Precision.Node)
	if mtIsNotFound(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	for _, c := range n.Status.Conditions {
		if c.Type == corev1.NodeReady {
			return c.Status == corev1.ConditionTrue, nil
		}
	}
	return false, nil
}

func (s *mtSession) podReady(ctx context.Context, ns, name string) (bool, error) {
	p, err := mtGetInto[corev1.Pod](ctx, s.env.Kube, ns, "pods", name)
	if err != nil {
		return false, err
	}
	for _, c := range p.Status.Conditions {
		if c.Type == corev1.PodReady {
			return c.Status == corev1.ConditionTrue, nil
		}
	}
	return false, nil
}

func (s *mtSession) allPodsReady(ctx context.Context, ns string, names ...string) (bool, error) {
	for _, n := range names {
		ok, err := s.podReady(ctx, ns, n)
		if errors.Is(err, errMtNotFound) {
			return false, nil
		}
		if err != nil || !ok {
			return false, err
		}
	}
	return true, nil
}

func (s *mtSession) waitPods(ctx context.Context, ns string, names ...string) error {
	return s.poll(ctx, mtReadyTimeout, fmt.Sprintf("pods %s/%s ready", ns, strings.Join(names, ",")), func(ctx context.Context) (bool, error) {
		return s.allPodsReady(ctx, ns, names...)
	})
}

func mtIsNotFound(err error) bool { return errors.Is(err, errMtNotFound) }

func (s *mtSession) absent(ctx context.Context, ns, resource, name string) (bool, error) {
	_, err := s.env.Kube.Get(ctx, ns, resource, name)
	if errors.Is(err, errMtNotFound) {
		return true, nil
	}
	return false, err
}

func (s *mtSession) deployment(ctx context.Context, ns, name string) (appsv1.Deployment, error) {
	return mtGetInto[appsv1.Deployment](ctx, s.env.Kube, ns, "deployments", name)
}

func mtSpecReplicas(d appsv1.Deployment) int32 {
	if d.Spec.Replicas == nil {
		return 1
	}
	return *d.Spec.Replicas
}

// deploymentAt says whether a Deployment runs want replicas: none left for
// 0, else want available.
func (s *mtSession) deploymentAt(ctx context.Context, ns, name string, want int32) (bool, error) {
	d, err := s.deployment(ctx, ns, name)
	if mtIsNotFound(err) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if mtSpecReplicas(d) != want {
		return false, nil
	}
	if want == 0 {
		return d.Status.Replicas == 0, nil
	}
	return d.Status.AvailableReplicas >= want && d.Status.UpdatedReplicas >= want, nil
}

func (s *mtSession) scaleAndWait(ctx context.Context, ns, name string, want int32) error {
	if err := s.env.Kube.Scale(ctx, ns, "deployments", name, want); err != nil {
		return err
	}
	return s.poll(ctx, mtReadyTimeout, fmt.Sprintf("deployment %s/%s at %d", ns, name, want), func(ctx context.Context) (bool, error) {
		return s.deploymentAt(ctx, ns, name, want)
	})
}

func (s *mtSession) cronJob(ctx context.Context, ns, name string) (batchv1.CronJob, error) {
	return mtGetInto[batchv1.CronJob](ctx, s.env.Kube, ns, "cronjobs", name)
}

// ---- writes ----------------------------------------------------------------

func mtApply[T any](ctx context.Context, kube mtKube, obj T) error {
	b, err := mtYAML(obj)
	if err != nil {
		return err
	}
	return kube.Apply(ctx, b)
}

func (s *mtSession) deleteAll(ctx context.Context, ns, resource string, names ...string) error {
	for _, n := range names {
		if err := s.env.Kube.Delete(ctx, ns, resource, n); err != nil && !errors.Is(err, errMtNotFound) {
			return fmt.Errorf("delete %s %s/%s: %w", resource, ns, n, err)
		}
	}
	return nil
}

func mtSuspendPatch(suspend bool) []byte {
	return []byte(fmt.Sprintf(`{"spec":{"suspend":%t}}`, suspend))
}

func mtAnnotatePatch(key, value string) ([]byte, error) {
	return json.Marshal(map[string]map[string]map[string]string{"metadata": {"annotations": {key: value}}})
}

// secretValue reads one key of a live Secret.
func (s *mtSession) secretValue(ctx context.Context, ns, name, key string) ([]byte, error) {
	sec, err := mtGetInto[corev1.Secret](ctx, s.env.Kube, ns, "secrets", name)
	if err != nil {
		return nil, err
	}
	v, ok := sec.Data[key]
	if !ok {
		return nil, fmt.Errorf("Secret %s/%s has no key %s", ns, name, key)
	}
	return v, nil
}

// dbPassword reads the role password of db: from the Twin's Secret copy
// when fromCopy (the island role's, taken at start), else from the live
// Secret (Sofia's, which may have rotated). A key that holds a URL gives the
// password inside it.
func (s *mtSession) dbPassword(ctx context.Context, ns string, db mtDatabase, fromCopy bool) ([]byte, error) {
	name := db.Secret
	if fromCopy {
		name += mtTwinSuffix
	}
	v, err := s.secretValue(ctx, ns, name, db.Key)
	if err != nil {
		return nil, err
	}
	if !db.KeyHoldsURL {
		return v, nil
	}
	pass, ok := mtURLPassword(string(v))
	if !ok {
		return nil, fmt.Errorf("Secret %s/%s key %s holds no URL with a password", ns, name, db.Key)
	}
	return []byte(pass), nil
}

// mtURLPassword is the password in a URL's userinfo, read by hand as
// mtParsePostgresURL does, since a password may hold characters url.Parse
// refuses.
func mtURLPassword(raw string) (string, bool) {
	_, rest, ok := strings.Cut(raw, "://")
	if !ok {
		return "", false
	}
	if i := strings.IndexAny(rest, "?#"); i >= 0 {
		rest = rest[:i]
	}
	at := strings.LastIndex(rest, "@")
	if at < 0 {
		return "", false
	}
	_, pass, ok := strings.Cut(rest[:at], ":")
	if !ok || pass == "" {
		return "", false
	}
	if p, err := url.PathUnescape(pass); err == nil {
		pass = p
	}
	return pass, true
}

// mtDBSecretName is the transient Secret that hands a database job pod the
// two role passwords.
func mtDBSecretName(db mtDatabase) string { return mtPodName("mt-db", db.Name) }

// dbSecret writes the transient Secret of a database job: SRC_PASSWORD for
// the side pg_dump reads, DST_PASSWORD for the side pg_restore writes.
func (s *mtSession) dbSecret(ctx context.Context, app mtApp, db mtDatabase, src, dst []byte) error {
	return mtApply(ctx, s.env.Kube, corev1.Secret{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Secret"},
		ObjectMeta: metav1.ObjectMeta{Name: mtDBSecretName(db), Namespace: app.Namespace, Labels: mtHelperLabels(app)},
		Data:       map[string][]byte{"SRC_PASSWORD": src, "DST_PASSWORD": dst},
	})
}

// dbSecretNames are the transient database Secrets of a Twin, for cleanup.
func mtDBSecretNames(tw mtTwin) []string {
	var out []string
	for _, db := range tw.Databases {
		out = append(out, mtDBSecretName(db))
	}
	return out
}

// ---- pods the CLI runs -----------------------------------------------------

var mtPodNameBad = lazyRegexp(`[^a-z0-9-]+`)

// mtPodName makes a pod name from parts: lower case, [a-z0-9-], 63 chars.
func mtPodName(parts ...string) string {
	n := mtPodNameBad().ReplaceAllString(strings.ToLower(strings.Join(parts, "-")), "-")
	if len(n) > 63 {
		n = n[:63]
	}
	return strings.Trim(n, "-")
}

func mtSecretEnv(name, secret, key string) corev1.EnvVar {
	return corev1.EnvVar{Name: name, ValueFrom: &corev1.EnvVarSource{SecretKeyRef: &corev1.SecretKeySelector{
		LocalObjectReference: corev1.LocalObjectReference{Name: secret}, Key: key,
	}}}
}

// mtHelperLabels mark a helper pod as the CLI's. They leave out
// island-twin, so the Twin's NetworkPolicy and the app's Service skip it.
func mtHelperLabels(app mtApp) map[string]string {
	return map[string]string{mtManagedByLabel: mtManagedBy, mtAppLabel: mtAppLabelValue(app)}
}

// trial says whether the session is a Twin trial (drill.trial).
func (s *mtSession) trial() bool {
	return s.win != nil && s.win.Drill != nil && s.win.Drill.Batch == mtDrillTrial
}

// mtHelperPod is a pod the CLI starts in an app namespace: a one-shot job
// (restartPolicy Never, it exits) or a holder for kubectl exec (it sleeps).
// onNode pins it to the Precision.
func (s *mtSession) helperPod(app mtApp, name, image string, command []string, env []corev1.EnvVar, vols []corev1.Volume, mounts []corev1.VolumeMount, onNode bool, uid *int64) corev1.Pod {
	spec := corev1.PodSpec{
		RestartPolicy: corev1.RestartPolicyNever,
		Volumes:       vols,
		Containers: []corev1.Container{{
			Name:         "work",
			Image:        image,
			Command:      command,
			Env:          env,
			VolumeMounts: mounts,
			Resources:    mtiMemory("512Mi"),
		}},
	}
	if s.trial() {
		// It runs beside the Sofia app, under its namespace's quota.
		spec.Containers[0].Resources = mtTrialRequests(spec.Containers[0].Resources)
	}
	if uid != nil {
		spec.Containers[0].SecurityContext = mtiRunAs(*uid)
	}
	if onNode {
		mtiOnNode(&spec, s.list.Precision.Node)
	}
	return corev1.Pod{
		TypeMeta:   metav1.TypeMeta{APIVersion: "v1", Kind: "Pod"},
		ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: app.Namespace, Labels: mtHelperLabels(app)},
		Spec:       spec,
	}
}

// runJob starts a one-shot pod, waits for it to finish, and deletes it.
// A pod left by an earlier run is deleted first, since a pod is immutable.
func (s *mtSession) runJob(ctx context.Context, pod corev1.Pod) error {
	ns, name := pod.Namespace, pod.Name
	if err := s.deleteAll(ctx, ns, "pods", name); err != nil {
		return err
	}
	if err := mtApply(ctx, s.env.Kube, pod); err != nil {
		return err
	}
	var failed bool
	err := s.poll(ctx, mtJobTimeout, fmt.Sprintf("pod %s/%s to finish", ns, name), func(ctx context.Context) (bool, error) {
		p, err := mtGetInto[corev1.Pod](ctx, s.env.Kube, ns, "pods", name)
		if err != nil {
			return false, err
		}
		switch p.Status.Phase {
		case corev1.PodSucceeded:
			return true, nil
		case corev1.PodFailed:
			failed = true
			return true, nil
		}
		return false, nil
	})
	if err != nil {
		return err
	}
	if failed {
		return fmt.Errorf("pod %s/%s failed; read `kubectl -n %s logs %s`, then delete it", ns, name, ns, name)
	}
	return s.deleteAll(ctx, ns, "pods", name)
}

func (s *mtSession) exec(ctx context.Context, ns, pod, container string, stdin string, argv ...string) (string, error) {
	var out strings.Builder
	var in io.Reader
	if stdin != "" {
		in = strings.NewReader(stdin)
	}
	if err := s.env.Kube.Exec(ctx, ns, pod, container, argv, in, &out); err != nil {
		return out.String(), fmt.Errorf("exec %s/%s %s: %w", ns, pod, argv[0], err)
	}
	return out.String(), nil
}

// ---- Postgres --------------------------------------------------------------

func mtIdent(s string) string { return `"` + strings.ReplaceAll(s, `"`, `""`) + `"` }
func mtLit(s string) string   { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }

// mtCountsSQL lists every table with its exact row count, one per line as
// schema.table|count, so two databases compare line by line.
const mtCountsSQL = `SELECT n.nspname || '.' || c.relname,
  (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM %I.%I', n.nspname, c.relname), false, true, '')))[1]::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg_toast%'
ORDER BY 1;
`

func mtPSQLArgv(host, db string) []string {
	return []string{"psql", "-X", "-h", host, "-U", "postgres", "-d", db, "-v", "ON_ERROR_STOP=1", "-tA"}
}

// islandSQL runs SQL in island-postgres as the local superuser.
func (s *mtSession) islandSQL(ctx context.Context, db, sql string) (string, error) {
	return s.exec(ctx, mtIslandNamespace, mtIslandPostgresName, "postgres", sql, mtPSQLArgv(mtIslandPGSocket, db)...)
}

// sofiaPrimary is the pod behind Service dbaas/postgresql, the one apps
// use, as planDBExec finds it.
func mtSofiaPrimary(ctx context.Context, kube mtKubeReader) (corev1.Pod, error) {
	svc, err := mtGetInto[corev1.Service](ctx, kube, "dbaas", "services", "postgresql")
	if err != nil {
		return corev1.Pod{}, fmt.Errorf("Service dbaas/postgresql: %w", err)
	}
	return mtSofiaPrimaryOf(ctx, kube, svc)
}

// mtSofiaPrimaryOf is the one pod Service svc selects.
func mtSofiaPrimaryOf(ctx context.Context, kube mtKubeReader, svc corev1.Service) (corev1.Pod, error) {
	raw, err := json.Marshal(svc.Spec.Selector)
	if err != nil {
		return corev1.Pod{}, err
	}
	sel, err := labelSelectorFromService(string(raw))
	if err != nil {
		return corev1.Pod{}, err
	}
	body, err := kube.List(ctx, "dbaas", "pods", sel)
	if err != nil {
		return corev1.Pod{}, err
	}
	var pods mtObjList[corev1.Pod]
	if err := json.Unmarshal(body, &pods); err != nil {
		return corev1.Pod{}, err
	}
	if len(pods.Items) != 1 {
		return corev1.Pod{}, fmt.Errorf("Service dbaas/postgresql selects %d pods, want 1", len(pods.Items))
	}
	return pods.Items[0], nil
}

func (s *mtSession) sofiaPrimary(ctx context.Context) (corev1.Pod, error) {
	return mtSofiaPrimary(ctx, s.env.Kube)
}

// mtSofiaSQL runs SQL on the Sofia primary as postgres. check uses it for
// read-only queries; the window verbs through sofiaSQL.
func mtSofiaSQL(ctx context.Context, kube mtKubeReader, db, sql string) (string, error) {
	pod, err := mtSofiaPrimary(ctx, kube)
	if err != nil {
		return "", err
	}
	return mtPrimarySQL(ctx, kube, pod, db, sql)
}

// mtPrimarySQL runs SQL as postgres in pod, the Sofia primary.
func mtPrimarySQL(ctx context.Context, kube mtKubeReader, pod corev1.Pod, db, sql string) (string, error) {
	argv := []string{"psql", "-X", "-U", "postgres", "-d", db, "-v", "ON_ERROR_STOP=1", "-tA"}
	var out strings.Builder
	if err := kube.Exec(ctx, "dbaas", pod.Name, "postgres", argv, strings.NewReader(sql), &out); err != nil {
		return out.String(), fmt.Errorf("exec dbaas/%s psql: %w", pod.Name, err)
	}
	return out.String(), nil
}

// sofiaSQL runs SQL on the Sofia primary as postgres.
func (s *mtSession) sofiaSQL(ctx context.Context, db, sql string) (string, error) {
	return mtSofiaSQL(ctx, s.env.Kube, db, sql)
}

// postgresImage is the image of the Sofia primary's postgres container, so
// the island and the dump pods run the same PostgreSQL as CNPG.
func (s *mtSession) postgresImage(ctx context.Context) (string, error) {
	pod, err := s.sofiaPrimary(ctx)
	if err != nil {
		return "", err
	}
	for _, c := range pod.Spec.Containers {
		if c.Name == "postgres" {
			return c.Image, nil
		}
	}
	return "", fmt.Errorf("pod dbaas/%s has no postgres container", pod.Name)
}

func mtCommentSQL(db string) string {
	return fmt.Sprintf("SELECT coalesce(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = %s;\n", mtLit(db))
}

func mtParseCounts(out string) map[string]string {
	m := map[string]string{}
	for _, line := range strings.Split(out, "\n") {
		if k, v, ok := strings.Cut(strings.TrimSpace(line), "|"); ok {
			m[k] = v
		}
	}
	return m
}

// mtCompareCounts names every table whose count differs.
func mtCompareCounts(from, to map[string]string) error {
	var diff []string
	for k, v := range from {
		if to[k] != v {
			diff = append(diff, fmt.Sprintf("%s: %s vs %s", k, v, to[k]))
		}
	}
	for k, v := range to {
		if _, ok := from[k]; !ok {
			diff = append(diff, fmt.Sprintf("%s: missing vs %s", k, v))
		}
	}
	if len(diff) == 0 {
		return nil
	}
	sort.Strings(diff)
	return fmt.Errorf("row counts differ: %s", strings.Join(diff, "; "))
}

// ---- files -----------------------------------------------------------------

// mtSumScript lists sha256 sums of every file under /data, sorted.
const mtSumScript = `cd /data && find . -type f -print0 | sort -z | xargs -0 -r sha256sum`

// mtIntegrityScriptFor runs PRAGMA integrity_check on every file with the
// 16-byte SQLite header ("SQLite format 3" and a NUL). open is how sqlite3
// names the file "$f".
func mtIntegrityScriptFor(open string) string {
	return `cd /data && find . -type f | while IFS= read -r f; do
  if [ "$(head -c 16 "$f" | tr '\000' '@')" = "SQLite format 3@" ]; then
    r=$(sqlite3 ` + open + ` 'PRAGMA integrity_check;') || { echo "$f: sqlite3 failed"; exit 1; }
    [ "$r" = ok ] || { echo "$f: $r"; exit 1; }
    echo "$f: ok"
  fi
done`
}

// mtIntegrityScript checks the files on a writable volume.
var mtIntegrityScript = mtIntegrityScriptFor(`"$f"`)

// mtIntegrityScriptRO checks the files on a read-only mount. A WAL-mode
// database with no -shm file cannot be opened read-only, so the file opens
// as immutable, which needs no lock and no -shm.
var mtIntegrityScriptRO = mtIntegrityScriptFor(`"file:$f?mode=ro&immutable=1"`)

// mtClearScript empties /data, so a mirror leaves no stale file behind
// (no old SQLite -wal or -shm).
const mtClearScript = `find /data -mindepth 1 -delete`

// copyPVC copies one volume between two holder pods: clear the receiver,
// stream tar through kubectl exec, then compare sha256 lists when sums (a
// Twin trial copies a volume Sofia still writes, so its lists differ and
// it skips them). check adds the
// SQLite integrity check, first on the sender, before the receiver loses
// anything, then on the receiver. end uses it: the Sofia volume has no
// prewindow copy, so a corrupt island copy must never replace it.
func (s *mtSession) copyPVC(ctx context.Context, ns, sender, receiver string, check, sums bool) error {
	if check {
		if out, err := s.exec(ctx, ns, sender, "work", "", "sh", "-c", mtIntegrityScriptRO); err != nil {
			return fmt.Errorf("integrity check of the copy on %s, before anything was cleared: %w: %s", sender, err, strings.TrimSpace(out))
		}
	}
	if _, err := s.exec(ctx, ns, receiver, "work", "", "sh", "-c", mtClearScript); err != nil {
		return err
	}
	pr, pw := io.Pipe()
	sendErr := make(chan error, 1)
	go func() {
		err := s.env.Kube.Exec(ctx, ns, sender, "work", []string{"tar", "-C", "/data", "-cf", "-", "."}, nil, pw)
		pw.CloseWithError(err)
		sendErr <- err
	}()
	recvErr := s.env.Kube.Exec(ctx, ns, receiver, "work", []string{"tar", "-C", "/data", "-xpf", "-"}, pr, io.Discard)
	pr.CloseWithError(recvErr)
	if err := <-sendErr; err != nil {
		return fmt.Errorf("tar from %s: %w", sender, err)
	}
	if recvErr != nil {
		return fmt.Errorf("tar into %s: %w", receiver, recvErr)
	}
	if sums {
		a, err := s.exec(ctx, ns, sender, "work", "", "sh", "-c", mtSumScript)
		if err != nil {
			return err
		}
		b, err := s.exec(ctx, ns, receiver, "work", "", "sh", "-c", mtSumScript)
		if err != nil {
			return err
		}
		if a != b {
			return fmt.Errorf("sha256 lists of %s and %s differ", sender, receiver)
		}
	}
	if check {
		if out, err := s.exec(ctx, ns, receiver, "work", "", "sh", "-c", mtIntegrityScript); err != nil {
			return fmt.Errorf("integrity check: %w: %s", err, strings.TrimSpace(out))
		}
	}
	return nil
}

// holderPods starts a sender and a receiver that sleep, for copyPVC.
// fromCopy says which side mounts the PVC copy: false at start (Sofia sends),
// true at end (the Precision sends). senderNode, when set, pins a Sofia
// sender to the node of the pod that mounts the volume: a Twin trial copies
// while that pod runs, and a ReadWriteOnce volume attaches to one node.
func (s *mtSession) holderPods(ctx context.Context, app mtApp, pvc string, fromCopy bool, senderNode string) (string, string, error) {
	copyName := pvc + mtTwinSuffix
	sender, receiver := mtPodName("mt-send", pvc), mtPodName("mt-recv", pvc)
	mk := func(name, claim string, onNode, readOnly bool) corev1.Pod {
		vols := []corev1.Volume{{Name: "data", VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: claim, ReadOnly: readOnly}}}}
		mounts := []corev1.VolumeMount{{Name: "data", MountPath: "/data", ReadOnly: readOnly}}
		return s.helperPod(app, name, mtiJobImage, []string{"sleep", "86400"}, nil, vols, mounts, onNode, nil)
	}
	var pods []corev1.Pod
	if fromCopy {
		pods = []corev1.Pod{mk(sender, copyName, true, true), mk(receiver, pvc, false, false)}
	} else {
		pods = []corev1.Pod{mk(sender, pvc, false, true), mk(receiver, copyName, true, false)}
		if senderNode != "" {
			pods[0].Spec.NodeSelector = map[string]string{"kubernetes.io/hostname": senderNode}
		}
	}
	for _, p := range pods {
		if err := s.deleteAll(ctx, p.Namespace, "pods", p.Name); err != nil {
			return "", "", err
		}
		if err := mtApply(ctx, s.env.Kube, p); err != nil {
			return "", "", err
		}
	}
	if err := s.waitPods(ctx, app.Namespace, sender, receiver); err != nil {
		return "", "", err
	}
	return sender, receiver, nil
}

// ---- buckets ---------------------------------------------------------------

// rcloneEnv configures remotes sofia and island with the key from the
// Twin's Secret copy.
func (s *mtSession) rcloneEnv(k mtBucketKey) []corev1.EnvVar {
	copyName := k.Secret + mtTwinSuffix
	var env []corev1.EnvVar
	for _, r := range []struct{ name, url string }{{"SOFIA", mtSofiaGarageURL}, {"ISLAND", "http://" + s.list.Precision.NodeIP + ":3900"}} {
		p := "RCLONE_CONFIG_" + r.name + "_"
		env = append(env,
			corev1.EnvVar{Name: p + "TYPE", Value: "s3"},
			corev1.EnvVar{Name: p + "PROVIDER", Value: "Other"},
			corev1.EnvVar{Name: p + "ENDPOINT", Value: r.url},
			corev1.EnvVar{Name: p + "REGION", Value: "garage"},
			corev1.EnvVar{Name: p + "FORCE_PATH_STYLE", Value: "true"},
			mtSecretEnv(p+"ACCESS_KEY_ID", copyName, k.IDKey),
			mtSecretEnv(p+"SECRET_ACCESS_KEY", copyName, k.SecretKey),
		)
	}
	return env
}

// mirrorBuckets runs rclone sync (which deletes extra objects) then, when
// verify, rclone check for each bucket, in a pod on the Precision. A Twin
// trial mirrors buckets Sofia still writes, so it does not verify.
func (s *mtSession) mirrorBuckets(ctx context.Context, app mtApp, k mtBucketKey, buckets []string, from, to string, verify bool) error {
	if len(buckets) == 0 {
		return nil
	}
	var script strings.Builder
	script.WriteString("set -e\n")
	for _, b := range buckets {
		q := shellQuote(b)
		fmt.Fprintf(&script, "rclone sync %s:%s %s:%s\n", from, q, to, q)
		if verify {
			fmt.Fprintf(&script, "rclone check %s:%s %s:%s\n", from, q, to, q)
		}
	}
	pod := s.helperPod(app, mtPodName("mt-job-rclone", from, k.AccessKeyID), mtiRcloneImage, []string{"sh", "-c", script.String()}, s.rcloneEnv(k), nil, nil, true, nil)
	return s.runJob(ctx, pod)
}

// ---- the Precision ---------------------------------------------------------

func (s *mtSession) nodeRun(ctx context.Context, argv ...string) (string, error) {
	return s.env.Node.Run(ctx, argv...)
}

func (s *mtSession) tetherActive(ctx context.Context) (bool, error) {
	out, err := s.nodeRun(ctx, "sh", "-c", "systemctl is-active "+mtTetherTimer+" || true")
	if err != nil {
		return false, err
	}
	return strings.TrimSpace(out) == "active", nil
}
