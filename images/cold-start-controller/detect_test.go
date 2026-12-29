package main

import (
	"bytes"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus/testutil"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	k8stesting "k8s.io/client-go/testing"
)

// coldStartCluster has the base cluster plus two held namespaces and a
// critical namespace that is not Ready yet, as right after a boot.
func coldStartCluster(apiStart time.Time) []runtime.Object {
	return joinObjs(baseObjects(apiStart), []runtime.Object{
		namespace("immich", groupUserFacing), deploy("immich", "server", 2, 2),
		namespace("echo", groupNiceToHave), deploy("echo", "echo", 1, 1),
		namespace("authentik", groupCritical), deploy("authentik", "server", 1, 0),
	})
}

// US1.1, detect.cold-start: every Kubernetes VM up under 20 min and the API
// server started under 20 min ago gives one Cold start, held within 60 s.
func TestColdStartHoldsWithin60s_US1_1(t *testing.T) {
	apiStart := t0.Add(-4 * time.Minute)
	e := newEnv(t, coldStartCluster(apiStart)...)
	e.vms.vms = youngVMs(6 * time.Minute)
	e.start()
	e.tick()

	want := "until " + apiStart.Add(90*time.Minute).Format(time.RFC3339)
	for _, ns := range []string{"immich", "echo"} {
		if got := e.holdOf(ns); got != want {
			t.Errorf("%s hold = %q, want %q", ns, got, want)
		}
	}
	if d := e.deployment("immich", "server"); *d.Spec.Replicas != 0 || d.Annotations[annOriginalReplicas] != "2" {
		t.Errorf("immich/server not held: replicas %d, record %q", *d.Spec.Replicas, d.Annotations[annOriginalReplicas])
	}
	data := e.stateData()
	if data["coldStartKey"] != apiStart.Format(time.RFC3339) || data["kind"] != kindColdStart || data["phase"] != phaseHolding {
		t.Errorf("state = %v", data)
	}
	if data["holdAt"] != t0.Format(time.RFC3339) {
		t.Errorf("holdAt = %q, want the first tick %s", data["holdAt"], t0.Format(time.RFC3339))
	}
}

// detect.cold-start: the check runs again every 30 s for the first 20 min
// of the controller's life, and stops after.
func TestDetectRepeatsEvery30sFor20Min(t *testing.T) {
	apiStart := t0.Add(-1 * time.Minute)
	e := newEnv(t, coldStartCluster(apiStart)...)
	e.vms.vms = []VM{{Name: "k8s-master", Status: "running", Uptime: time.Minute}, {Name: "k8s-node1", Status: "stopped"}}
	e.start()
	e.tick()
	if e.holdOf("echo") != "" {
		t.Fatal("held while a VM was still down")
	}
	e.vms.vms = youngVMs(2 * time.Minute)
	e.advance(10 * time.Second)
	if e.holdOf("echo") != "" {
		t.Fatal("checked again before 30 s")
	}
	e.advance(20 * time.Second)
	if e.holdOf("echo") == "" {
		t.Fatal("no Hold at the 30 s check")
	}

	late := newEnv(t, coldStartCluster(t0.Add(21*time.Minute))...)
	late.start()
	late.vms.vms = youngVMs(time.Minute)
	late.clock = t0.Add(21 * time.Minute)
	late.tick()
	if late.holdOf("echo") != "" {
		t.Fatal("checked after the controller's first 20 min")
	}
}

// US1.2, detect.partial: one worker rebooted, the others did not: no Cold
// start and no change to any namespace or workload.
func TestPartialBootChangesNothing_US1_2(t *testing.T) {
	e := newEnv(t, coldStartCluster(t0.Add(-2*time.Minute))...)
	e.vms.vms = []VM{
		{Name: "k8s-master", Status: "running", Uptime: 80 * time.Hour},
		{Name: "k8s-node1", Status: "running", Uptime: 3 * time.Minute},
	}
	e.start()
	for range 6 {
		e.advance(10 * time.Second)
	}
	for _, a := range e.kube.Actions() {
		if p, ok := a.(k8stesting.PatchAction); ok {
			t.Errorf("unexpected patch of %s %s/%s", a.GetResource().Resource, a.GetNamespace(), p.GetName())
		}
	}
	if e.c.state.Phase != phaseIdle || e.c.state.ColdStartKey != "" {
		t.Errorf("state = %+v", e.c.state)
	}
}

func TestColdStartVerdict(t *testing.T) {
	now := t0
	young := youngVMs(5 * time.Minute)
	cases := []struct {
		name  string
		nodes []string
		vms   []VM
		api   time.Time
		want  bool
		why   string
	}{
		{"every VM young", []string{"k8s-master", "k8s-node1"}, young, now.Add(-time.Minute), true, ""},
		{"node without a VM fails closed", []string{"k8s-master", "k8s-node1", "k8s-node9"}, young, now.Add(-time.Minute), false, "no Proxmox VM"},
		{"stopped VM is down, not restarted", []string{"k8s-master", "k8s-node1"}, []VM{young[0], {Name: "k8s-node1", Status: "stopped"}}, now.Add(-time.Minute), false, "stopped"},
		{"API server older than 20 min", []string{"k8s-master", "k8s-node1"}, young, now.Add(-25 * time.Minute), false, "API server"},
		{"unknown API server start", []string{"k8s-master"}, young, time.Time{}, false, "unknown"},
		{"VM at exactly 20 min", []string{"k8s-master"}, []VM{{Name: "k8s-master", Status: "running", Uptime: 20 * time.Minute}}, now, false, "up"},
	}
	for _, c := range cases {
		got, why, _ := coldStartVerdict(c.nodes, c.vms, c.api, now)
		if got != c.want || !strings.Contains(why, c.why) {
			t.Errorf("%s: got %v %q", c.name, got, why)
		}
	}
	nodes := []corev1.Node{*node("k8s-master", false), *node("dell-worker", true)}
	if got := bootNodes(nodes); len(got) != 1 || got[0] != "k8s-master" {
		t.Errorf("bootNodes = %v, want the opportunistic node left out", got)
	}
}

// detect.cold-start: the key is status.startTime; the container's
// startedAt is the fallback only when startTime is empty.
func TestAPIServerStartFallback(t *testing.T) {
	started := t0.Add(-3 * time.Minute)
	pod := apiPod(t0)
	pod.Status.StartTime = nil
	pod.Status.ContainerStatuses = []corev1.ContainerStatus{{State: corev1.ContainerState{Running: &corev1.ContainerStateRunning{StartedAt: metav1.Time{Time: started}}}}}
	e := newEnv(t, pod)
	got, err := apiServerStart(e.ctx, e.kube)
	if err != nil || !got.Equal(started) {
		t.Fatalf("apiServerStart = %v, %v; want %v", got, err, started)
	}
}

// US1.3, detect.once: after the Cold start is recorded and held, a restarted
// controller applies no second Hold for it.
func TestRestartAppliesNoSecondHold_US1_3(t *testing.T) {
	apiStart := t0.Add(-2 * time.Minute)
	e := newEnv(t, coldStartCluster(apiStart)...)
	e.vms.vms = youngVMs(3 * time.Minute)
	e.start()
	e.tick()
	if e.holdOf("echo") == "" {
		t.Fatal("no first Hold")
	}
	holdAt := e.c.state.HoldAt

	// Someone ends the Hold by hand; the controller restarts inside the window.
	for _, ns := range []string{"echo", "immich"} {
		if err := releaseNamespace(e.ctx, e.kube, ns); err != nil {
			t.Fatal(err)
		}
	}
	e.clock = e.clock.Add(time.Minute)
	e.restart()
	e.tick()
	e.advance(30 * time.Second)
	if e.holdOf("echo") != "" || e.holdOf("immich") != "" {
		t.Fatal("second Hold for the same Cold start")
	}
	if !e.c.state.HoldAt.Equal(holdAt.Time) {
		t.Errorf("HoldAt moved from %v to %v", holdAt, e.c.state.HoldAt)
	}
}

// US1.4, detect.proxmox: Proxmox does not answer: no Hold and
// cold_start_proxmox_up 0 (ColdStartProxmoxUnreadable fires on it after
// 10 min). The read goes on after the window, so the metric recovers.
func TestProxmoxUnreadableNoHold_US1_4(t *testing.T) {
	e := newEnv(t, coldStartCluster(t0.Add(-time.Minute))...)
	e.vms.err = errTest("connection refused")
	e.start()
	e.tick()
	e.advance(30 * time.Second)
	if e.holdOf("echo") != "" {
		t.Fatal("held without Proxmox")
	}
	if got := testutil.ToFloat64(e.c.metrics.proxmoxUp); got != 0 {
		t.Fatalf("cold_start_proxmox_up = %v, want 0", got)
	}
	e.vms.err = nil
	e.clock = e.clock.Add(time.Hour)
	e.tick()
	if got := testutil.ToFloat64(e.c.metrics.proxmoxUp); got != 1 {
		t.Fatalf("cold_start_proxmox_up = %v after recovery, want 1", got)
	}
	if e.holdOf("echo") != "" {
		t.Fatal("held outside the 20 min window")
	}
}

type errTest string

func (e errTest) Error() string { return string(e) }

func TestParseProxmoxResources(t *testing.T) {
	body := []byte(`{"data":[
		{"type":"qemu","name":"k8s-master","status":"running","uptime":298977,"template":0,"vmid":200,"node":"pve"},
		{"type":"qemu","name":"tmpl","status":"stopped","uptime":0,"template":1},
		{"type":"lxc","name":"ct","status":"running","uptime":5},
		{"type":"qemu","name":"k8s-node1","status":"running","uptime":61}
	]}`)
	vms, err := parseProxmoxResources(body)
	if err != nil {
		t.Fatal(err)
	}
	if len(vms) != 2 || vms[0].Name != "k8s-master" || vms[0].Uptime != 298977*time.Second || vms[1].Uptime != 61*time.Second {
		t.Fatalf("vms = %+v", vms)
	}
}

// setAPIStart moves the API server pod's status.startTime, as a kubelet
// restart or a static manifest change does.
func (e *env) setAPIStart(start time.Time) {
	e.t.Helper()
	pod, err := e.kube.CoreV1().Pods(apiServerNamespace).Get(e.ctx, apiServerPod, metav1.GetOptions{})
	if err != nil {
		e.t.Fatal(err)
	}
	pod.Status.StartTime = &metav1.Time{Time: start}
	if _, err := e.kube.CoreV1().Pods(apiServerNamespace).Update(e.ctx, pod, metav1.UpdateOptions{}); err != nil {
		e.t.Fatal(err)
	}
}

// detect.once: the API server pod gets a new startTime during the Release
// (the kubelet restarted inside the first 20 min of the boot). The master
// VM did not boot again, so the Release goes on and nothing released is held
// again. A later boot of the master VM is a new Cold start.
func TestNewAPIStartDuringReleaseIsNotANewColdStart(t *testing.T) {
	apiStart := t0.Add(-time.Minute)
	e := newEnv(t, joinObjs(baseObjects(apiStart), heldApps("a-uf", groupUserFacing, "c-nth", groupNiceToHave))...)
	e.coldStart()
	if !e.released("a-uf") {
		t.Fatal("a-uf not released on the first tick")
	}
	e.operator(true)
	key := e.c.state.ColdStartKey

	e.clock = e.clock.Add(5 * time.Minute)
	e.vms.vms = youngVMs(7 * time.Minute) // the same boot, 5 min later
	e.setAPIStart(e.clock)
	for range 6 {
		e.advance(10 * time.Second)
	}
	if e.c.state.ColdStartKey != key || e.c.state.Kind != kindColdStart {
		t.Fatalf("Cold start key %q, want %q", e.c.state.ColdStartKey, key)
	}
	if !e.released("a-uf") || e.holdOf("a-uf") != "" {
		t.Fatal("a-uf held again after its release")
	}
	if d := e.deployment("a-uf", "app"); *d.Spec.Replicas != 1 {
		t.Fatalf("a-uf/app scaled to %d", *d.Spec.Replicas)
	}

	// A power cut: the master VM boots again and the controller restarts.
	e.clock = e.clock.Add(10 * time.Minute)
	e.vms.vms = youngVMs(2 * time.Minute)
	newStart := e.clock.Add(-time.Minute)
	e.setAPIStart(newStart)
	e.restart()
	e.tick()
	if e.c.state.ColdStartKey != stampOf(newStart).String() {
		t.Fatalf("new boot not recorded as a Cold start: key %q", e.c.state.ColdStartKey)
	}
	if e.c.state.HoldAt.IsZero() {
		t.Fatal("no Hold for the new boot")
	}
}

// detect.once: a Rehearsal inside the first 20 min after a boot changes the
// state's key, but it is not a new boot, so the next detect check applies
// no second Hold.
func TestDetectOnce_RehearsalAfterColdStartAppliesNoSecondHold(t *testing.T) {
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)),
		heldApps("a-uf", groupUserFacing, "c-nth", groupNiceToHave))...)
	e.coldStart()
	for range 4 {
		e.operator(true)
		e.advance(10 * time.Second)
	}
	if e.c.state.Phase != phaseIdle || e.c.state.Kind != kindColdStart {
		t.Fatalf("setup: Cold start not released: %+v", e.c.state)
	}
	e.createTrigger("c-nth")
	e.advance(10 * time.Second)
	if e.c.state.Kind != kindRehearsal {
		t.Fatalf("setup: no Rehearsal: %+v", e.c.state)
	}
	for range 4 {
		e.advance(10 * time.Second)
	}
	if e.c.state.Kind != kindRehearsal || e.holdOf("a-uf") != "" {
		t.Fatalf("second Hold after the Rehearsal: kind %s, a-uf held %q", e.c.state.Kind, e.holdOf("a-uf"))
	}
	if r := e.c.state.Rehearsal; r == nil || strings.Contains(r.Result, "superseded") {
		t.Fatalf("Rehearsal superseded: %+v", r)
	}
}

// detect.cold-start: a check that fails closed logs why at Info, once per
// distinct reason, not every 30 s.
func TestFailClosedReasonLoggedOncePerReason(t *testing.T) {
	e := newEnv(t, coldStartCluster(t0.Add(-time.Minute))...)
	var buf bytes.Buffer
	e.c.log = slog.New(slog.NewTextHandler(&buf, nil))
	e.vms.vms = []VM{{Name: "k8s-master", Status: "running", Uptime: time.Minute}}
	e.start()
	for range 6 {
		e.advance(30 * time.Second)
	}
	e.vms.vms = []VM{{Name: "k8s-master", Status: "running", Uptime: time.Minute}, {Name: "k8s-node1", Status: "stopped"}}
	for range 6 {
		e.advance(30 * time.Second)
	}
	out := buf.String()
	if n := strings.Count(out, "node k8s-node1 has no Proxmox VM of its name"); n != 1 {
		t.Errorf("missing-VM reason logged %d times:\n%s", n, out)
	}
	if n := strings.Count(out, "VM k8s-node1 is stopped"); n != 1 {
		t.Errorf("stopped-VM reason logged %d times:\n%s", n, out)
	}
	if !strings.Contains(out, "level=INFO") {
		t.Errorf("not at Info:\n%s", out)
	}
}

// detect.proxmox: cold_start_proxmox_up is absent until the first Proxmox
// read, so a controller that never read Proxmox does not look like one
// that failed to.
func TestProxmoxUpAbsentUntilFirstRead(t *testing.T) {
	e := newEnv(t, coldStartCluster(t0.Add(-time.Minute))...)
	e.start()
	if n := testutil.CollectAndCount(e.c.metrics.proxmoxUp); n != 0 {
		t.Fatalf("cold_start_proxmox_up exported %d series before any read", n)
	}
	e.tick()
	if got := testutil.ToFloat64(e.c.metrics.proxmoxUp); got != 1 {
		t.Fatalf("cold_start_proxmox_up = %v after a read", got)
	}
}
