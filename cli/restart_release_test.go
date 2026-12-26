package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"
)

func rsRunRelease(t *testing.T, f *fakeRsCluster, o rsReleaseOpts) (string, error) {
	t.Helper()
	var out bytes.Buffer
	err := rsRelease(context.Background(), f.env(&out), o)
	return out.String(), err
}

// rsHeldWaveCluster is rsWaveCluster after a full hold took effect.
func rsHeldWaveCluster(t *testing.T) (*fakeRsCluster, map[string]int32) {
	t.Helper()
	f := rsWaveCluster(t)
	counts := map[string]int32{}
	for k, w := range f.workloads {
		counts[k] = w.replicas
	}
	if out, err := rsRunHold(t, f, rsHoldOpts{}); err != nil {
		t.Fatalf("hold: %v\n%s", err, out)
	}
	f.writes, f.calls = nil, nil
	return f, counts
}

func (f *fakeRsCluster) readyIn(ns string) bool {
	for _, w := range f.workloads {
		if w.ns == ns && w.kind != rsCronJob && (w.ready < w.replicas || w.annotations[rsRecordKey] != "") {
			return false
		}
	}
	return true
}

// US3-1, release.order, release.wait: release waits for the core, then
// removes the hold from group 2, then 3, then 4, batch by batch with
// uptime-kuma last, and each workload returns to its count.
func TestRestartRelease_groupsInOrderBatchByBatch(t *testing.T) {
	f, counts := rsHeldWaveCluster(t)
	var readyBefore []string
	batch := map[string]int{"mailserver": 1, "vaultwarden": 1, "immich": 2, "echo": 3, "forgejo": 3, "uptime-kuma": 4}
	f.onClear = func(ns string) {
		for _, earlier := range f.writesOf("clear") {
			if batch[earlier] < batch[ns] && !f.readyIn(earlier) {
				readyBefore = append(readyBefore, fmt.Sprintf("%s released before %s was Ready", ns, earlier))
			}
		}
	}
	out, err := rsRunRelease(t, f, rsReleaseOpts{})
	if err != nil {
		t.Fatalf("release: %v\n%s", err, out)
	}
	want := "mailserver,vaultwarden,immich,forgejo,echo,uptime-kuma"
	if got := strings.Join(f.writesOf("clear"), ","); got != want {
		t.Fatalf("released %s, want %s", got, want)
	}
	if len(readyBefore) > 0 {
		t.Fatalf("a batch started before the one before it was Ready: %v", readyBefore)
	}
	for k, w := range f.workloads {
		if w.kind != rsCronJob && w.replicas != counts[k] {
			t.Errorf("%s back at %d, had %d", k, w.replicas, counts[k])
		}
		if _, ok := w.annotations[rsRecordKey]; ok {
			t.Errorf("%s still has a record", k)
		}
	}
	if b := f.w(rsCronJob, "mailserver", "backup"); b.suspended {
		t.Error("the CronJob is still suspended after release")
	}
	for _, line := range []string{
		"[1/4] 2-must-have: mailserver, vaultwarden (5 workloads) Ready in ",
		"[2/4] 3-user-facing: immich (3 workloads) Ready in ",
		"[3/4] 4-nice-to-have: forgejo, echo (3 workloads) Ready in ",
		"[4/4] 4-nice-to-have: uptime-kuma (1 workloads) Ready in ",
		"Every released workload is Ready.",
	} {
		if !strings.Contains(out, line) {
			t.Errorf("release output has no %q:\n%s", line, out)
		}
	}
}

// release.order: name order within a group, at most 40 workloads per
// batch, a namespace over 40 alone, uptime-kuma last whatever its group.
func TestRestartBatches_packing(t *testing.T) {
	ns := func(name string, g rsGroup, n int) rsNamespace {
		x := rsNamespace{Name: name, Group: g}
		for i := 0; i < n; i++ {
			x.Workloads = append(x.Workloads, rsWorkload{Kind: rsDeployment, Namespace: name, Name: fmt.Sprint(i)})
		}
		return x
	}
	in := []rsNamespace{
		ns("e", rsMustHave, 6), ns("uptime-kuma", rsMustHave, 1), ns("d", rsMustHave, 50),
		ns("c", rsMustHave, 16), ns("b", rsMustHave, 20), ns("a", rsMustHave, 10),
		ns("z", rsUserFacing, 40), ns("y", rsUserFacing, 0),
		ns("m", rsNiceToHave, 42),
	}
	var got []string
	for _, b := range rsBatches(in) {
		got = append(got, fmt.Sprintf("%s:%s=%d", b.Group, strings.Join(b.names(), "+"), b.count()))
	}
	want := []string{
		"2-must-have:a+b=30", "2-must-have:c=16", "2-must-have:d=50", "2-must-have:e=6",
		"3-user-facing:y+z=40",
		"4-nice-to-have:m=42",
		"2-must-have:uptime-kuma=1",
	}
	if strings.Join(got, " ") != strings.Join(want, " ") {
		t.Fatalf("batches\n got %v\nwant %v", got, want)
	}
}

// release.order: forgejo leads its group, because apps such as
// claude-agent clone from it when they start. On 2026-12-24 a rehearsal
// released claude-agent two batches before forgejo, and its batch waited
// the full 10 min.
func TestRestartBatches_forgejoFirst(t *testing.T) {
	ns := func(name string, n int) rsNamespace {
		x := rsNamespace{Name: name, Group: rsNiceToHave}
		for i := 0; i < n; i++ {
			x.Workloads = append(x.Workloads, rsWorkload{Kind: rsDeployment, Namespace: name, Name: fmt.Sprint(i)})
		}
		return x
	}
	in := []rsNamespace{ns("a", 30), ns("claude-agent", 10), ns("forgejo", 6)}
	var got []string
	for _, b := range rsBatches(in) {
		got = append(got, fmt.Sprintf("%s=%d", strings.Join(b.names(), "+"), b.count()))
	}
	want := []string{"forgejo+a=36", "claude-agent=10"}
	if strings.Join(got, " ") != strings.Join(want, " ") {
		t.Fatalf("batches\n got %v\nwant %v", got, want)
	}
}

// US3-2, release.gate: with group 1 not healthy, release prints the
// failing checks and releases nothing until they pass.
func TestRestartRelease_waitsForGroup1(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	tr := f.w(rsDeployment, "traefik", "traefik")
	tr.ready = 0
	tr.readyAt = f.now.Add(3 * time.Minute)
	f.vaultActive(false)
	f.nodeRun["10.0.20.102"].answers["pgrep -x fstrim"] = fakeRsAnswer{err: &mtNodeUnreachable{errors.New("connect timed out")}}
	start := f.now
	var firstClear time.Time
	f.onClear = func(string) {
		if firstClear.IsZero() {
			firstClear = f.now
			if tr.ready != 3 {
				t.Errorf("released with traefik %d/3 Ready", tr.ready)
			}
		}
	}
	// Vault gets a leader after 2 min.
	var out bytes.Buffer
	env := f.env(&out)
	sleep := env.Sleep
	env.Sleep = func(ctx context.Context, d time.Duration) error {
		if f.now.Sub(start) >= 2*time.Minute {
			f.vaultActive(true)
		}
		return sleep(ctx, d)
	}
	if err := rsRelease(context.Background(), env, rsReleaseOpts{}); err != nil {
		t.Fatalf("release: %v\n%s", err, out.String())
	}
	if firstClear.Sub(start) < 3*time.Minute {
		t.Fatalf("first release %s after start, before traefik was Ready", firstClear.Sub(start))
	}
	s := out.String()
	if n := strings.Count(s, "node k8s-node2 (10.0.20.102) is unreachable"); n != 1 {
		t.Errorf("the unreachable node is printed %d times over 18 tries, want once:\n%s", n, s)
	}
	for _, want := range []string{
		"vault: no Ready pod with label vault-active=true in vault",
		"traefik: deploy/traefik in traefik: 0/3 Ready",
		"Group 1 is healthy after 3m0s.",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("release output has no %q:\n%s", want, s)
		}
	}
}

// US3-2, release.gate: at 30 min release exits non-zero, releases nothing
// and names the failing checks.
func TestRestartRelease_gateTimeoutReleasesNothing(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	f.cnpg("Setting up primary", "pg-cluster-v18-1", false)
	start := f.now
	out, err := rsRunRelease(t, f, rsReleaseOpts{})
	if err == nil {
		t.Fatalf("release exited zero with group 1 down:\n%s", out)
	}
	if !strings.Contains(err.Error(), "group 1 is not healthy after 30m0s (postgres); released nothing") {
		t.Fatalf("err = %v", err)
	}
	if !strings.Contains(out, `postgres: cluster dbaas/pg-cluster-v18 is in phase "Setting up primary"`) {
		t.Fatalf("output does not name the failing check:\n%s", out)
	}
	if len(f.writes) != 0 {
		t.Fatalf("release wrote %v after a failed gate", f.writes)
	}
	if waited := f.now.Sub(start); waited < 30*time.Minute || waited > 30*time.Minute+rsPollEvery {
		t.Fatalf("release waited %s", waited)
	}
}

// US3-3: --force skips the health wait.
func TestRestartRelease_forceSkipsTheGate(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	tr := f.w(rsDeployment, "traefik", "traefik")
	tr.ready, tr.stuckReady = 0, true
	start := f.now
	out, err := rsRunRelease(t, f, rsReleaseOpts{Force: true, Namespaces: []string{"echo"}})
	if err != nil {
		t.Fatalf("release --force: %v\n%s", err, out)
	}
	if got := f.writesOf("clear"); len(got) != 1 || got[0] != "echo" {
		t.Fatalf("released %v", got)
	}
	if f.now.Sub(start) > 2*time.Minute || !strings.Contains(out, "--force: skipping the group 1 checks.") {
		t.Fatalf("release --force waited %s:\n%s", f.now.Sub(start), out)
	}
}

const rsTrimPath = "/var/lib/kubelet/plugins/kubernetes.io/csi/csi.proxmox.sinextra.dev/abc/globalmount"

func rsStuckTrimNodes(f *fakeRsCluster) *fakeRsNode {
	n := f.nodeRun["10.0.20.101"]
	n.answers["pgrep -x fstrim"] = fakeRsAnswer{out: "4242\n777\n888\n999\n"}
	n.answers["ps -o etimes=,args= -p 4242"] = fakeRsAnswer{out: "  812 fstrim -v " + rsTrimPath + "\n"}
	n.answers["mountpoint -q "+rsTrimPath] = fakeRsAnswer{err: fakeRsExit(32)}
	n.answers["ps -o etimes=,args= -p 777"] = fakeRsAnswer{out: "  60 fstrim -v /young\n"}
	n.answers["mountpoint -q /young"] = fakeRsAnswer{err: fakeRsExit(32)}
	n.answers["ps -o etimes=,args= -p 888"] = fakeRsAnswer{out: "  900 fstrim -v /mounted\n"}
	n.answers["mountpoint -q /mounted"] = fakeRsAnswer{}
	// The nodes' weekly fstrim.service: its last word is an option, which
	// mountpoint rejects with exit 1, not 32. It must not be killed.
	n.answers["ps -o etimes=,args= -p 999"] = fakeRsAnswer{out: "  900 /sbin/fstrim --listed-in /etc/fstab:/proc/self/mountinfo --verbose --quiet-unsupported\n"}
	n.answers["mountpoint -q --quiet-unsupported"] = fakeRsAnswer{err: fakeRsExit(1)}
	n.answers["kill -9 4242"] = fakeRsAnswer{}
	f.nodeRun["10.0.20.102"].answers["pgrep -x fstrim"] = fakeRsAnswer{err: &mtNodeUnreachable{errors.New("ssh: connect to host 10.0.20.102 port 22: Connection timed out")}}
	return n
}

// US3-4, release.fstrim: a trim running over 1 min on a path that is not
// a mount point is killed, with the node, PID and path printed. A young
// trim, one on a mount point and the system's weekly trim stay; an
// unreachable node is skipped.
func TestRestartRelease_killsAStuckFstrim(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	n := rsStuckTrimNodes(f)
	out, err := rsRunRelease(t, f, rsReleaseOpts{Namespaces: []string{"echo"}})
	if err != nil {
		t.Fatalf("release: %v\n%s", err, out)
	}
	kills := 0
	for _, c := range n.calls {
		if strings.HasPrefix(c, "kill") {
			kills++
			if c != "kill -9 4242" {
				t.Errorf("killed the wrong process: %q", c)
			}
		}
	}
	if kills != 1 {
		t.Fatalf("kills %d, calls %v", kills, n.calls)
	}
	for _, want := range []string{
		"fstrim: killed PID 4242 on node k8s-node1 (10.0.20.101), path " + rsTrimPath + ", running 812 s",
		"fstrim: node k8s-node2 (10.0.20.102) is unreachable, skipped",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("release output has no %q:\n%s", want, out)
		}
	}
}

// US3-5, release.wait, release.summary: a batch not Ready after 5 min is
// named, release goes on to the next batch, ends with the workloads not
// Ready and exits non-zero.
func TestRestartRelease_batchTimeoutNamesAndGoesOn(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	f.w(rsDeployment, "immich", "immich-1").stuckReady = true
	out, err := rsRunRelease(t, f, rsReleaseOpts{Namespaces: []string{"echo", "immich"}})
	if err == nil || !strings.Contains(err.Error(), "1 workload(s) not Ready") {
		t.Fatalf("err = %v\n%s", err, out)
	}
	if got := strings.Join(f.writesOf("clear"), ","); got != "immich,echo" {
		t.Fatalf("released %s", got)
	}
	for _, want := range []string{
		"[1/2] 3-user-facing: immich (3 workloads) not Ready after 300 s:",
		"    Deployment immich/immich-1: 0/1 Ready",
		"[2/2] 4-nice-to-have: echo (1 workloads) Ready in ",
		"Not Ready (1):\n  Deployment immich/immich-1: 0/1 Ready",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("release output has no %q:\n%s", want, out)
		}
	}
}

// US3-6, release.resumable: a second run skips namespaces no longer held.
func TestRestartRelease_rerunSkipsReleasedNamespaces(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	delete(f.namespaces["mailserver"].Annotations, rsHoldKey)
	delete(f.namespaces["vaultwarden"].Annotations, rsHoldKey)
	f.advance(time.Minute)
	out, err := rsRunRelease(t, f, rsReleaseOpts{})
	if err != nil {
		t.Fatalf("release: %v\n%s", err, out)
	}
	if got := strings.Join(f.writesOf("clear"), ","); got != "immich,forgejo,echo,uptime-kuma" {
		t.Fatalf("released %s", got)
	}
	if strings.Contains(out, "mailserver") {
		t.Fatalf("release mentions a namespace that is no longer held:\n%s", out)
	}
}

// US3-7: with no hold, release prints "Nothing is held." and exits zero.
func TestRestartRelease_nothingHeld(t *testing.T) {
	f := rsWaveCluster(t)
	out, err := rsRunRelease(t, f, rsReleaseOpts{})
	if err != nil || out != "Nothing is held.\n" {
		t.Fatalf("err %v, output %q", err, out)
	}
	if len(f.writes) != 0 {
		t.Fatalf("wrote %v", f.writes)
	}
}

// US6-1, cli.dry-run: hold and release print what they would do and
// change nothing; release shows the fstrim finds, the group 1 checks and
// each batch in order.
func TestRestartDryRun_changesNothing(t *testing.T) {
	f := rsWaveCluster(t)
	out, err := rsRunHold(t, f, rsHoldOpts{DryRun: true})
	if err != nil {
		t.Fatalf("hold --dry-run: %v\n%s", err, out)
	}
	for _, want := range []string{
		"Dry run: changes nothing.",
		`downscaler/force-downtime="until 2026-12-24T04:00:00Z"`,
		"2-must-have: mailserver, vaultwarden",
		"3-user-facing: immich",
		"4-nice-to-have: echo, forgejo, uptime-kuma",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("hold --dry-run output has no %q:\n%s", want, out)
		}
	}
	if len(f.writes) != 0 || f.now != rsT0 {
		t.Fatalf("hold --dry-run wrote %v or waited %s", f.writes, f.now.Sub(rsT0))
	}

	// Nothing held: release --dry-run shows the plan for a release after a hold.
	out, err = rsRunRelease(t, f, rsReleaseOpts{DryRun: true})
	if err != nil {
		t.Fatalf("release --dry-run: %v\n%s", err, out)
	}
	if !strings.HasPrefix(out, "Nothing is held.\n") || !strings.Contains(out, "[4/4] 4-nice-to-have: uptime-kuma (1 workloads)") {
		t.Fatalf("release --dry-run with nothing held:\n%s", out)
	}

	g, _ := rsHeldWaveCluster(t)
	n := rsStuckTrimNodes(g)
	g.w(rsDeployment, "traefik", "traefik").ready = 0
	g.w(rsDeployment, "traefik", "traefik").stuckReady = true
	before := g.now
	out, err = rsRunRelease(t, g, rsReleaseOpts{DryRun: true})
	if err != nil {
		t.Fatalf("release --dry-run: %v\n%s", err, out)
	}
	order := []string{
		"Dry run: changes nothing.",
		"fstrim: would kill PID 4242 on node k8s-node1 (10.0.20.101), path " + rsTrimPath,
		"ok    operator: deploy/go-kube-downscaler in kube-downscaler: 1/1 Ready",
		"FAIL  traefik: deploy/traefik in traefik: 0/3 Ready",
		"[1/4] 2-must-have: mailserver, vaultwarden (5 workloads)",
		"[2/4] 3-user-facing: immich (3 workloads)",
		"[3/4] 4-nice-to-have: forgejo, echo (3 workloads)",
		"[4/4] 4-nice-to-have: uptime-kuma (1 workloads)",
	}
	at := 0
	for _, want := range order {
		i := strings.Index(out[at:], want)
		if i < 0 {
			t.Fatalf("release --dry-run output has no %q after offset %d:\n%s", want, at, out)
		}
		at += i + len(want)
	}
	for _, c := range n.calls {
		if strings.HasPrefix(c, "kill") {
			t.Fatalf("release --dry-run killed: %q", c)
		}
	}
	if len(g.writes) != 0 || g.now != before {
		t.Fatalf("release --dry-run wrote %v or waited %s", g.writes, g.now.Sub(before))
	}
}

// US6-2, cli.namespace: --namespace acts on the named namespaces only and
// refuses a group 1 namespace, a Cloud namespace and one that is missing.
func TestRestartNamespaceFlag_actsOnNamedAndRefusesGroup1(t *testing.T) {
	f := rsWaveCluster(t)
	if out, err := rsRunHold(t, f, rsHoldOpts{Namespaces: []string{"echo", "echo"}}); err != nil {
		t.Fatalf("hold --namespace echo: %v\n%s", err, out)
	}
	if got := f.writesOf("hold"); len(got) != 1 || got[0] != "echo" {
		t.Fatalf("held %v", got)
	}
	if f.w(rsDeployment, "forgejo", "forgejo-0").replicas != 1 {
		t.Fatal("hold --namespace echo held forgejo")
	}

	for _, tc := range []struct{ ns, want string }{
		{"traefik", "namespace traefik is in group 1-critical, which is never held"},
		{"kube-system", "namespace kube-system is in group 1-critical, which is never held"},
		{"p-salsa", "namespace p-salsa is a Cloud namespace: Cloud owns it, and it is never held"},
		{"nosuch", "namespace nosuch does not exist"},
	} {
		g := rsWaveCluster(t)
		out, err := rsRunHold(t, g, rsHoldOpts{Namespaces: []string{"echo", tc.ns}})
		if err == nil || !strings.Contains(out, tc.want) || len(g.writes) != 0 {
			t.Errorf("hold --namespace %s: err %v writes %v\n%s", tc.ns, err, g.writes, out)
		}
		g.hold("echo", rsT0.Add(time.Hour))
		out, err = rsRunRelease(t, g, rsReleaseOpts{Namespaces: []string{"echo", tc.ns}})
		if err == nil || !strings.Contains(out, tc.want) || len(g.writes) != 0 {
			t.Errorf("release --namespace %s: err %v writes %v\n%s", tc.ns, err, g.writes, out)
		}
	}

	h, _ := rsHeldWaveCluster(t)
	if out, err := rsRunRelease(t, h, rsReleaseOpts{Namespaces: []string{"forgejo"}}); err != nil {
		t.Fatalf("release --namespace forgejo: %v\n%s", err, out)
	}
	if got := h.writesOf("clear"); len(got) != 1 || got[0] != "forgejo" {
		t.Fatalf("released %v", got)
	}
}

// US3-8, release.retry, release.summary: a failed hold removal is tried
// again. One that still fails after 2 min is named, release goes on to the
// next batch, and it ends with the namespace still held and a non-zero exit.
func TestRestartRelease_failedClearIsRetriedThenSkipped(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	f.clearFails["vaultwarden"] = 2
	out, err := rsRunRelease(t, f, rsReleaseOpts{})
	if err != nil {
		t.Fatalf("release with 2 failed removals: %v\n%s", err, out)
	}
	if got := strings.Join(f.writesOf("clear"), ","); got != "mailserver,vaultwarden,immich,forgejo,echo,uptime-kuma" {
		t.Fatalf("released %s", got)
	}

	g, _ := rsHeldWaveCluster(t)
	g.clearFails["vaultwarden"] = 1 << 20
	out, err = rsRunRelease(t, g, rsReleaseOpts{})
	if err == nil || err.Error() != "1 namespace(s) still held" {
		t.Fatalf("err = %v\n%s", err, out)
	}
	if got := strings.Join(g.writesOf("clear"), ","); got != "mailserver,immich,forgejo,echo,uptime-kuma" {
		t.Fatalf("released %s", got)
	}
	if _, ok := g.namespaces["vaultwarden"].Annotations[rsHoldKey]; !ok {
		t.Fatal("vaultwarden lost its hold")
	}
	const why = `namespace vaultwarden: tried for 2m0s: namespaces "vaultwarden": context deadline exceeded`
	for _, want := range []string{
		"[1/4] 2-must-have: mailserver, vaultwarden (5 workloads) Ready in ",
		"    Hold not removed from " + why + "\n[2/4] 3-user-facing: immich",
		"[4/4] 4-nice-to-have: uptime-kuma (1 workloads) Ready in ",
		"Released 5 namespaces in 4 batches in ",
		"Every released workload is Ready.\nStill held (1). Run release again, or the hold ends by itself at its end time:\n  " + why + "\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("release output has no %q:\n%s", want, out)
		}
	}
}

// release.gate: started before the API server answers, release reads
// again inside the 30 min window and prints the error once a minute. When
// the API server never answers, it releases nothing and exits non-zero.
func TestRestartRelease_waitsForTheAPIServer(t *testing.T) {
	refused := errors.New("dial tcp 10.0.20.100:6443: connect: connection refused")
	f, _ := rsHeldWaveCluster(t)
	f.readErr = refused
	start := f.now
	var out bytes.Buffer
	env := f.env(&out)
	sleep := env.Sleep
	env.Sleep = func(ctx context.Context, d time.Duration) error {
		if f.now.Sub(start) >= 3*time.Minute {
			f.readErr = nil
		}
		return sleep(ctx, d)
	}
	if err := rsRelease(context.Background(), env, rsReleaseOpts{}); err != nil {
		t.Fatalf("release: %v\n%s", err, out.String())
	}
	s := out.String()
	if n := strings.Count(s, `cannot read the cluster: list namespaces in "": `+refused.Error()); n != 4 {
		t.Errorf("the read error is printed %d times in 190 s, want once a minute:\n%s", n, s)
	}
	if !strings.Contains(s, "Waiting up to 26m50s for the group 1 checks.") || len(f.writesOf("clear")) != 6 {
		t.Errorf("release after the API server came back, clears %v:\n%s", f.writesOf("clear"), s)
	}

	g, _ := rsHeldWaveCluster(t)
	g.readErr = refused
	start = g.now
	s, err := rsRunRelease(t, g, rsReleaseOpts{})
	if err == nil || err.Error() != `cannot read the cluster after 30m0s: list namespaces in "": `+refused.Error()+"; released nothing" {
		t.Fatalf("err = %v\n%s", err, s)
	}
	if len(g.writes) != 0 {
		t.Fatalf("release wrote %v", g.writes)
	}
	if waited := g.now.Sub(start); waited != 30*time.Minute {
		t.Fatalf("release waited %s", waited)
	}
}

// release.summary: when the cluster cannot be read at the end, release
// still prints the summary, with Ready as each batch's wait left it.
func TestRestartRelease_summaryWhenTheLastReadFails(t *testing.T) {
	f, _ := rsHeldWaveCluster(t)
	f.onClear = func(ns string) {
		if ns == "uptime-kuma" {
			f.readErr = errors.New("etcdserver: request timed out")
		}
	}
	out, err := rsRunRelease(t, f, rsReleaseOpts{})
	if err == nil || err.Error() != "1 workload(s) not Ready" {
		t.Fatalf("err = %v\n%s", err, out)
	}
	const held = "Deployment uptime-kuma/uptime-kuma-0: the operator still holds it at 0 (record 1)"
	const timedOut = `list namespaces in "": etcdserver: request timed out`
	for _, want := range []string{
		"[4/4] 4-nice-to-have: uptime-kuma (1 workloads) not Ready after 300 s:\n    " + held + "\n    The last read failed: " + timedOut + "\n",
		"Released 6 namespaces in 4 batches in ",
		"The last check failed: cannot read the cluster after 2m0s: " + timedOut + ". Ready below is as each batch's wait left it.\n",
		"Not Ready (1):\n  " + held + "\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("release output has no %q:\n%s", want, out)
		}
	}
}
