package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"slices"
	"strings"
	"testing"
	"time"

	appsv1 "k8s.io/api/apps/v1"
	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	"k8s.io/apimachinery/pkg/api/resource"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	sigsyaml "sigs.k8s.io/yaml"
)

// Tests of `homelab maintenance drill` (spec 005 User Story 6). Each names
// the requirement ID it covers.

// wfNotes adds notes, a 3-nice-to-have app with a plain route and no data,
// to the fake world's moved set.
func wfNotes(w *wfWorld) mtApp {
	a := mtApp{Namespace: "notes", Deployment: "notes",
		Routes: []mtRoute{{Host: "notes.viktorbarzin.me", Path: "/", Tunnel: "sof", Auth: mtAuthAnonymous, Service: "notes", ServicePort: 80, TargetPort: 3000}},
		Ports:  []mtPort{{Service: "notes", Port: 80, TargetPort: 3000, HostPort: 18104, HTTP: true}}}
	w.moved = append(w.moved, a)
	w.twins[a.key()] = mtTwin{App: a, Deployment: wfTwinDeploy(a), NetworkPolicy: wfNetpol(a)}
	w.putDeploy("notes", "notes", 1, "notes", "ghcr.io/viktorbarzin/notes:1")
	w.putNS("notes", "3-nice-to-have")
	return a
}

// wfPassed records a pass for each batch.
func wfPassed(w *wfWorld, batches ...string) {
	for _, b := range batches {
		w.drills[b] = mtDrillRecord{Time: w.now.Add(-time.Hour), Result: mtDrillPass}
	}
}

// wfOutageList is the fake list with Sofia's networks, for drill outage.
func wfOutageEnv(t *testing.T, w *wfWorld, out *bytes.Buffer) mtWindowEnv {
	t.Helper()
	raw := strings.Replace(wfListYAML, "  resolvers: [1.1.1.1]\n", "  resolvers: [1.1.1.1]\n  sofia_networks: [10.0.0.0/8, 192.168.1.0/24, 2001:470:5a7f::/48]\n", 1)
	list, err := parseMtList([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	env := w.env(out)
	env.List, env.ListYAML = list, []byte(raw)
	return env
}

func wfDrill(t *testing.T, env mtWindowEnv, args ...string) error {
	t.Helper()
	batch, ns, err := mtParseDrillArgs(args)
	if err != nil {
		t.Fatal(err)
	}
	return mtDrillRun(context.Background(), env, batch, ns)
}

// drill.verb: the batches and their arguments.
func TestDrillVerb_Args(t *testing.T) {
	for _, tc := range []struct {
		args   []string
		batch  string
		ns     []string
		errHas string
	}{
		{args: []string{"trial"}, batch: "trial"},
		{args: []string{"app", "wealth", "basket", "wealth"}, batch: "app", ns: []string{"basket", "wealth"}},
		{args: []string{"nice-to-have"}, batch: "nice-to-have"},
		{args: []string{"outage"}, batch: "outage"},
		{args: nil, errHas: "name a batch"},
		{args: []string{"app"}, errHas: "at least one namespace"},
		{args: []string{"trial", "x"}, errHas: "takes no namespaces"},
		{args: []string{"app", "Bad_NS"}, errHas: "not a namespace name"},
		{args: []string{"full"}, errHas: "unknown batch"},
	} {
		batch, ns, err := mtParseDrillArgs(tc.args)
		if tc.errHas != "" {
			if err == nil || !strings.Contains(err.Error(), tc.errHas) {
				t.Errorf("%v: err=%v, want %q", tc.args, err, tc.errHas)
			}
			continue
		}
		if err != nil || batch != tc.batch || !slices.Equal(ns, tc.ns) {
			t.Errorf("%v: got %q %v %v", tc.args, batch, ns, err)
		}
	}
	// --despite-users belongs to start and drill; positional arguments to
	// drill alone.
	o, err := mtWindowArgs("drill", []string{"outage", "--despite-users"})
	if err != nil || !o.DespiteUsers || !slices.Equal(o.Args, []string{"outage"}) {
		t.Errorf("drill: %+v %v", o, err)
	}
	if o, err := mtWindowArgs("start", []string{"--despite-users"}); err != nil || !o.DespiteUsers {
		t.Errorf("start: %+v %v", o, err)
	}
	for _, verb := range []string{"start", "end", "abort", "purge"} {
		if _, err := mtWindowArgs(verb, []string{"trial"}); err == nil {
			t.Errorf("%s took a positional argument", verb)
		}
	}
}

// drill.ladder: each batch waits for the one before it to pass.
func TestDrillLadder_NeedsThePreviousPass(t *testing.T) {
	recs := map[string]mtDrillRecord{}
	if err := mtDrillLadderCheck(recs, mtDrillTrial); err != nil {
		t.Fatalf("trial is the first rung: %v", err)
	}
	err := mtDrillLadderCheck(recs, mtDrillApp)
	if err == nil || !strings.Contains(err.Error(), "`homelab maintenance drill trial`") {
		t.Fatalf("app with no trial: %v", err)
	}
	recs[mtDrillTrial] = mtDrillRecord{Result: mtDrillFail}
	if err := mtDrillLadderCheck(recs, mtDrillApp); err == nil || !strings.Contains(err.Error(), "did not pass") {
		t.Fatalf("app after a failed trial: %v", err)
	}
	recs[mtDrillTrial] = mtDrillRecord{Result: mtDrillPass}
	if err := mtDrillLadderCheck(recs, mtDrillApp); err != nil {
		t.Fatal(err)
	}
	if err := mtDrillLadderCheck(recs, mtDrillOutage); err == nil || !strings.Contains(err.Error(), "drill nice-to-have") {
		t.Fatalf("outage before nice-to-have: %v", err)
	}
}

// drill.ladder: a refused batch changes nothing.
func TestDrillLadder_RefusalWritesNothing(t *testing.T) {
	w := newWfWorld(t)
	wfNotes(w)
	var out bytes.Buffer
	err := wfDrill(t, w.env(&out), "app", "notes")
	if err == nil || !strings.Contains(err.Error(), "pass `homelab maintenance drill trial` first") {
		t.Fatalf("err=%v", err)
	}
	if len(w.log) > 0 {
		t.Fatalf("a refused batch wrote:\n%s", wfDump(w.log))
	}
}

// drill.ladder: the records live in Vault, one JSON value per batch.
func TestDrillLadder_VaultRecords(t *testing.T) {
	kv := newFleetFakeKV()
	r := mtVaultDrillRecords{kv: kv, path: mtDrillRecordPath}
	got, err := r.Read(context.Background())
	if err != nil || len(got) != 0 {
		t.Fatalf("empty: %v %v", got, err)
	}
	at := time.Date(2027, 1, 1, 10, 0, 0, 0, time.UTC)
	if err := r.Write(context.Background(), mtDrillTrial, mtDrillRecord{Time: at, Result: mtDrillPass}); err != nil {
		t.Fatal(err)
	}
	if err := r.Write(context.Background(), mtDrillApp, mtDrillRecord{Time: at, Result: mtDrillFail, Failed: []string{"x"}, Namespaces: []string{"notes"}}); err != nil {
		t.Fatal(err)
	}
	got, err = r.Read(context.Background())
	if err != nil || got[mtDrillTrial].Result != mtDrillPass || got[mtDrillApp].Failed[0] != "x" || !got[mtDrillApp].Time.Equal(at) {
		t.Fatalf("read back: %+v %v", got, err)
	}
}

// drill.protected: drill app refuses a Protected namespace before any
// change.
func TestDrillProtected_AppRefusesProtectedNamespace(t *testing.T) {
	w := newWfWorld(t)
	wfPassed(w, mtDrillTrial)
	var out bytes.Buffer
	err := wfDrill(t, w.env(&out), "app", "vaultwarden")
	if err == nil || !strings.Contains(err.Error(), "Protected app") || !strings.Contains(err.Error(), "2-user-facing") {
		t.Fatalf("err=%v", err)
	}
	if len(w.log) > 0 || wfIndex(w.all, 0, "preflight") >= 0 {
		t.Fatalf("refused after a change or a plan:\n%s", wfDump(w.all))
	}
}

// drill.protected: a Database group that stops a Protected app is refused
// by app and skipped by nice-to-have.
func TestDrillProtected_GroupPullsNoProtectedApp(t *testing.T) {
	notes := mtApp{Namespace: "notes", Deployment: "notes", DBOwner: "notes/notes", Stops: []string{"vaultwarden/vaultwarden"}}
	vw := mtApp{Namespace: "vaultwarden", Deployment: "vaultwarden", DBOwner: "notes/notes"}
	wiki := mtApp{Namespace: "wiki", Deployment: "wiki"}
	rep := mtCheckReport{Set: mtMovedSet{Moved: []mtApp{notes, vw, wiki}}}
	groups := map[string]rsGroup{"notes": rsNiceToHave, "wiki": rsNiceToHave, "vaultwarden": rsUserFacing}
	groupOf := func(ns string) (rsGroup, error) { return groups[ns], nil }

	if _, _, err := mtDrillSelect(rep, mtDrillApp, []string{"notes"}, groupOf); err == nil || !strings.Contains(err.Error(), "vaultwarden (2-user-facing)") {
		t.Fatalf("app: %v", err)
	}
	moved, skipped, err := mtDrillSelect(rep, mtDrillNiceToHave, nil, groupOf)
	if err != nil {
		t.Fatal(err)
	}
	if len(moved) != 1 || moved[0].key() != "wiki/wiki" || len(skipped) != 1 || !strings.Contains(skipped[0], "notes/notes") {
		t.Fatalf("moved=%v skipped=%v", moved, skipped)
	}
	// A whole group moves with the named app.
	groups["vaultwarden"] = rsNiceToHave
	moved, _, err = mtDrillSelect(rep, mtDrillApp, []string{"notes"}, groupOf)
	if err != nil || len(moved) != 2 {
		t.Fatalf("group: %v %v", moved, err)
	}
	if ns := mtDrillNamespaces(moved); !slices.Equal(ns, []string{"notes", "vaultwarden"}) {
		t.Fatalf("namespaces %v", ns)
	}
}

// drill.trial: the trial Twin has no app label a Sofia Service selects,
// and its NetworkPolicy admits only the node IP and lets it reach the node
// IP and DNS alone.
func TestDrillTrial_TwinIsIslandOnly(t *testing.T) {
	a := wfMoved()[1]
	tw := wfTwins()[a.key()]
	tw.Deployment.Labels = map[string]string{"app": "tatkovagradina", mtTwinLabel: "true"}
	tw.Deployment.Spec.Template.Labels = map[string]string{"app": "tatkovagradina", mtTwinLabel: "true"}
	list, err := parseMtList([]byte(wfListYAML))
	if err != nil {
		t.Fatal(err)
	}
	dep, np := mtTrialTwin(tw, list.Precision)
	if _, ok := dep.Spec.Template.Labels["app"]; ok {
		t.Fatalf("trial Twin keeps the app label: %v", dep.Spec.Template.Labels)
	}
	if dep.Spec.Template.Labels[mtTrialLabel] != "tatkovagradina.tatkovagradina" || dep.Spec.Template.Labels[mtTwinLabel] != "true" {
		t.Fatalf("labels %v", dep.Spec.Template.Labels)
	}
	if len(dep.Spec.Selector.MatchLabels) != 1 || dep.Spec.Selector.MatchLabels[mtTrialLabel] == "" {
		t.Fatalf("selector %v", dep.Spec.Selector.MatchLabels)
	}
	if np.Spec.PodSelector.MatchLabels[mtTrialLabel] != dep.Spec.Selector.MatchLabels[mtTrialLabel] {
		t.Fatal("the NetworkPolicy does not select the trial Twin")
	}
	// A peer is the node IP, a public resolver, or every trial Twin: a Twin
	// reaches a sibling Twin at the node IP, which portmap DNATs to the
	// sibling's pod IP with the caller's pod IP kept as source.
	peer := func(p networkingv1.NetworkPolicyPeer) string {
		if p.IPBlock != nil {
			return p.IPBlock.CIDR
		}
		if p.NamespaceSelector != nil && len(p.NamespaceSelector.MatchLabels)+len(p.NamespaceSelector.MatchExpressions) == 0 &&
			p.PodSelector != nil && len(p.PodSelector.MatchLabels) == 0 && len(p.PodSelector.MatchExpressions) == 1 &&
			p.PodSelector.MatchExpressions[0].Key == mtTrialLabel && p.PodSelector.MatchExpressions[0].Operator == metav1.LabelSelectorOpExists {
			return "trial-twins"
		}
		return fmt.Sprintf("%+v", p)
	}
	var from []string
	for _, r := range np.Spec.Ingress {
		for _, p := range r.From {
			from = append(from, peer(p))
		}
	}
	if len(np.Spec.Ingress) != 1 || !slices.Equal(from, []string{"192.168.8.20/32", "trial-twins"}) {
		t.Fatalf("ingress %v", from)
	}
	var to []string
	for _, r := range np.Spec.Egress {
		for _, p := range r.To {
			to = append(to, peer(p))
		}
	}
	if !slices.Equal(to, []string{"192.168.8.20/32", "trial-twins", "1.1.1.1/32"}) || len(np.Spec.Egress[1].Ports) != 2 {
		t.Fatalf("egress %v", to)
	}
	// The original Twin is untouched.
	if tw.Deployment.Spec.Template.Labels["app"] != "tatkovagradina" {
		t.Fatal("mtTrialTwin changed the Twin it copied")
	}
}

// drill.trial, drill.no-edge, drill.pass: a Twin trial copies and starts
// trial Twins while Sofia keeps serving, checks them through island-proxy,
// then removes them and the Island data, turns the Precision off and
// records a pass. It sets no Workers KV marker, scales nothing in Sofia
// and restores nothing.
func TestDrillTrial_RunsAndClosesItself(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s\nlog:\n%s", err, out.String(), wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "marker save", "ha switch.turn_on", "node systemctl stop "+mtTetherTimer,
		"apply Deployment tatkovagradina/tatkovagradina-twin",
		"delete deployments tatkovagradina/tatkovagradina-twin", "node rm -rf "+mtIslandRoot,
		"marker clear", "node systemctl start "+mtTetherTimer, "ha switch.turn_off", "drills write trial pass")
	for _, bad := range []string{"marker set", "marker clear kv", "scale ", "patch cronjobs", "patch deployments", "mt-job-restore", "apply Pod island/" + mtIslandConnectorName("sof")} {
		wfNone(t, w.log, bad)
	}
	var trial appsv1.Deployment
	for _, a := range w.applied {
		if a.name == "tatkovagradina/tatkovagradina-twin" {
			if err := sigsyaml.Unmarshal([]byte(a.yaml), &trial); err != nil {
				t.Fatal(err)
			}
		}
	}
	if trial.Spec.Selector == nil || trial.Spec.Selector.MatchLabels[mtTrialLabel] != "tatkovagradina.tatkovagradina" {
		t.Fatalf("the applied Twin is not a trial Twin: %+v", trial.Spec.Selector)
	}
	// Nothing of the trial is left in Sofia's namespaces.
	for _, k := range wfSortedKeys(map[string]bool{"tatkovagradina/deployments/tatkovagradina-twin": true, "tatkovagradina/networkpolicies/tatkovagradina-island-trial": true,
		"tatkovagradina/secrets/tatkovagradina-db-creds-twin": true, "vaultwarden/persistentvolumeclaims/vaultwarden-data-encrypted-twin": true}) {
		if _, ok := w.objects[k]; ok {
			t.Errorf("%s is left after the trial", k)
		}
	}
	if w.markerState.VaultActive || w.markerState.KVActive {
		t.Fatal("the marker is still set")
	}
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillPass || len(r.Namespaces) != 4 {
		t.Fatalf("record %+v", r)
	}
	// The trial copies without comparing: Sofia keeps writing.
	wfNone(t, w.all, "query_to_xml")
	for _, a := range w.applied {
		if strings.Contains(a.yaml, "rclone check") {
			t.Fatalf("%s checks its mirror", a.name)
		}
	}
	wfNone(t, w.all, mtSumScript)
}

// drill.trial: an app whose trial fails is recorded, and the others go on.
func TestDrillTrial_FailedAppDoesNotStopTheOthers(t *testing.T) {
	w := newWfWorld(t)
	w.quota["vaultwarden/vaultwarden-twin"] = "exceeded quota: pods=10"
	var out bytes.Buffer
	err := wfDrill(t, w.env(&out), "trial")
	if err == nil || !strings.Contains(err.Error(), "exceeded quota") {
		t.Fatalf("err=%v", err)
	}
	wfAssertOrder(t, w.log, "apply Deployment vaultwarden/vaultwarden-twin", "apply Deployment learn/learn-twin", "drills write trial fail")
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillFail || len(r.Failed) == 0 {
		t.Fatalf("record %+v", r)
	}
}

// drill.trial: abort closes an open trial as a trial: it removes the trial
// objects and never restores the island copies over Sofia.
func TestDrillTrial_AbortNeverRestores(t *testing.T) {
	w := newWfWorld(t)
	w.fail = func(call string) error {
		if call == "delete deployments tatkovagradina/tatkovagradina-twin" {
			return errors.New("the server is currently unable to handle the request")
		}
		return nil
	}
	var out bytes.Buffer
	env := w.env(&out)
	if err := wfDrill(t, env, "trial"); err == nil {
		t.Fatal("the close should have failed")
	}
	if !w.markerState.VaultActive || w.markerState.Window.Drill == nil {
		t.Fatal("the trial should still be open")
	}
	w.fail, w.log = nil, nil
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "Drill batch (trial) is open") {
		t.Fatalf("start over an open trial: %v", err)
	}
	if err := mtAbort(context.Background(), env); err == nil || !strings.Contains(err.Error(), mtDrillAborted) {
		t.Fatalf("abort: %v", err)
	}
	wfAssertOrder(t, w.log, "delete deployments tatkovagradina/tatkovagradina-twin", "node rm -rf "+mtIslandRoot, "marker clear", "drills write trial fail")
	for _, bad := range []string{"mt-job-restore", "scale ", "RENAME TO"} {
		wfNone(t, w.log, bad)
	}
}

// drill.no-edge, gate.drill-scoped: drill app runs start's window and app
// steps for its namespaces and stops at the local gate. The marker is
// Vault alone and names the batch and its namespaces; no island connector
// starts and no Sofia connector stops. end closes it and records a pass.
func TestDrillNoEdge_AppBatch(t *testing.T) {
	w := newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	var out bytes.Buffer
	env := w.env(&out)
	if err := wfDrill(t, env, "app", "notes"); err != nil {
		t.Fatalf("drill app: %v\nout:\n%s\nlog:\n%s", err, out.String(), wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "marker save", "ha switch.turn_on", "scale notes/notes 0", "apply Deployment notes/notes-twin")
	wfAssertOrder(t, w.all, "apply Deployment notes/notes-twin", "public GET https://notes.viktorbarzin.me/", "node curl")
	for _, bad := range []string{"marker set", "apply Pod island/" + mtIslandConnectorName("sof"), "scale cloudflared/cloudflared", "tatkovagradina-twin", "goauthentik-server-twin"} {
		wfNone(t, w.log, bad)
	}
	d := w.markerState.Window.Drill
	if w.markerState.KVActive || d == nil || d.Batch != mtDrillApp || !slices.Equal(d.Namespaces, []string{"notes"}) {
		t.Fatalf("marker %+v drill %+v", w.markerState, d)
	}
	if !strings.Contains(out.String(), "`homelab maintenance end`") {
		t.Fatalf("out:\n%s", out.String())
	}
	// A second run resumes it.
	if err := wfDrill(t, env, "app", "notes"); err != nil {
		t.Fatalf("resume: %v", err)
	}
	// Another batch is refused while it is open.
	if err := wfDrill(t, env, "trial"); err == nil || !strings.Contains(err.Error(), "Drill batch app") {
		t.Fatalf("trial over an open batch: %v", err)
	}
	w.log = nil
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\nout:\n%s", err, out.String())
	}
	wfAssertOrder(t, w.log, "scale notes/notes 1", "marker clear", "ha switch.turn_off", "drills write app pass")
	wfNone(t, w.log, "marker clear kv")
	if r := w.drills[mtDrillApp]; r.Result != mtDrillPass || !slices.Equal(r.Namespaces, []string{"notes"}) {
		t.Fatalf("record %+v", r)
	}
}

// drill.no-edge: nice-to-have moves every 3-nice-to-have app except those
// the batch cannot check without the Authentik Twin, which it names.
func TestDrillNoEdge_NiceToHaveSkipsForwardAuth(t *testing.T) {
	w := newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial, mtDrillApp)
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "nice-to-have"); err != nil {
		t.Fatalf("nice-to-have: %v\nout:\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "skipped learn/learn") {
		t.Fatalf("learn not named as skipped:\n%s", out.String())
	}
	wfNone(t, w.log, "learn-twin")
	wfAssertOrder(t, w.log, "apply Deployment notes/notes-twin")
	if d := w.markerState.Window.Drill; !slices.Equal(d.Namespaces, []string{"notes"}) {
		t.Fatalf("namespaces %v", d.Namespaces)
	}
}

// drill.pass: a host that does not answer as at the baseline within 60 s
// of its switch fails the batch; end records the failure.
func TestDrillPass_SwitchProbeFails(t *testing.T) {
	w := newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	w.fail = func(call string) error {
		if call == "apply Deployment notes/notes-twin" {
			w.codes["notes.viktorbarzin.me"] = 502
		}
		return nil
	}
	var out bytes.Buffer
	env := w.env(&out)
	// island-proxy answers 502 too, so the local gate fails and the batch
	// stays open for end.
	if err := wfDrill(t, env, "app", "notes"); err == nil || !strings.Contains(err.Error(), "stays open") {
		t.Fatalf("drill app: %v", err)
	}
	if !strings.Contains(out.String(), "notes.viktorbarzin.me answered 5xx for 1m0s after the switch of notes/notes") {
		t.Fatalf("out:\n%s", out.String())
	}
	err := mtEnd(context.Background(), env)
	if err == nil || !strings.Contains(err.Error(), "drill app failed") {
		t.Fatalf("end: %v", err)
	}
	if r := w.drills[mtDrillApp]; r.Result != mtDrillFail || len(r.Failed) < 1 {
		t.Fatalf("record %+v", r)
	}
}

// drill.pass: the Protected hosts are probed every 30 s while the CLI
// waits; a drift fails the batch once per host.
func TestDrillPass_ProtectedDrift(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	env := w.env(&out)
	h := "vaultwarden.viktorbarzin.me"
	s := &mtSession{env: env, win: &mtWindow{Drill: &mtDrill{Batch: mtDrillApp, Protected: []string{h}}}}
	s.drillBaseline(context.Background())
	s.armDrill(context.Background())
	s.env.Sleep(mtProtectedEvery)
	if len(s.win.Drill.Failed) != 0 {
		t.Fatalf("no drift yet: %v", s.win.Drill.Failed)
	}
	w.codes[h] = 503
	s.env.Sleep(5 * time.Second)
	s.env.Sleep(5 * time.Second)
	for range 3 {
		s.env.Sleep(mtProtectedEvery)
	}
	if len(s.win.Drill.Failed) != 1 || !strings.Contains(s.win.Drill.Failed[0], "Protected host "+h+" answered 5xx") {
		t.Fatalf("failed %v", s.win.Drill.Failed)
	}
	// Probes every 30 s, not every sleep.
	n := 0
	for _, c := range w.all {
		if strings.Contains(c, "public GET https://"+h) {
			n++
		}
	}
	if n != 3 { // the baseline, the tick before the drift and the tick that saw it; later ticks skip a host already noted
		t.Fatalf("%d probes of %s", n, h)
	}
}

// drill.outage: the Precision's own addresses inside Sofia's networks are
// kept, as a /64 for IPv6.
func TestDrillOutage_KeepsOwnAddresses(t *testing.T) {
	got := mtOwnInSofia([]string{"192.168.8.20/24", "2001:470:5a7f:8::20/128", "192.168.8.20", ""},
		[]string{"10.0.0.0/8", "2001:470:5a7f::/48"})
	if !slices.Equal(got, []string{"2001:470:5a7f:8::/64"}) {
		t.Fatalf("got %v", got)
	}
}

// drill.outage: a batch with no Sofia networks to cut is refused.
func TestDrillOutage_NeedsSofiaNetworks(t *testing.T) {
	w := newWfWorld(t)
	wfPassed(w, mtDrillTrial, mtDrillApp, mtDrillNiceToHave)
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "outage"); err == nil || !strings.Contains(err.Error(), "sofia_networks is empty") {
		t.Fatalf("err=%v", err)
	}
	if len(w.log) > 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
}

// drill.outage, start.quiet-gate: outage runs the quiet gate, the full
// start, then arms the cut (check, expire timer, apply timer), runs
// nothing on the Precision while it holds, waits until the table is gone
// and runs end, which records the batch.
func TestDrillOutage_CutHoldsThenEnds(t *testing.T) {
	w := newWfWorld(t)
	wfPassed(w, mtDrillTrial, mtDrillApp, mtDrillNiceToHave)
	var out bytes.Buffer
	env := wfOutageEnv(t, w, &out)

	w.quiet = errors.New("quiet gate: active in the last 30 min: anca (claude session)")
	if err := wfDrill(t, env, "outage"); err == nil || !strings.Contains(err.Error(), "anca") {
		t.Fatalf("quiet gate: %v", err)
	}
	if len(w.log) > 0 {
		t.Fatalf("wrote past the quiet gate:\n%s", wfDump(w.log))
	}
	w.quiet = nil
	if err := wfDrill(t, env, "outage"); err != nil {
		t.Fatalf("outage: %v\nout:\n%s\nlog:\n%s", err, out.String(), wfDump(w.log))
	}
	wfAssertOrder(t, w.log, "marker set", "scale cloudflared/cloudflared 0",
		"node nft -c", "node systemd-run --unit="+mtCutExpireUnit, "node systemd-run --unit="+mtCutApplyUnit,
		"node nft list table", "scale cloudflared/cloudflared 3", "marker clear", "ha switch.turn_off", "drills write outage pass")
	// Nothing runs on the Precision while the cut holds.
	apply := wfIndex(w.all, 0, "node systemd-run --unit="+mtCutApplyUnit)
	list := wfIndex(w.all, apply, "node nft list table")
	if i := wfIndex(w.all[:list], apply+1, "node "); i >= 0 {
		t.Fatalf("ran on the Precision during the cut at %d: %s", i, w.all[i])
	}
	var script string
	for _, c := range w.all {
		if s, ok := strings.CutPrefix(c, "node nft -c "); ok {
			script = s
		}
	}
	for _, want := range []string{"10.10.5.0/26", "10.0.0.0/8", "2001:470:5a7f::/48"} {
		if !strings.Contains(script, want) {
			t.Fatalf("the cut lacks %s:\n%s", want, script)
		}
	}
	if strings.Contains(script, "10.10.7.0/26") {
		t.Fatal("the cut keeps another node's block")
	}
	if r := w.drills[mtDrillOutage]; r.Result != mtDrillPass {
		t.Fatalf("record %+v", r)
	}
}

// start.quiet-gate: start refuses a new window while other users are
// active, --despite-users skips the gate, and a resumed window does not
// ask again.
func TestMaintenanceStart_QuietGate(t *testing.T) {
	w := newWfWorld(t)
	w.quiet = errors.New("quiet gate: active in the last 30 min: emo (tmux)")
	var out bytes.Buffer
	env := w.env(&out)
	if err := mtStart(context.Background(), env); err == nil || !strings.Contains(err.Error(), "emo") {
		t.Fatalf("err=%v", err)
	}
	if len(w.log) > 0 {
		t.Fatalf("wrote:\n%s", wfDump(w.log))
	}
	env.DespiteUsers = true
	w.all = nil
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("despite users: %v", err)
	}
	wfNone(t, w.all, "quiet gate")
	if !strings.Contains(out.String(), "Quiet gate skipped") {
		t.Fatalf("out:\n%s", out.String())
	}
	env.DespiteUsers = false
	if err := mtStart(context.Background(), env); err != nil {
		t.Fatalf("resume asked the quiet gate: %v", err)
	}
	// With no gate wired, start cannot tell and refuses.
	w2 := newWfWorld(t)
	env2 := w2.env(&out)
	env2.Quiet = nil
	if err := mtStart(context.Background(), env2); err == nil || !strings.Contains(err.Error(), "--despite-users") {
		t.Fatalf("no gate: %v", err)
	}
}

// drill.trial: the trial NetworkPolicy is the only one the trial applies.
func TestDrillTrial_AppliesNoTwinNetworkPolicy(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatal(err)
	}
	for _, a := range w.applied {
		if strings.HasSuffix(a.name, "-island-twin") {
			t.Fatalf("applied the real Twin's NetworkPolicy %s", a.name)
		}
	}
	var np networkingv1.NetworkPolicy
	for _, a := range w.applied {
		if a.name == "learn/learn-island-trial" {
			if err := sigsyaml.Unmarshal([]byte(a.yaml), &np); err != nil {
				t.Fatal(err)
			}
		}
	}
	if np.Name == "" {
		t.Fatal(fmt.Sprint("no trial NetworkPolicy for learn: ", len(w.applied)))
	}
}

// drill.trial: the PVC sender of a volume that attaches to one node sits
// on the node of the app's running pod. An app with no running pod (parked
// by Sablier) sits the trial out, so its next pod can attach its volume;
// that is no failure.
func TestDrillTrial_OneNodeVolumeSenderFollowsTheApp(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	sender := "vaultwarden/" + mtPodName("mt-send", "vaultwarden-data-encrypted")
	pinned := false
	for _, a := range w.applied {
		if a.name == sender {
			var p corev1.Pod
			if err := sigsyaml.Unmarshal([]byte(a.yaml), &p); err != nil {
				t.Fatal(err)
			}
			pinned = p.Spec.NodeSelector["kubernetes.io/hostname"] == "k8s-node2"
		}
	}
	if !pinned {
		t.Fatalf("the sender %s is not on the app's node", sender)
	}

	w = newWfWorld(t)
	delete(w.objects, w.key("vaultwarden", "pods", "vaultwarden-abc"))
	out.Reset()
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("parked: %v\nout:\n%s", err, out.String())
	}
	for _, a := range w.applied {
		if a.name == sender {
			t.Fatal("a sender holds the parked app's volume")
		}
	}
	if !strings.Contains(out.String(), "sits the trial out") || w.drills[mtDrillTrial].Result != mtDrillPass {
		t.Fatalf("record %+v out:\n%s", w.drills[mtDrillTrial], out.String())
	}
}

// move.stopped-writer, drill.trial: a CronJob that writes another app's
// moved database blocks neither drill app nor the trial, which stops no
// writer; one whose database no Moved app of the batch names still blocks
// drill app.
func TestDrillPreflight_CronJobBlockerBelongsToItsApp(t *testing.T) {
	cron := func(db string) mtBlocker {
		return mtBlocker{App: mtWindowScope, Reason: "CronJob chess/chess-nightly writes " + db +
			", which a Moved app takes to the Island, and the window does not suspend it; suspend it in its stack or exclude the namespace in " + mtListFile}
	}
	w := newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	w.planBlockers = []mtBlocker{cron("tatkovagradina")}
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "app", "notes"); err != nil {
		t.Fatalf("drill app: %v", err)
	}

	w = newWfWorld(t)
	w.planBlockers = []mtBlocker{cron("tatkovagradina"), {App: mtWindowScope, Reason: "tatkovagradina/worker stays, and the database finder cannot read what it uses (Secret x does not exist), so it may write a database a Moved app of namespace tatkovagradina takes to the Island; fix it or exclude the namespace in " + mtListFile}}
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("trial: %v", err)
	}

	w = newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	w.planBlockers = []mtBlocker{cron("unknown_db")}
	if err := wfDrill(t, w.env(&out), "app", "notes"); err == nil || !strings.Contains(err.Error(), "chess-nightly") {
		t.Fatalf("a CronJob of no known app: %v", err)
	}
}

// drill.outage: when the cut was never armed, outage closes the window at
// once with end, which records the failure, instead of waiting for a cut.
func TestDrillOutage_NoCutArmedEndsAtOnce(t *testing.T) {
	w := newWfWorld(t)
	wfPassed(w, mtDrillTrial, mtDrillApp, mtDrillNiceToHave)
	var out bytes.Buffer
	env := wfOutageEnv(t, w, &out)
	w.fail = func(call string) error {
		if strings.HasPrefix(call, "node nft -c") {
			return errors.New("nft: syntax error")
		}
		return nil
	}
	err := wfDrill(t, env, "outage")
	if err == nil || strings.Contains(err.Error(), "once ssh") || !strings.Contains(err.Error(), "nft refused the cut") {
		t.Fatalf("err=%v\nout:\n%s", err, out.String())
	}
	wfAssertOrder(t, w.log, "marker set", "scale cloudflared/cloudflared 3", "marker clear", "ha switch.turn_off", "drills write outage fail")
	if w.markerState.VaultActive || w.markerState.KVActive {
		t.Fatal("the window is still open")
	}
}

// move.stopped-writer: a CronJob that writes a database the batch moves,
// and that only a Moved app outside the batch suspends, keeps writing in
// Sofia during the batch, so it blocks; with its owner in the batch it does
// not.
func TestDrillIslandFit_SuspendedWriterOfAppOutsideTheBatchBlocks(t *testing.T) {
	x := mtApp{Namespace: "x", Deployment: "x"}
	y := mtApp{Namespace: "y", Deployment: "y"}
	rep := mtCheckReport{
		Set: mtMovedSet{Moved: []mtApp{x, y}, Suspended: []mtSuspendedWriter{{CronJob: "x/x-sync", Owners: []string{"x/x"}, Databases: []string{"d"}}}},
		Apps: []mtCheckApp{
			{Twin: mtTwin{App: x}},
			{Twin: mtTwin{App: y, Databases: []mtDatabase{{Name: "d"}}}},
		},
	}
	_, _, blockers := mtDrillIslandFit(mtPrecision{}, rep, mtDrillNiceToHave, []mtApp{y}, nil)
	if len(blockers) != 1 || !strings.Contains(blockers[0].Reason, "CronJob x/x-sync writes d") {
		t.Fatalf("owner outside the batch: blockers %+v", blockers)
	}
	if _, _, blockers = mtDrillIslandFit(mtPrecision{}, rep, mtDrillNiceToHave, []mtApp{x, y}, nil); len(blockers) != 0 {
		t.Fatalf("owner in the batch: blockers %+v", blockers)
	}
	if _, _, blockers = mtDrillIslandFit(mtPrecision{}, rep, mtDrillNiceToHave, []mtApp{x}, nil); len(blockers) != 0 {
		t.Fatalf("batch moves no database the CronJob writes: blockers %+v", blockers)
	}
}

// drill.trial: one failed read of a trial Twin is no verdict. trial-wait
// polls again, and the Twin that is available on the next read passes.
func TestDrillTrial_WaitRetriesAReadError(t *testing.T) {
	w := newWfWorld(t)
	applied, failed := false, false
	w.fail = func(call string) error {
		switch {
		case call == "apply Deployment learn/learn-twin":
			applied = true
		case applied && !failed && call == "get deployments learn/learn-twin":
			failed = true
			return errors.New("the server is currently unable to handle the request")
		}
		return nil
	}
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	if !failed {
		t.Fatal("the read of learn's trial Twin never failed")
	}
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillPass {
		t.Fatalf("record %+v", r)
	}
}

// drill.trial, drill.pass: a trial switches no host, so no host is probed
// after a trial Twin starts; each is probed at the baseline and at the close.
func TestDrillTrial_NoSwitchProbe(t *testing.T) {
	w := newWfWorld(t)
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("trial: %v", err)
	}
	n := 0
	for _, c := range w.all {
		if c == "public GET https://learn.viktorbarzin.me/" {
			n++
		}
	}
	if n != 2 {
		t.Fatalf("%d probes of learn.viktorbarzin.me, want the baseline and the close", n)
	}
}

// drill.trial, drill.pass: the record and the last line name the apps the
// trial did not try: one that sat it out and one whose Twin stayed Pending.
func TestDrillTrial_RecordsSkippedApps(t *testing.T) {
	w := newWfWorld(t)
	delete(w.objects, w.key("vaultwarden", "pods", "vaultwarden-abc"))
	w.pending["learn/learn-twin"] = true
	var out bytes.Buffer
	if err := wfDrill(t, w.env(&out), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	want := []string{"learn/learn", "vaultwarden/vaultwarden"}
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillPass || !slices.Equal(r.Skipped, want) {
		t.Fatalf("record %+v", r)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if last := lines[len(lines)-1]; !strings.HasPrefix(last, "Drill trial passed") || !strings.Contains(last, strings.Join(want, ", ")) {
		t.Fatalf("last line %q", last)
	}
}

// drill.pass, drill.ladder: the record is written before the closing note
// goes, so when the Vault write fails, end writes it on its next run.
func TestDrillTrial_RecordWriteRetriedByEnd(t *testing.T) {
	w := newWfWorld(t)
	w.fail = func(call string) error {
		if strings.HasPrefix(call, "drills write ") {
			return errors.New("vault: 503")
		}
		return nil
	}
	var out bytes.Buffer
	env := w.env(&out)
	if err := wfDrill(t, env, "trial"); err == nil || !strings.Contains(err.Error(), "vault: 503") {
		t.Fatalf("trial: %v", err)
	}
	if w.closing == nil {
		t.Fatal("the closing note is gone, so nothing can write the record again")
	}
	w.fail = nil
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\nout:\n%s", err, out.String())
	}
	if r, ok := w.drills[mtDrillTrial]; !ok || r.Result != mtDrillPass {
		t.Fatalf("record %+v", r)
	}
	if w.closing != nil {
		t.Fatal("the closing note is left")
	}
}

// start.quiet-gate, drill.verb: --despite-users skips only outage's quiet
// gate, so any other batch refuses it.
func TestDrillVerb_DespiteUsersOnlyForOutage(t *testing.T) {
	for _, batch := range []string{"trial", "nice-to-have"} {
		_, err := mtDrillVerb(mtWindowOpts{Args: []string{batch}, DespiteUsers: true})
		if want := "maintenance drill " + batch + ": --despite-users applies only to outage"; err == nil || err.Error() != want {
			t.Errorf("%s: err=%v", batch, err)
		}
	}
	if _, err := mtDrillVerb(mtWindowOpts{Args: []string{"app", "notes"}, DespiteUsers: true}); err == nil {
		t.Error("app took --despite-users")
	}
	if _, err := mtDrillVerb(mtWindowOpts{Args: []string{"outage"}, DespiteUsers: true}); err != nil {
		t.Errorf("outage: %v", err)
	}
}

// drill.pass: a batch whose steps all ran but whose probes failed exits
// non-zero and says to close it with end, which records the failure.
func TestDrillNoEdge_FailedProbeExitsNonZero(t *testing.T) {
	w := newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	// The public edge stops answering for notes once its Twin starts, while
	// island-proxy still serves it, so every step passes.
	switched := false
	w.fail = func(call string) error {
		switch {
		case call == "apply Deployment notes/notes-twin":
			switched = true
		case switched && call == "public GET https://notes.viktorbarzin.me/":
			return errors.New("connection reset")
		}
		return nil
	}
	var out bytes.Buffer
	env := w.env(&out)
	err := wfDrill(t, env, "app", "notes")
	if err == nil || !strings.Contains(err.Error(), "notes.viktorbarzin.me answered no answer") || !strings.Contains(err.Error(), "`homelab maintenance end`") {
		t.Fatalf("drill app: %v\nout:\n%s", err, out.String())
	}
	if !w.markerState.VaultActive {
		t.Fatal("the batch should stay open for end")
	}
}

// drill.pass: a step error that a resumed run completed does not fail the
// batch; one that end closes over is recorded.
func TestDrillNoEdge_ResumedStepErrorIsNoFailure(t *testing.T) {
	failOnce := func(w *wfWorld) {
		done := false
		w.fail = func(call string) error {
			if call == "apply Deployment notes/notes-twin" && !done {
				done = true
				return errors.New("the server is currently unable to handle the request")
			}
			return nil
		}
	}
	w := newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	failOnce(w)
	var out bytes.Buffer
	env := w.env(&out)
	if err := wfDrill(t, env, "app", "notes"); err == nil || !strings.Contains(err.Error(), "stays open") {
		t.Fatalf("drill app: %v", err)
	}
	if err := wfDrill(t, env, "app", "notes"); err != nil {
		t.Fatalf("resume: %v\nout:\n%s", err, out.String())
	}
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\nout:\n%s", err, out.String())
	}
	if r := w.drills[mtDrillApp]; r.Result != mtDrillPass {
		t.Fatalf("record %+v", r)
	}

	w = newWfWorld(t)
	wfNotes(w)
	wfPassed(w, mtDrillTrial)
	failOnce(w)
	env = w.env(&out)
	if err := wfDrill(t, env, "app", "notes"); err == nil {
		t.Fatal("drill app should fail")
	}
	if err := mtEnd(context.Background(), env); err == nil || !strings.Contains(err.Error(), "unable to handle the request") {
		t.Fatalf("end: %v", err)
	}
	if r := w.drills[mtDrillApp]; r.Result != mtDrillFail {
		t.Fatalf("record %+v", r)
	}
}

// drill.outage: while the cut holds, only the moved hosts are probed; the
// Protected hosts stay in Sofia, which the cut leaves serving.
func TestDrillOutage_HoldProbesOnlyMovedHosts(t *testing.T) {
	w := newWfWorld(t)
	wfPassed(w, mtDrillTrial, mtDrillApp, mtDrillNiceToHave)
	h := "k8s-portal.viktorbarzin.me"
	w.protected = []string{h}
	var out bytes.Buffer
	env := wfOutageEnv(t, w, &out)
	if err := wfDrill(t, env, "outage"); err != nil {
		t.Fatalf("outage: %v\nout:\n%s", err, out.String())
	}
	apply := wfIndex(w.all, 0, "node systemd-run --unit="+mtCutApplyUnit)
	list := wfIndex(w.all, apply, "node nft list table")
	if i := wfIndex(w.all[:list], apply+1, "public GET https://"+h); i >= 0 {
		t.Fatalf("probed the Protected host %s during the cut", h)
	}
	if i := wfIndex(w.all[:list], apply+1, "public GET https://"); i < 0 {
		t.Fatal("probed no moved host during the cut")
	}
}

// drill.no-edge: nice-to-have names why it skips a Database group even
// when only a member of the group is blocked.
func TestDrillIslandFit_SkipReasonNamesAMemberBlocker(t *testing.T) {
	x := mtApp{Namespace: "x", Deployment: "x"}
	y := mtApp{Namespace: "x", Deployment: "y", DBOwner: "x/x",
		Routes: []mtRoute{{Host: "y.viktorbarzin.me", Path: "/", Tunnel: "sof", Guards: []string{"x-mw"}}}}
	rep := mtCheckReport{Set: mtMovedSet{Moved: []mtApp{x, y}}}
	moved, skipped, _ := mtDrillIslandFit(mtPrecision{}, rep, mtDrillNiceToHave, []mtApp{x, y}, nil)
	if len(moved) != 0 || len(skipped) != 1 || !strings.Contains(skipped[0], "x/x with its Database group: x/y: host y.viktorbarzin.me") {
		t.Fatalf("moved %v skipped %q", moved, skipped)
	}
}

// drill.trial: a trial Twin runs beside the Sofia app in its namespace, so
// it keeps its limits but requests as little as it may: cpu 10m and
// memory 32Mi, or its limit when that is lower, and no ephemeral storage.
// Then it does not exhaust the requests.cpu and requests.memory of the
// namespace's ResourceQuota; its limits count in full. An extended resource keeps its request, which must
// equal its limit. The window's Twin is untouched.
func TestDrillTrial_TwinRequestsLittle(t *testing.T) {
	q := resource.MustParse
	a := wfMoved()[1]
	tw := wfTwins()[a.key()]
	tw.Deployment.Spec.Template.Spec = corev1.PodSpec{
		InitContainers: []corev1.Container{{Name: "migrate", Resources: corev1.ResourceRequirements{
			Requests: corev1.ResourceList{corev1.ResourceCPU: q("500m"), corev1.ResourceMemory: q("1Gi")},
			Limits:   corev1.ResourceList{corev1.ResourceMemory: q("1Gi")}}}},
		Containers: []corev1.Container{
			{Name: "app", Resources: corev1.ResourceRequirements{
				Requests: corev1.ResourceList{corev1.ResourceCPU: q("1"), corev1.ResourceMemory: q("2Gi"), corev1.ResourceEphemeralStorage: q("2Gi"), "nvidia.com/gpu": q("1")},
				Limits:   corev1.ResourceList{corev1.ResourceCPU: q("2"), corev1.ResourceMemory: q("2Gi"), corev1.ResourceEphemeralStorage: q("20Gi"), "nvidia.com/gpu": q("1")}}},
			{Name: "tiny", Resources: corev1.ResourceRequirements{
				Requests: corev1.ResourceList{corev1.ResourceCPU: q("5m"), corev1.ResourceMemory: q("16Mi")},
				Limits:   corev1.ResourceList{corev1.ResourceCPU: q("5m"), corev1.ResourceMemory: q("16Mi")}}},
			{Name: "bare", Resources: corev1.ResourceRequirements{Limits: corev1.ResourceList{corev1.ResourceMemory: q("64Mi")}}},
		},
	}
	list, err := parseMtList([]byte(wfListYAML))
	if err != nil {
		t.Fatal(err)
	}
	dep, _ := mtTrialTwin(tw, list.Precision)
	spec := dep.Spec.Template.Spec
	str := func(l corev1.ResourceList) string {
		var out []string
		for k, v := range l {
			out = append(out, string(k)+"="+v.String())
		}
		slices.Sort(out)
		return strings.Join(out, ",")
	}
	for _, c := range []struct {
		got       corev1.ResourceRequirements
		req, lims string
	}{
		{spec.InitContainers[0].Resources, "cpu=10m,memory=32Mi", "memory=1Gi"},
		{spec.Containers[0].Resources, "cpu=10m,ephemeral-storage=0,memory=32Mi,nvidia.com/gpu=1", "cpu=2,ephemeral-storage=20Gi,memory=2Gi,nvidia.com/gpu=1"},
		{spec.Containers[1].Resources, "cpu=5m,memory=16Mi", "cpu=5m,memory=16Mi"},
		{spec.Containers[2].Resources, "cpu=10m,memory=32Mi", "memory=64Mi"},
	} {
		if got := str(c.got.Requests); got != c.req {
			t.Errorf("drill.trial: requests %s, want %s", got, c.req)
		}
		if got := str(c.got.Limits); got != c.lims {
			t.Errorf("drill.trial: limits %s, want %s", got, c.lims)
		}
	}
	if r := tw.Deployment.Spec.Template.Spec.Containers[0].Resources.Requests[corev1.ResourceMemory]; r.String() != "2Gi" {
		t.Fatalf("mtTrialTwin changed the Twin it copied: %s", r.String())
	}
}

// drill.trial: the trial's copy helpers run in the app's namespace beside
// the Sofia app, so they request little and keep their limit; a window's
// helpers, which run while the Sofia app is at 0, request their limit.
func TestDrillTrial_HelpersRequestLittle(t *testing.T) {
	helpers := func(w *wfWorld) map[string]corev1.ResourceRequirements {
		out := map[string]corev1.ResourceRequirements{}
		for _, a := range w.applied {
			var p corev1.Pod
			if err := sigsyaml.Unmarshal([]byte(a.yaml), &p); err != nil || p.Kind != "Pod" || !strings.Contains(p.Name, "mt-") {
				continue
			}
			out[a.name] = p.Spec.Containers[0].Resources
		}
		if len(out) == 0 {
			t.Fatal("no helper pod was applied")
		}
		return out
	}
	w := newWfWorld(t)
	if err := wfDrill(t, w.env(&bytes.Buffer{}), "trial"); err != nil {
		t.Fatalf("trial: %v", err)
	}
	for name, r := range helpers(w) {
		mem, cpu, lim := r.Requests[corev1.ResourceMemory], r.Requests[corev1.ResourceCPU], r.Limits[corev1.ResourceMemory]
		if mem.String() != "32Mi" || cpu.String() != "10m" || lim.String() != "512Mi" {
			t.Errorf("drill.trial: helper %s requests cpu %s memory %s, limit %s", name, cpu.String(), mem.String(), lim.String())
		}
	}
	w = newWfWorld(t)
	if err := mtStart(context.Background(), w.env(&bytes.Buffer{})); err != nil {
		t.Fatalf("start: %v", err)
	}
	for name, r := range helpers(w) {
		if mem := r.Requests[corev1.ResourceMemory]; mem.String() != "512Mi" {
			t.Errorf("start: helper %s requests memory %s", name, mem.String())
		}
	}
}

// wfCinemeta adds cinemeta, an app that resolves names through kube-dns
// (10.96.0.10), which the list records as an Absent service of namespace
// stremio, and wfAbsentEnv is the fake env with that list: with Sofia
// gone, cinemeta answers 502.
func wfCinemeta(w *wfWorld, group string) mtApp {
	a := mtApp{Namespace: "stremio", Deployment: "cinemeta", Absent: []string{"10.96.0.10"},
		Routes: []mtRoute{{Host: "cinemeta.viktorbarzin.me", Path: "/", Tunnel: "sof", Auth: mtAuthAnonymous, Service: "cinemeta", ServicePort: 80, TargetPort: 8080}},
		Ports:  []mtPort{{Service: "cinemeta", Port: 80, TargetPort: 8080, HostPort: 18105, HTTP: true}}}
	w.moved = append(w.moved, a)
	w.twins[a.key()] = mtTwin{App: a, Deployment: wfTwinDeploy(a), NetworkPolicy: wfNetpol(a)}
	w.putDeploy("stremio", "cinemeta", 1, "cinemeta", "nginx:1")
	w.putNS("stremio", group)
	return a
}

func wfAbsentEnv(t *testing.T, w *wfWorld, out *bytes.Buffer) mtWindowEnv {
	t.Helper()
	raw := wfListYAML + "absent:\n  shared: [mail.viktorbarzin.me]\n  namespaces:\n    stremio: [10.96.0.10]\n"
	list, err := parseMtList([]byte(raw))
	if err != nil {
		t.Fatal(err)
	}
	env := w.env(out)
	env.List, env.ListYAML = list, []byte(raw)
	return env
}

// gate.absent-degraded: a host whose serving Moved apps all need an Absent
// service of their own namespace may answer 5xx at the local and public
// gates; start reports it as degraded and goes on.
func TestMaintenanceStart_GateAbsentDegraded_NamespaceAbsentMay5xx(t *testing.T) {
	w := newWfWorld(t)
	wfCinemeta(w, "2-user-facing")
	w.codes["cinemeta.viktorbarzin.me"] = 502
	var out bytes.Buffer
	if err := mtStart(context.Background(), wfAbsentEnv(t, w, &out)); err != nil {
		t.Fatalf("start: %v\nout:\n%s", err, out.String())
	}
	want := "cinemeta.viktorbarzin.me/ answered 502: degraded: needs 10.96.0.10"
	if strings.Count(out.String(), want) != 2 { // the local and the public gate
		t.Fatalf("gate.absent-degraded: want %q from both gates in\n%s", want, out.String())
	}
}

// gate.absent-degraded: a shared Absent service, or none, does not excuse
// a 5xx, nor does no answer at all.
func TestMaintenanceStart_GateAbsentDegraded_Other5xxFails(t *testing.T) {
	for name, edit := range map[string]func(*wfWorld){
		"shared absent only": func(w *wfWorld) { w.moved[len(w.moved)-1].Absent = []string{"mail.viktorbarzin.me"} },
		"no absent":          func(w *wfWorld) { w.moved[len(w.moved)-1].Absent = nil },
		"no answer":          func(w *wfWorld) { w.codes["cinemeta.viktorbarzin.me"] = 0 },
	} {
		t.Run(name, func(t *testing.T) {
			w := newWfWorld(t)
			a := wfCinemeta(w, "2-user-facing")
			w.codes["cinemeta.viktorbarzin.me"] = 502
			edit(w)
			w.twins[a.key()] = mtTwin{App: w.moved[len(w.moved)-1], Deployment: wfTwinDeploy(a), NetworkPolicy: wfNetpol(a)}
			err := mtStart(context.Background(), wfAbsentEnv(t, w, &bytes.Buffer{}))
			if err == nil || !strings.Contains(err.Error(), "step local-gate (window)") || !strings.Contains(err.Error(), "cinemeta.viktorbarzin.me/") {
				t.Fatalf("err = %v", err)
			}
		})
	}
}

// gate.absent-degraded, drill.trial: the trial records the host as
// degraded, beside skipped, and passes.
func TestDrillTrial_GateAbsentDegraded_Recorded(t *testing.T) {
	w := newWfWorld(t)
	wfCinemeta(w, "2-user-facing")
	w.codes["cinemeta.viktorbarzin.me"] = 502
	var out bytes.Buffer
	if err := wfDrill(t, wfAbsentEnv(t, w, &out), "trial"); err != nil {
		t.Fatalf("trial: %v\nout:\n%s", err, out.String())
	}
	want := []string{"cinemeta.viktorbarzin.me: needs 10.96.0.10"}
	if r := w.drills[mtDrillTrial]; r.Result != mtDrillPass || !slices.Equal(r.Degraded, want) {
		t.Fatalf("record %+v", r)
	}
	lines := strings.Split(strings.TrimSpace(out.String()), "\n")
	if last := lines[len(lines)-1]; !strings.HasPrefix(last, "Drill trial passed") || !strings.Contains(last, "degraded: "+want[0]) {
		t.Fatalf("last line %q", last)
	}
}

// gate.absent-degraded, drill.pass: after its switch, a degraded host
// that answers 5xx is recorded as degraded, not as drift, and the probe
// does not wait out the 60 s for it; once the app is back in Sofia the
// host must answer as at the baseline again.
func TestDrillPass_GateAbsentDegraded_SwitchProbe(t *testing.T) {
	w := newWfWorld(t)
	wfCinemeta(w, "3-nice-to-have")
	wfPassed(w, mtDrillTrial)
	w.fail = func(call string) error {
		switch call {
		case "apply Deployment stremio/cinemeta-twin":
			w.codes["cinemeta.viktorbarzin.me"] = 502
		case "scale stremio/cinemeta 1":
			w.codes["cinemeta.viktorbarzin.me"] = 200
		}
		return nil
	}
	var out bytes.Buffer
	env := wfAbsentEnv(t, w, &out)
	before := w.now
	if err := wfDrill(t, env, "app", "stremio"); err != nil {
		t.Fatalf("drill app: %v\nout:\n%s", err, out.String())
	}
	if w.now.Sub(before) >= mtSwitchTimeout {
		t.Fatalf("the switch probe waited %s for a degraded host", w.now.Sub(before))
	}
	if err := mtEnd(context.Background(), env); err != nil {
		t.Fatalf("end: %v\nout:\n%s", err, out.String())
	}
	if r := w.drills[mtDrillApp]; r.Result != mtDrillPass || !slices.Equal(r.Degraded, []string{"cinemeta.viktorbarzin.me: needs 10.96.0.10"}) {
		t.Fatalf("record %+v", r)
	}
	// Back in Sofia, a 5xx is drift again.
	w = newWfWorld(t)
	wfCinemeta(w, "3-nice-to-have")
	wfPassed(w, mtDrillTrial)
	w.fail = func(call string) error {
		if call == "apply Deployment stremio/cinemeta-twin" {
			w.codes["cinemeta.viktorbarzin.me"] = 502
		}
		return nil
	}
	env = wfAbsentEnv(t, w, &bytes.Buffer{})
	if err := wfDrill(t, env, "app", "stremio"); err != nil {
		t.Fatalf("drill app: %v", err)
	}
	if err := mtEnd(context.Background(), env); err == nil || !strings.Contains(err.Error(), "after the batch closed, cinemeta.viktorbarzin.me answered 5xx") {
		t.Fatalf("end: %v", err)
	}
}
