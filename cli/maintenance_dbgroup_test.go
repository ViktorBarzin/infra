package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"reflect"
	"slices"
	"strings"
	"testing"

	appsv1 "k8s.io/api/apps/v1"
	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// Database groups and Stopped writers (spec 005 db.group,
// move.stopped-writer, user story 7), found by the first drill of
// 2027-01-01: chess-coach-engine and chess-coach-jobs kept writing
// chess_coach after chess-coach stopped, and basket-worker kept writing
// basket from Sofia.

// ---- the walk --------------------------------------------------------------

// mtTestDBDeploy is a Deployment that reads a Postgres URL from Secret
// secret key url. nfs keeps it in Sofia (move.rules).
func mtTestDBDeploy(ns, name string, nfs bool, secrets ...string) appsv1.Deployment {
	one := int32(1)
	c := corev1.Container{Name: "app", Image: "example/" + name + ":1", Resources: corev1.ResourceRequirements{
		Limits: corev1.ResourceList{corev1.ResourceMemory: resource.MustParse("128Mi")}}}
	for i, s := range secrets {
		c.Env = append(c.Env, corev1.EnvVar{Name: []string{"DATABASE_URL", "OTHER_DATABASE_URL"}[i], ValueFrom: &corev1.EnvVarSource{
			SecretKeyRef: &corev1.SecretKeySelector{LocalObjectReference: corev1.LocalObjectReference{Name: s}, Key: "url"}}})
	}
	spec := corev1.PodSpec{Containers: []corev1.Container{c}}
	if nfs {
		spec.Volumes = []corev1.Volume{{Name: "share", VolumeSource: corev1.VolumeSource{NFS: &corev1.NFSVolumeSource{Server: "nfs", Path: "/x"}}}}
	}
	labels := map[string]string{"app": name}
	return appsv1.Deployment{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns, Labels: labels},
		Spec: appsv1.DeploymentSpec{Replicas: &one, Selector: &metav1.LabelSelector{MatchLabels: labels},
			Template: corev1.PodTemplateSpec{ObjectMeta: metav1.ObjectMeta{Labels: labels}, Spec: spec}}}
}

func mtTestDBSecret(ns, name, db string) corev1.Secret {
	return corev1.Secret{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: ns}, Data: map[string][]byte{
		"url": []byte("postgresql://" + db + ":fake@pg-cluster-rw.dbaas.svc.cluster.local:5432/" + db)}}
}

// mtAddChess adds namespace chess: chess-coach, chess-coach-engine and
// chess-coach-jobs all use chess_coach, and chess-writer, which mounts
// NFS and so stays, writes it too.
func mtAddChess(e *mtSetEnv, extra ...appsv1.Deployment) {
	e.snap.Deployments = append(e.snap.Deployments,
		mtTestDBDeploy("chess", "chess-coach", false, "chess-db"),
		mtTestDBDeploy("chess", "chess-coach-engine", false, "chess-db"),
		mtTestDBDeploy("chess", "chess-coach-jobs", false, "chess-db"),
		mtTestDBDeploy("chess", "chess-writer", true, "chess-db"))
	e.snap.Deployments = append(e.snap.Deployments, extra...)
	e.snap.Secrets = append(e.snap.Secrets, mtTestDBSecret("chess", "chess-db", "chess_coach"), mtTestDBSecret("chess", "ledger-db", "ledger"))
	e.snap.Namespaces = append(e.snap.Namespaces, "chess")
	e.sizes["chess_coach"] = 1 << 20
	e.snap.index()
}

func mtGroupOf(t *testing.T, set mtMovedSet, db string) mtDBGroup {
	t.Helper()
	for _, g := range set.Groups {
		if slices.Contains(g.Databases, db) {
			return g
		}
	}
	t.Fatalf("no Database group holds %s; groups %+v", db, set.Groups)
	return mtDBGroup{}
}

// db.group: the three Deployments that use chess_coach form one group. Its
// owner is the first in start order; the owner stops the other members and
// the Stopped writer, and every member names the owner.
func TestDBGroup_WalkGroupsDeploymentsOfOneDatabase(t *testing.T) {
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) { mtAddChess(e) })
	g := mtGroupOf(t, w.Set, "chess_coach")
	if g.Owner != "chess/chess-coach" || strings.Join(g.Members, ",") != "chess/chess-coach,chess/chess-coach-engine,chess/chess-coach-jobs" {
		t.Fatalf("db.group: owner %s members %v", g.Owner, g.Members)
	}
	owner := mtMovedApp(t, w.Set, "chess/chess-coach")
	if owner.DBOwner != owner.key() || strings.Join(owner.Stops, ",") != "chess/chess-coach-engine,chess/chess-coach-jobs,chess/chess-writer" {
		t.Fatalf("db.group: owner %+v", owner)
	}
	for _, m := range []string{"chess/chess-coach-engine", "chess/chess-coach-jobs"} {
		if a := mtMovedApp(t, w.Set, m); a.DBOwner != "chess/chess-coach" || len(a.Stops) != 0 {
			t.Fatalf("db.group: member %s has owner %q stops %v", m, a.DBOwner, a.Stops)
		}
	}
	// An app that shares no database is in no group.
	if a := mtMovedApp(t, w.Set, "tatkovagradina/tatkovagradina"); a.DBOwner != "" || len(a.Stops) != 0 {
		t.Fatalf("db.group: tatkovagradina has owner %q stops %v", a.DBOwner, a.Stops)
	}
	if len(w.Blockers) != 0 {
		t.Fatalf("blockers %+v", w.Blockers)
	}
}

// db.group: groups that share a Deployment merge. chess-report uses
// chess_coach and ledger, so ledger/ledger joins the chess group.
func TestDBGroup_WalkMergesGroupsThatShareADeployment(t *testing.T) {
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) {
		mtAddChess(e, mtTestDBDeploy("chess", "chess-report", false, "chess-db", "ledger-db"))
	})
	g := mtGroupOf(t, w.Set, "ledger")
	if strings.Join(g.Databases, ",") != "chess_coach,ledger" {
		t.Fatalf("db.group: databases %v", g.Databases)
	}
	var first string
	for _, a := range w.Set.Moved {
		if slices.Contains(g.Members, a.key()) {
			first = a.key()
			break
		}
	}
	if g.Owner != first || len(g.Members) != 5 {
		t.Fatalf("db.group: owner %s (first in start order %s), members %v", g.Owner, first, g.Members)
	}
	owner := mtMovedApp(t, w.Set, first)
	if len(owner.Stops) != 5 { // four other members and chess-writer
		t.Fatalf("db.group: owner stops %v", owner.Stops)
	}
	if a := mtMovedApp(t, w.Set, "ledger/ledger"); a.DBOwner != first {
		t.Fatalf("db.group: ledger's owner %q", a.DBOwner)
	}
}

// move.stopped-writer: a staying Deployment that uses a moved database
// joins the group as a Stopped writer, the Authentik worker among them,
// and check lists it with the database.
func TestMoveStoppedWriter_WalkAndCheckListWriters(t *testing.T) {
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) { mtAddChess(e) })
	g := mtGroupOf(t, w.Set, "chess_coach")
	if len(g.Writers) != 1 || g.Writers[0].Deployment != "chess/chess-writer" || strings.Join(g.Writers[0].Databases, ",") != "chess_coach" {
		t.Fatalf("move.stopped-writer: writers %+v", g.Writers)
	}
	mtWantStay(t, w.Set, "chess/chess-writer", "NFS")
	ak := mtGroupOf(t, w.Set, "authentik")
	if ak.Owner != "authentik/goauthentik-server" || len(ak.Writers) != 1 || ak.Writers[0].Deployment != "authentik/goauthentik-worker" {
		t.Fatalf("move.stopped-writer: authentik group %+v", ak)
	}
	if a := mtMovedApp(t, w.Set, "authentik/goauthentik-server"); strings.Join(a.Stops, ",") != "authentik/goauthentik-worker" {
		t.Fatalf("move.stopped-writer: the server stops %v", a.Stops)
	}

	env, _, _, _ := mtCheckFixture(t)
	_, out := mtRunCheck(t, env)
	if !strings.Contains(out, "Stopped writers") || !strings.Contains(out, "authentik/goauthentik-worker: database authentik, stopped by authentik/goauthentik-server") {
		t.Fatalf("move.stopped-writer: check does not list the worker:\n%s", out)
	}
}

// move.stopped-writer: a staying Deployment whose databases the finder
// cannot read, in a namespace with a moved database, blocks the window in
// check and so in start. One in a namespace with no moved database does not.
func TestMoveStoppedWriter_UnreadableStayerBlocks(t *testing.T) {
	broken := mtTestDBDeploy("chess", "chess-broken", true)
	broken.Spec.Template.Spec.Containers[0].EnvFrom = []corev1.EnvFromSource{{SecretRef: &corev1.SecretEnvSource{LocalObjectReference: corev1.LocalObjectReference{Name: "gone"}}}}
	elsewhere := *broken.DeepCopy()
	elsewhere.Namespace = "echo"
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) { mtAddChess(e, broken, elsewhere) })
	if len(w.Blockers) != 1 || !strings.Contains(w.Blockers[0].Reason, "chess/chess-broken") || !strings.Contains(w.Blockers[0].Reason, "Secret gone") {
		t.Fatalf("move.stopped-writer: blockers %+v", w.Blockers)
	}

	// check, and so start, which refuses on check's blockers: orders/api
	// moves with database orders.
	env, kube, ha, _ := mtCheckFixture(t)
	mtReady(t, &env, kube, ha)
	inOrders := *broken.DeepCopy()
	inOrders.Namespace, inOrders.Name = "orders", "broken"
	mtAppendListItem(t, kube, "/deployments", inOrders)
	rep, _ := mtRunCheck(t, env)
	mtWantCheckBlocker(t, rep.Blockers, "orders/broken")
}

// A CronJob that writes a moved database would keep writing it after the
// copy, as chess-coach-jobs did; nothing stops a CronJob of another
// Deployment, so the window refuses it (move.stopped-writer). A suspended
// one, or one on a database no Moved app takes, does not block.
func TestMoveStoppedWriter_CronJobOnMovedDatabaseBlocks(t *testing.T) {
	cron := func(name string, suspend bool, secret string) batchv1.CronJob {
		d := mtTestDBDeploy("chess", name, false, secret)
		return batchv1.CronJob{ObjectMeta: metav1.ObjectMeta{Name: name, Namespace: "chess"},
			Spec: batchv1.CronJobSpec{Suspend: &suspend, JobTemplate: batchv1.JobTemplateSpec{
				Spec: batchv1.JobSpec{Template: d.Spec.Template}}}}
	}
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) {
		e.snap.CronJobs = append(e.snap.CronJobs,
			cron("chess-nightly", false, "chess-db"),
			cron("chess-paused", true, "chess-db"),
			cron("archive-nightly", false, "archive-db"))
		mtAddChess(e)
		e.snap.Secrets = append(e.snap.Secrets, mtTestDBSecret("chess", "archive-db", "archive"))
		e.snap.index()
	})
	var got []string
	for _, b := range w.Blockers {
		if strings.Contains(b.Reason, "CronJob") {
			got = append(got, b.Reason)
		}
	}
	if len(got) != 1 || !strings.Contains(got[0], "chess/chess-nightly") || !strings.Contains(got[0], "chess_coach") {
		t.Fatalf("move.stopped-writer: CronJob blockers %q", got)
	}
}

// move.stopped-writer: a CronJob that mounts a Moved app's PVC is
// suspended with that app's Twin, so it blocks no window; the set names
// the app that suspends it, for a Drill batch without that app.
func TestMoveStoppedWriter_SuspendedCronJobNamesItsApp(t *testing.T) {
	sc := "proxmox-lvm"
	pvc := corev1.PersistentVolumeClaim{ObjectMeta: metav1.ObjectMeta{Name: "coach-data", Namespace: "chess"},
		Spec: corev1.PersistentVolumeClaimSpec{StorageClassName: &sc, Resources: corev1.VolumeResourceRequirements{
			Requests: corev1.ResourceList{corev1.ResourceStorage: resource.MustParse("100Mi")}}}}
	vol := corev1.Volume{Name: "data", VolumeSource: corev1.VolumeSource{PersistentVolumeClaim: &corev1.PersistentVolumeClaimVolumeSource{ClaimName: "coach-data"}}}
	coach := mtTestDBDeploy("chess", "coach-store", false)
	coach.Spec.Template.Spec.Volumes = []corev1.Volume{vol}
	job := mtTestDBDeploy("chess", "coach-sync", false, "chess-db")
	job.Spec.Template.Spec.Volumes = []corev1.Volume{vol}
	f := false
	w := mtWalkWith(t, func(e *mtSetEnv, _ *fakeMtKube) {
		e.snap.PVCs = append(e.snap.PVCs, pvc)
		e.snap.CronJobs = append(e.snap.CronJobs, batchv1.CronJob{ObjectMeta: metav1.ObjectMeta{Name: "coach-sync", Namespace: "chess"},
			Spec: batchv1.CronJobSpec{Suspend: &f, JobTemplate: batchv1.JobTemplateSpec{Spec: batchv1.JobSpec{Template: job.Spec.Template}}}})
		mtAddChess(e, coach)
	})
	if !slices.ContainsFunc(w.Set.Moved, func(a mtApp) bool { return a.key() == "chess/coach-store" }) {
		t.Fatalf("chess/coach-store stays: %+v", w.Set.Stays)
	}
	for _, b := range w.Blockers {
		if strings.Contains(b.Reason, "coach-sync") {
			t.Fatalf("a suspended CronJob blocks: %s", b.Reason)
		}
	}
	want := []mtSuspendedWriter{{CronJob: "chess/coach-sync", Owners: []string{"chess/coach-store"}, Databases: []string{"chess_coach"}}}
	if !reflect.DeepEqual(w.Set.Suspended, want) {
		t.Fatalf("suspended writers %+v", w.Set.Suspended)
	}
}

// mtAppendListItem adds obj to a cluster-wide list of the fake cluster.
func mtAppendListItem(t *testing.T, k *fakeMtKube, key string, obj any) {
	t.Helper()
	var l struct {
		Items []json.RawMessage `json:"items"`
	}
	if err := json.Unmarshal(k.lists[key], &l); err != nil {
		t.Fatal(err)
	}
	b, err := json.Marshal(obj)
	if err != nil {
		t.Fatal(err)
	}
	b, err = json.Marshal(map[string]any{"items": append(l.Items, b)})
	if err != nil {
		t.Fatal(err)
	}
	k.lists[key] = b
}

// ---- the window ------------------------------------------------------------

// wfAddGroups adds two Database groups after the fixture's apps in start
// order: chess-coach, chess-coach-engine and chess-coach-jobs on
// chess_coach (engine is parked by Sablier and has a CronJob), and basket on
// basket, whose basket-worker stays in Sofia as a Stopped writer.
func wfAddGroups(w *wfWorld) {
	one, two := int32(1), int32(2)
	w.putDeploy("chess-coach", "chess-coach", one, "app", "ghcr.io/viktorbarzin/chess-coach:1")
	w.putDeploy("chess-coach", "chess-coach-engine", two, "engine", "ghcr.io/viktorbarzin/chess-coach:1")
	w.putDeploy("chess-coach", "chess-coach-jobs", one, "jobs", "ghcr.io/viktorbarzin/chess-coach:1")
	engine, _ := wfGet[appsv1.Deployment](w, "chess-coach", "deployments", "chess-coach-engine")
	engine.Labels = map[string]string{mtSablierEnable: "true"}
	w.put("chess-coach", "deployments", "chess-coach-engine", &engine)
	f := false
	w.put("chess-coach", "cronjobs", "chess-coach-nightly", &batchv1.CronJob{ObjectMeta: metav1.ObjectMeta{Name: "chess-coach-nightly", Namespace: "chess-coach"}, Spec: batchv1.CronJobSpec{Suspend: &f}})
	w.putDeploy("basket", "basket", one, "app", "ghcr.io/viktorbarzin/basket:1")
	w.putDeploy("basket", "basket-worker", one, "worker", "ghcr.io/viktorbarzin/basket:1")
	chessURL := map[string]string{"DATABASE_URL": "postgresql://chess_coach:pw-cc@postgresql.dbaas:5432/chess_coach"}
	basketURL := map[string]string{"DATABASE_URL": "postgresql://basket:pw-b@postgresql.dbaas:5432/basket"}
	w.putSecret("chess-coach", "chess-coach-db", chessURL)
	w.putSecret("basket", "basket-db", basketURL)
	w.databases["sofia/chess_coach"] = true
	w.databases["sofia/basket"] = true

	owner := "chess-coach/chess-coach"
	apps := []mtApp{
		{Namespace: "chess-coach", Deployment: "chess-coach", DBOwner: owner, Stops: []string{"chess-coach/chess-coach-engine", "chess-coach/chess-coach-jobs"}},
		{Namespace: "chess-coach", Deployment: "chess-coach-engine", DBOwner: owner},
		{Namespace: "chess-coach", Deployment: "chess-coach-jobs", DBOwner: owner},
		{Namespace: "basket", Deployment: "basket", DBOwner: "basket/basket", Stops: []string{"basket/basket-worker"}},
	}
	w.moved = append(w.moved, apps...)
	for _, a := range apps {
		secret, data, db := "chess-coach-db", chessURL, "chess_coach"
		if a.Namespace == "basket" {
			secret, data, db = "basket-db", basketURL, "basket"
		}
		tw := mtTwin{App: a, Deployment: wfTwinDeploy(a), NetworkPolicy: wfNetpol(a),
			SecretCopies: []corev1.Secret{wfSecretCopy(a, secret, data)},
			Databases:    []mtDatabase{{Name: db, Owner: db, Secret: secret, Key: "DATABASE_URL", KeyHoldsURL: true}}}
		if a.Deployment == "chess-coach-engine" {
			tw.CronJobs = []string{"chess-coach-nightly"}
		}
		w.twins[a.key()] = tw
	}
}

func wfCount(log []string, want string) int {
	n := 0
	for _, l := range log {
		if strings.Contains(l, want) {
			n++
		}
	}
	return n
}

// db.group, user story 7 scenario 1: when start copies chess_coach, all
// three Deployments are already at 0, with the engine's CronJob suspended
// and Sablier off, and the database is copied once. The owner records each
// member's replicas once, per Deployment.
func TestDBGroup_StartStopsTheGroupThenCopiesOnce(t *testing.T) {
	w := newWfWorld(t)
	wfAddGroups(w)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v\n%s", err, wfDump(w.log))
	}
	copyJob := "apply Pod chess-coach/mt-job-copy-db-chess-coach"
	wfAssertOrder(t, w.log,
		`patch cronjobs chess-coach/chess-coach-nightly {"spec":{"suspend":true}}`,
		`patch deployments chess-coach/chess-coach-engine {"metadata":{"labels":{"sablier.enable":"false"}}}`,
		"scale chess-coach/chess-coach-engine 0",
		"scale chess-coach/chess-coach-jobs 0",
		"scale chess-coach/chess-coach 0",
		copyJob,
		"apply Deployment chess-coach/chess-coach-twin",
		"apply Deployment chess-coach/chess-coach-engine-twin",
		"apply Deployment chess-coach/chess-coach-jobs-twin",
	)
	if n := wfCount(w.log, copyJob); n != 1 {
		t.Fatalf("db.group: chess_coach copied %d times\n%s", n, wfDump(w.log))
	}
	for _, d := range []string{"chess-coach-engine", "chess-coach-jobs"} {
		if n := wfCount(w.log, "scale chess-coach/"+d+" "); n != 1 {
			t.Fatalf("db.group: %s scaled %d times\n%s", d, n, wfDump(w.log))
		}
	}
	apps := w.markerState.Window.Apps
	own := apps["chess-coach/chess-coach"]
	if own.Stopped["chess-coach/chess-coach-engine"] != 2 || own.Stopped["chess-coach/chess-coach-jobs"] != 1 || len(own.Stopped) != 2 || !own.Recorded || own.Replicas != 1 {
		t.Fatalf("db.group: owner state %+v", own)
	}
	if strings.Join(own.StoppedSablier, ",") != "chess-coach/chess-coach-engine" || !slices.Contains(own.CronJobs, "chess-coach-nightly") {
		t.Fatalf("db.group: owner state %+v", own)
	}
	for _, m := range []string{"chess-coach/chess-coach-engine", "chess-coach/chess-coach-jobs"} {
		if st := apps[m]; st.Recorded || len(st.CronJobs) > 0 || st.Sablier || st.Reached != "twin" {
			t.Fatalf("db.group: member %s state %+v", m, st)
		}
	}
}

// move.stopped-writer, user story 7 scenario 3: start stops basket-worker
// before basket and before the copy; end starts it again at its recorded
// replicas after basket's restore.
func TestMoveStoppedWriter_BasketWorkerStopsAndComesBack(t *testing.T) {
	w, env, _ := wfStartedWith(t, wfAddGroups)
	if st := w.markerState.Window.Apps["basket/basket"]; st.Stopped["basket/basket-worker"] != 1 {
		t.Fatalf("move.stopped-writer: basket state %+v", st)
	}
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		"scale basket/basket-twin 0",
		"apply Pod basket/mt-job-restore-db-basket",
		`RENAME TO "basket_prewindow_`,
		"scale basket/basket 1",
		"scale basket/basket-worker 1",
	)

	w2 := newWfWorld(t)
	wfAddGroups(w2)
	if err := mtStart(context.Background(), w2.env(&bytes.Buffer{})); err != nil {
		t.Fatal(err)
	}
	wfAssertOrder(t, w2.log, "scale basket/basket-worker 0", "scale basket/basket 0", "apply Pod basket/mt-job-copy-db-basket")
}

// db.group, user story 7 scenario 2: end restores chess_coach only after
// every Twin of the group is down, once, and starts no Sofia Deployment of
// the group before the swap. A member's cleanup-app leaves its Sofia
// Deployment at 0 and the shared Secret copy in place; the owner's brings
// every member back with its Sablier and CronJob.
func TestDBGroup_EndRestoresAfterEveryTwinIsDown(t *testing.T) {
	w, env, _ := wfStartedWith(t, wfAddGroups)
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	restoreJob := "apply Pod chess-coach/mt-job-restore-db-chess-coach"
	swap := `RENAME TO "chess_coach_prewindow_`
	wfAssertOrder(t, w.log,
		"scale chess-coach/chess-coach-jobs-twin 0",
		"delete deployments chess-coach/chess-coach-jobs-twin",
		"scale chess-coach/chess-coach-engine-twin 0",
		"delete deployments chess-coach/chess-coach-engine-twin",
		"scale chess-coach/chess-coach-twin 0",
		restoreJob,
		swap,
		"delete secrets chess-coach/chess-coach-db-twin",
		"scale chess-coach/chess-coach 1",
		"scale chess-coach/chess-coach-engine 2",
		"scale chess-coach/chess-coach-jobs 1",
		`patch deployments chess-coach/chess-coach-engine {"metadata":{"labels":{"sablier.enable":"true"}}}`,
		`patch cronjobs chess-coach/chess-coach-nightly {"spec":{"suspend":false}}`,
	)
	if n := wfCount(w.log, restoreJob); n != 1 {
		t.Fatalf("db.group: chess_coach restored %d times\n%s", n, wfDump(w.log))
	}
	at := wfIndex(w.log, 0, swap)
	for _, early := range []string{"scale chess-coach/chess-coach 1", "scale chess-coach/chess-coach-engine 2", "scale chess-coach/chess-coach-jobs 1", "delete secrets chess-coach/chess-coach-db-twin", "chess-coach-nightly"} {
		if i := wfIndex(w.log, 0, early); i >= 0 && i < at {
			t.Fatalf("db.group: %q at %d, before the swap at %d\n%s", early, i, at, wfDump(w.log))
		}
	}
	if i := wfIndex(w.log, 0, "scale chess-coach/chess-coach-twin 0"); i > wfIndex(w.log, 0, restoreJob) {
		t.Fatal("db.group: the owner's Twin went down after the restore")
	}
}

// db.group and abort.undo: abort of an owner that stopped before copy-db
// scales the whole group back, with Sablier and the CronJob, and restores
// nothing of it. Its members never started, so they have nothing to undo.
func TestDBGroup_AbortBeforeCopyScalesTheGroupBack(t *testing.T) {
	w := newWfWorld(t)
	wfAddGroups(w)
	var out bytes.Buffer
	env := w.env(&out)
	w.fail = func(call string) error {
		if call == "apply Pod chess-coach/mt-job-copy-db-chess-coach" {
			return errors.New("quota exceeded")
		}
		return nil
	}
	if err := mtStart(context.Background(), env); err == nil {
		t.Fatal("start passed")
	}
	w.fail, w.log = nil, nil
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatalf("abort: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log,
		"scale chess-coach/chess-coach 1",
		"scale chess-coach/chess-coach-engine 2",
		"scale chess-coach/chess-coach-jobs 1",
		`patch deployments chess-coach/chess-coach-engine {"metadata":{"labels":{"sablier.enable":"true"}}}`,
		`patch cronjobs chess-coach/chess-coach-nightly {"spec":{"suspend":false}}`,
	)
	wfNone(t, w.log, "mt-job-restore-db-chess-coach")
	wfNone(t, w.log, "scale basket/")
}

// move.stopped-writer and abort.undo: abort after a full start brings
// basket-worker back after basket's restore.
func TestMoveStoppedWriter_AbortBringsTheWriterBack(t *testing.T) {
	w, env, _ := wfStartedWith(t, wfAddGroups)
	if err := mtAbort(context.Background(), env); err != nil {
		t.Fatalf("abort: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, `RENAME TO "basket_prewindow_`, "scale basket/basket 1", "scale basket/basket-worker 1")
}

// db.group, start.resumable: a start run again finds the group stopped and
// copied, and changes nothing of it.
func TestDBGroup_StartRerunIsIdempotent(t *testing.T) {
	w, env, _ := wfStartedWith(t, wfAddGroups)
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("start again: %v\n%s", err, wfDump(w.log))
	}
	for _, never := range []string{"scale chess-coach/", "scale basket/", "mt-job-copy-db", "patch cronjobs chess-coach", "patch deployments chess-coach"} {
		wfNone(t, w.log, never)
	}
}

// The state of a window opened before 2027-01-01 names the Authentik worker
// by its bare name; end still brings it back.
func TestMoveStoppedWriter_OldStateBareNameStillReads(t *testing.T) {
	w, env, _ := wfStarted(t)
	win := w.markerState.Window
	st := win.Apps["authentik/goauthentik-server"]
	st.Stopped = map[string]int32{"goauthentik-worker": 1}
	win.Apps["authentik/goauthentik-server"] = st
	for i := range win.Set {
		win.Set[i].DBOwner, win.Set[i].Stops = "", nil
	}
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\n%s", err, wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "scale authentik/goauthentik-server 2", "scale authentik/goauthentik-worker 1")
}
