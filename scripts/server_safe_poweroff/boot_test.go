package main

// One test per acceptance scenario of specs/008-host-boot/spec.md, User
// Stories 4 to 9, named by its ID, plus the edge cases the spec lists. Each
// drives whole watchdog runs against the fake estate in boot_world_test.go.

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

// hang powers the host off and on into a boot that never reaches Proxmox.
func (w *world) hang() *world {
	w.power = "Off"
	w.logReset("SYS1001", "SYS1003")
	w.run()
	w.advance(5 * time.Minute)
	w.power, w.pveUp, w.bootID = "On", false, ""
	w.logReset("SYS1000", "SYS1003")
	return w.run()
}

// ---- US4: a hung host boot heals itself ----

func TestWatchdogHealsHungHost(t *testing.T) { // watchdog.heals-hung-host
	w := newWorld(t).hang()
	w.runFor(10 * time.Minute)
	w.wantActs()
	w.runFor(5 * time.Minute) // 15 min after the window opened
	w.wantActs("ForceRestart")
	w.wantPosted("heal: ForceRestart the host", "Redfish ForceRestart sent")
	w.runFor(10 * time.Minute)
	w.wantActs("ForceRestart") // once per window
}

func TestWatchdogHostHealWaitsForUPS(t *testing.T) { // watchdog.host-heal-waits-for-ups
	w := newWorld(t)
	w.gate = upsGate{why: "charge 30% (needs 50%)"}
	w.hang().runFor(30 * time.Minute)
	w.wantActs()
	w.wantPosted("the host heal waits for the UPS", "charge 30%")
}

func TestWatchdogNeedsHumanAfterRestart(t *testing.T) { // watchdog.needs-human-after-restart
	w := newWorld(t).hang()
	w.vms[300].Status = "stopped"
	w.runFor(15 * time.Minute)
	w.wantActs("ForceRestart")
	w.runFor(15 * time.Minute)
	w.wantPosted("needs a human", "still silent 15 min after the ForceRestart")
	if len(w.issues) == 0 || !strings.Contains(w.issues[len(w.issues)-1].title, "needs-human") {
		t.Fatalf("no needs-human issue; issues: %v", w.issues)
	}
	// Proxmox comes up later in the window: the watchdog acts on nothing more.
	w.pveUp, w.bootID = true, "boot-2"
	w.reset()
	w.runFor(30 * time.Minute)
	w.wantActs()
}

func TestWatchdogGoodBootQuiet(t *testing.T) { // watchdog.good-boot-quiet
	w := newWorld(t).hang()
	w.runFor(10 * time.Minute)
	w.pveUp, w.bootID = true, "boot-2"
	w.runFor(time.Hour)
	w.wantActs()
	w.wantPosted("Proxmox up")
	w.wantPosted("the boot window closes")
	if w.st.Window != nil {
		t.Fatal("window still open after a healthy boot")
	}
}

func TestWatchdogWebUIDownNotBoot(t *testing.T) { // watchdog.web-ui-down-not-boot
	w := newWorld(t)
	w.pveUp = false
	w.runFor(time.Hour)
	w.wantActs()
	if w.st.Window != nil {
		t.Fatal("a window opened although the boot ID did not change")
	}
}

func TestWatchdogWarmRebootHang(t *testing.T) { // watchdog.warm-reboot-hang
	w := newWorld(t)
	w.pveUp, w.bootID = false, "" // iDRAC stays On
	w.advance(5 * time.Minute).run()
	if w.st.Window == nil {
		t.Fatal("no window opened")
	}
	w.runFor(10 * time.Minute)
	w.wantActs()
	w.runFor(5 * time.Minute)
	w.wantActs("ForceRestart")
}

// ---- US5: boot VMs and nodes come back ----

func TestWatchdogStartsStoppedVM(t *testing.T) { // watchdog.starts-stopped-vm
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].QMP = "stopped", "stopped"
	w.runFor(5 * time.Minute)
	w.wantActs()
	w.runFor(5 * time.Minute) // Proxmox has answered for 10 min
	w.wantActs("start 300")
	w.wantPosted("heal: start VM 300 Windows10")
}

func TestWatchdogResetsHungVM(t *testing.T) { // watchdog.resets-hung-vm
	w := newWorld(t).boot("boot-2")
	w.nodes["k8s-node5"] = false // keeps the window open
	w.runFor(5 * time.Minute)    // the agent answers once
	w.vms[201].agentDead = true
	w.runFor(25 * time.Minute) // silent 25 min: not yet
	if w.hasAct("reset 201") {
		t.Fatalf("reset before 30 min of silence: %v", w.acts)
	}
	w.runFor(10 * time.Minute)
	if !w.hasAct("reset 201") {
		t.Fatalf("no reset after 30 min of silence: %v", w.acts)
	}
	w.wantPosted("reset VM 201 k8s-node1", "guest agent does not answer")

	// A paused VM is reset and then resumed, since a reset leaves it paused.
	w = newWorld(t).boot("boot-2")
	w.vms[205].QMP = "paused"
	w.runFor(15 * time.Minute)
	w.wantActs("reset 205", "resume 205")
	w.wantPosted("QEMU left it paused, so it was resumed")
}

func TestWatchdogResetsHungAgentlessVM(t *testing.T) { // watchdog.resets-hung-agentless-vm
	w := newWorld(t).boot("boot-2")
	w.dnsUp, w.haUp = false, false
	w.runFor(15 * time.Minute) // silent 10 min since first seen: not yet
	w.wantActs()
	w.runFor(5 * time.Minute)
	w.wantActs("reset 100")
	w.wantPosted("10.0.20.1 does not answer DNS")
	w.runFor(5 * time.Minute)
	w.wantActs("reset 100", "reset 103")
	w.wantPosted("does not answer HTTP on port 8123")
}

// OPNsense and Home Assistant are judged by their service even with the guest
// agent on: a dead agent alone resets neither, and a silent service resets
// them after 15 min, not after the agent's 1 h.
func TestServiceVMIgnoresAgent(t *testing.T) { // watchdog.service-vm-ignores-agent
	w := newWorld(t).boot("boot-2")
	w.nodes["k8s-node5"] = false // keeps the window open
	for _, id := range []int{100, 103} {
		w.vms[id].Agent, w.vms[id].agentDead = true, true
	}
	w.runFor(time.Hour + 30*time.Minute)
	if w.hasAct("reset 100") || w.hasAct("reset 103") {
		t.Fatalf("a dead agent reset a VM whose service answers: %v", w.acts)
	}

	w = newWorld(t).boot("boot-2")
	for _, id := range []int{100, 103} {
		w.vms[id].Agent, w.vms[id].agentDead = true, true
	}
	w.dnsUp, w.haUp = false, false
	w.runFor(25 * time.Minute)
	w.wantActs("reset 100", "reset 103")
	w.wantPosted("10.0.20.1 does not answer DNS")
	w.wantPosted("does not answer HTTP on port 8123")
}

func TestWatchdogResetsNotReadyNode(t *testing.T) { // watchdog.resets-notready-node
	w := newWorld(t).boot("boot-2")
	w.nodes["k8s-node1"] = false
	w.nodes["dell-worker"] = false // not a VM on the R730: never acted on
	w.runFor(25 * time.Minute)
	w.wantActs()
	w.runFor(5 * time.Minute)
	w.wantActs("reset 201")
	w.wantPosted("reset VM 201 to heal node k8s-node1")
}

func TestWatchdogHealsOnce(t *testing.T) { // watchdog.heals-once
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true
	w.vms[201].agentDead = true // never heard from: its wait is 1 h
	w.nodes["k8s-node5"] = false
	w.runFor(time.Hour + 50*time.Minute)
	w.wantActs("start 300", "reset 205", "reset 201")
}

func TestWatchdogOneActionPerRun(t *testing.T) { // watchdog.one-action-per-run
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status = "stopped"
	w.vms[220].Status = "stopped"
	w.runFor(10 * time.Minute)
	w.wantActs("start 220")
	w.runFor(5 * time.Minute)
	w.wantActs("start 220", "start 300")

	// The power logic's action takes the run.
	w = newWorld(t).boot("boot-2")
	w.vms[300].Status = "stopped"
	w.powerActed = true
	w.runFor(10 * time.Minute)
	w.wantActs()
	w.powerActed = false
	w.runFor(5 * time.Minute)
	w.wantActs("start 300")
}

func TestWatchdogClosesUnhealthy(t *testing.T) { // watchdog.closes-unhealthy
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true
	w.runFor(time.Hour + 55*time.Minute)
	if w.st.Window == nil {
		t.Fatal("window closed before 2 h")
	}
	w.runFor(5 * time.Minute)
	if w.st.Window != nil {
		t.Fatal("window still open at 2 h")
	}
	w.wantPosted("needs a human", "VM 300 Windows10 stopped")
	last := w.issues[len(w.issues)-1]
	if !strings.Contains(last.title, "[boot-watchdog: needs-human]") || len(last.labels) != 1 {
		t.Fatalf("needs-human issue = %+v", last)
	}
}

func TestWatchdogWatchOnlyOutsideWindow(t *testing.T) { // watchdog.watch-only-outside-window
	w := newWorld(t)
	w.vms[300].Status = "stopped"
	w.runFor(3 * time.Hour)
	w.wantActs()
	for _, c := range w.hostCalls {
		if c != "boot-id" {
			t.Fatalf("outside a window the run called %q; only boot-id is read", c)
		}
	}
}

// ---- US6: pauses ----

func TestPauseDisableFileLogsOnly(t *testing.T) { // pause.disable-file-logs-only
	w := newWorld(t).boot("boot-2")
	w.pause()
	w.vms[300].Status = "stopped"
	w.runFor(time.Hour)
	w.wantActs()
	w.wantPosted("would start VM 300", "powercheck.disable is set")
	if n := strings.Count(w.postLog(), "would start VM 300"); n != 1 {
		t.Fatalf("the would-heal was posted %d times, want once", n)
	}
	if len(w.issues) != 0 || len(w.queue().Pending) != 0 {
		t.Fatalf("an issue was filed or queued while paused")
	}
}

func TestPauseWindowOpenLogsOnly(t *testing.T) { // pause.window-open-logs-only
	w := newWorld(t).boot("boot-2")
	w.markerCode = 200
	w.vms[300].Status = "stopped"
	w.runFor(time.Hour)
	w.wantActs()
	w.wantPosted("would start VM 300", "a maintenance window is open")
}

func TestPauseMarkerUnreadableActs(t *testing.T) { // pause.marker-unreadable-acts
	w := newWorld(t).boot("boot-2")
	w.markerCode = 502
	w.vms[300].Status = "stopped"
	w.runFor(10 * time.Minute)
	w.wantActs("start 300")
	w.wantPosted("start VM 300", "maintenance-window marker could not be read: HTTP 502")
}

func TestPausePlannedRestartActs(t *testing.T) { // pause.planned-restart-acts
	w := newWorld(t)
	w.held = []string{"immich", "nextcloud"} // held by the Cold-start controller, spec 014
	w.boot("boot-2")
	w.vms[300].Status = "stopped"
	w.runFor(10 * time.Minute)
	w.wantActs("start 300")
}

// ---- US7: one Slack thread per boot ----

func TestReportOneThreadPerBoot(t *testing.T) { // report.one-thread-per-boot
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status = "stopped"
	w.runFor(40 * time.Minute)
	for _, m := range []string{"power Off", "power On", "Proxmox up", "heal: start VM 300", "VMs up", "nodes Ready", "apps released"} {
		w.wantPosted(m)
	}
	first := w.posts[0]
	if first.threadTS != "" || !strings.Contains(first.text, "power Off") {
		t.Fatalf("the thread does not start with the boot's first milestone: %+v", first)
	}
	for _, p := range w.posts[1:] {
		if p.threadTS != first.ts {
			t.Fatalf("post outside the boot's thread: %+v", p)
		}
	}
	// The next boot gets a thread of its own.
	w.reset()
	w.boot("boot-3")
	if w.posts[0].threadTS != "" || w.posts[0].ts == first.ts || w.posts[1].threadTS != w.posts[0].ts {
		t.Fatalf("the second boot did not start a new thread: %+v", w.posts)
	}
}

func TestReportAppsReleasedOnce(t *testing.T) { // report.apps-released-once
	w := newWorld(t)
	w.held = []string{"immich"}
	w.boot("boot-2").runFor(time.Hour)
	if w.posted("apps released") {
		t.Fatal("apps released while a namespace is held")
	}
	w.held = nil
	w.runFor(2 * time.Hour)
	if n := strings.Count(w.postLog(), "apps released"); n != 1 {
		t.Fatalf("apps released posted %d times, want once", n)
	}
}

func TestReportPostsLateMilestone(t *testing.T) { // report.posts-late-milestone
	w := newWorld(t)
	w.slackDown = true
	w.boot("boot-2").runFor(20 * time.Minute)
	if len(w.posts) != 0 {
		t.Fatal("posted while Slack was down")
	}
	pending := len(w.st.Outbox)
	w.slackDown = false
	w.runFor(5 * time.Minute)
	if len(w.posts) < pending || !strings.Contains(w.posts[0].text, "`03:00` power Off") || !strings.Contains(w.posts[1].text, "`03:05` power On") {
		t.Fatalf("late milestones not posted in order with their times:\n%s", w.postLog())
	}

	// A 429 stops the run's posting at the first post.
	w = newWorld(t)
	w.slackCode = 429
	w.boot("boot-2")
	calls := w.slackCalls
	w.runFor(5 * time.Minute)
	if w.slackCalls != calls+1 || len(w.st.Outbox) == 0 {
		t.Fatalf("after a 429 the run made %d calls, want 1, outbox %d", w.slackCalls-calls, len(w.st.Outbox))
	}
}

// ---- US8: each heal leaves an issue ----

func TestIssueFiledForHeal(t *testing.T) { // issue.filed-for-heal
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status = "stopped"
	w.runFor(10 * time.Minute)
	if len(w.issues) != 1 {
		t.Fatalf("issues = %d, want 1", len(w.issues))
	}
	is := w.issues[0]
	if is.title != "[boot-watchdog: vm-start:300] start VM 300 Windows10: stopped 10 min after Proxmox came up" || len(is.labels) != 1 || is.labels[0] != 7 {
		t.Fatalf("issue = %q labels %v", is.title, is.labels)
	}
	for _, part := range []string{"### Boot timeline", "power Off", "### Host journal, current boot", "an error line", "### iDRAC lifecycle log", "RAC0702"} {
		if !strings.Contains(is.body, part) {
			t.Fatalf("issue body lacks %q:\n%s", part, is.body)
		}
	}
}

func TestIssueQueuedWhileForgejoDown(t *testing.T) { // issue.queued-while-forgejo-down
	w := newWorld(t).boot("boot-2")
	w.forgejoDown = true
	w.vms[300].Status = "stopped"
	w.runFor(30 * time.Minute)
	if len(w.issues) != 0 || len(w.queue().Pending) != 1 {
		t.Fatalf("issues %d, queued %d; want 0 and 1", len(w.issues), len(w.queue().Pending))
	}
	w.forgejoDown = false
	w.runFor(5 * time.Minute)
	if len(w.issues) != 1 || len(w.queue().Pending) != 0 {
		t.Fatalf("after Forgejo came back: issues %d, queued %d", len(w.issues), len(w.queue().Pending))
	}

	// A 403 stops the run's filing at the first call.
	w = newWorld(t).boot("boot-2")
	w.forgejoCode = 403
	w.vms[300].Status, w.vms[205].QMP = "stopped", "paused"
	w.runFor(15 * time.Minute)
	calls := w.forgejoCalls
	w.runFor(5 * time.Minute)
	if w.forgejoCalls != calls+1 || len(w.queue().Pending) != 2 {
		t.Fatalf("after a 403: %d calls in a run, want 1; queued %d, want 2", w.forgejoCalls-calls, len(w.queue().Pending))
	}
}

func TestIssueCommentOnRepeat(t *testing.T) { // issue.comment-on-repeat
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status = "stopped"
	w.runFor(3 * time.Hour)
	w.vms[300].Status = "stopped"
	w.boot("boot-3").runFor(10 * time.Minute)
	if len(w.issues) != 1 || len(w.issues[0].comments) != 1 {
		t.Fatalf("issues %d, comments %d; want one issue with one comment", len(w.issues), len(w.issues[0].comments))
	}
	// Closed: the next repeat files a new issue.
	w.issues[0].open = false
	w.runFor(3 * time.Hour)
	w.vms[300].Status = "stopped"
	w.boot("boot-4").runFor(10 * time.Minute)
	if len(w.issues) != 2 {
		t.Fatalf("issues = %d, want 2", len(w.issues))
	}
}

func TestIssueRedacted(t *testing.T) { // issue.redacted
	w := newWorld(t).boot("boot-2")
	// Fake secrets, assembled so the repo's secret scanner sees no literal.
	bearer, jwt, password := "fake-"+"bearer-value", strings.Join([]string{"eyJ" + "fakeheader", "fakepayload1", "fakesignature1"}, "."), "fake-"+"password"
	w.journal = fmt.Sprintf("curl -H 'Authorization: Bearer %s' x\nid_token %s\nvault login --password %s", bearer, jwt, password)
	w.vms[300].Status = "stopped"
	w.runFor(10 * time.Minute)
	body := w.issues[0].body
	for _, secret := range []string{bearer, jwt, password} {
		if strings.Contains(body, secret) {
			t.Fatalf("issue body holds %q:\n%s", secret, body)
		}
	}
	if !strings.Contains(body, "Authorization: Bearer [REDACTED]") || !strings.Contains(body, "[REDACTED-JWT]") {
		t.Fatalf("redaction markers missing:\n%s", body)
	}
}

func TestIssueAppNotReady(t *testing.T) { // issue.app-not-ready
	w := newWorld(t)
	w.wls = []workload{
		{Kind: "Deployment", Namespace: "immich", Name: "immich-server", Replicas: 1, Ready: 0},
		{Kind: "StatefulSet", Namespace: "dbaas", Name: "mysql-v26", Replicas: 1, Ready: 1},
		{Kind: "Deployment", Namespace: "p-foo", Name: "app", Replicas: 1, Ready: 0},     // Cloud's
		{Kind: "Deployment", Namespace: "affine", Name: "affine", Replicas: 0, Ready: 0}, // parked at 0
	}
	w.pods = map[string]string{"immich": "immich-server-6d-x2\tPending\t0/1\t3\tCrashLoopBackOff\t{\"app\":\"immich-server\"}\nother-1\tRunning\t1/1\t0\t\t{\"app\":\"other\"}\n"}
	w.boot("boot-2").runFor(20 * time.Minute)
	if !w.posted("apps released") || len(w.issues) != 0 {
		t.Fatalf("apps released %v, issues %d", w.posted("apps released"), len(w.issues))
	}
	w.runFor(30 * time.Minute)
	w.wantActs()
	if len(w.issues) != 1 {
		t.Fatalf("app issues = %d, want 1", len(w.issues))
	}
	is := w.issues[0]
	if is.title != "[boot-watchdog: app:immich/Deployment/immich-server] immich/Deployment/immich-server not Ready after a boot" {
		t.Fatalf("title %q", is.title)
	}
	for _, part := range []string{"immich-server-6d-x2\tPending\t0/1\t3\tCrashLoopBackOff", "kubectl logs -n immich immich-server-6d-x2"} {
		if !strings.Contains(is.body, part) {
			t.Fatalf("app issue lacks %q:\n%s", part, is.body)
		}
	}
	for _, h := range w.hostCalls {
		if strings.HasPrefix(h, "logs ") {
			t.Fatalf("the watchdog read pod logs for a public issue: %q", h)
		}
	}
	if strings.Contains(is.body, "other-1") {
		t.Fatal("app issue lists a pod of another workload")
	}
	w.wantPosted("app check: 1 of 4 not Ready")
}

func TestIssueAppCap(t *testing.T) { // issue.app-cap
	w := newWorld(t)
	for i := 0; i < 14; i++ {
		w.wls = append(w.wls, workload{Kind: "Deployment", Namespace: "ns", Name: string(rune('a' + i)), Replicas: 1})
	}
	w.boot("boot-2").runFor(time.Hour)
	if len(w.issues) != 11 {
		t.Fatalf("issues = %d, want 10 and one more", len(w.issues))
	}
	more := w.issues[10]
	if !strings.Contains(more.title, "4 more workloads") || strings.Count(more.body, "\n- ns/Deployment/") != 4 {
		t.Fatalf("overflow issue %q:\n%s", more.title, more.body)
	}
}

// ---- US9: drills ----

func (w *world) drill(age time.Duration, dryRun bool) *world {
	w.cfg.drill, w.cfg.drillAge, w.cfg.dryRun = true, age, dryRun
	w.run()
	w.cfg.drill, w.cfg.drillAge, w.cfg.dryRun = false, 0, false
	return w
}

func TestDrillStartsWindowsVM(t *testing.T) { // drill.starts-windows-vm, drill.issues-not-broken
	w := newWorld(t)
	w.vms[300].Status = "stopped" // qm shutdown 300
	w.advance(time.Minute).drill(11*time.Minute, false)
	w.wantActs("start 300")
	w.wantPosted("DRILL")
	w.wantPosted("drill: heal: start VM 300 Windows10")
	is := w.issues[0]
	if !strings.HasPrefix(is.title, "[drill] [boot-watchdog: vm-start:300]") || len(is.labels) != 0 || is.open {
		t.Fatalf("drill issue %q labels %v open %v", is.title, is.labels, is.open)
	}
	w.runFor(10 * time.Minute)
	if w.st.Window != nil {
		t.Fatal("drill window still open with every VM up")
	}
}

func TestDrillResetsSuspendedWorker(t *testing.T) { // drill.resets-suspended-worker
	w := newWorld(t)
	w.vms[205].QMP = "paused" // qm suspend 205
	w.nodes["k8s-node5"] = false
	w.advance(time.Minute).drill(16*time.Minute, false)
	w.wantActs() // hung on one run: marked only
	w.runFor(5 * time.Minute)
	w.wantActs("reset 205", "resume 205")
	w.nodes["k8s-node5"] = true
	w.runFor(5 * time.Minute)
	w.wantActs("reset 205", "resume 205")
	if w.st.Window != nil {
		t.Fatal("drill window still open after the node came back")
	}
}

func TestDrillHostWouldRestart(t *testing.T) { // drill.host-would-restart
	w := newWorld(t)
	w.pveUp = false // PVE_URL at a closed port
	w.advance(time.Minute).drill(16*time.Minute, true)
	w.wantActs()
	w.wantPosted("would ForceRestart the host", "dry run")
	if len(w.issues) != 1 || !strings.HasPrefix(w.issues[0].title, "[drill]") || len(w.issues[0].labels) != 0 || w.issues[0].open {
		t.Fatalf("drill issues = %+v", w.issues)
	}
}

// ---- edge cases ----

func TestFirstRunStoresBootID(t *testing.T) {
	w := newWorld(t)
	if w.st.BootID != "boot-1" || w.st.Window != nil || len(w.posts) != 0 {
		t.Fatalf("first run: boot ID %q, window %v, posts %d", w.st.BootID, w.st.Window, len(w.posts))
	}
}

func TestOwnRestartContinuesWindow(t *testing.T) { // watchdog.window-own-restart
	w := newWorld(t).hang()
	opened := w.st.Window.OpenedAt
	w.runFor(15 * time.Minute)
	w.wantActs("ForceRestart")
	w.pveUp, w.bootID = true, "boot-2"
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true
	w.runFor(5 * time.Minute)
	if w.st.Window == nil || w.st.Window.OpenedAt != opened || w.posted("another boot") {
		t.Fatal("the boot after the watchdog's own ForceRestart did not continue its window")
	}
	w.wantPosted("booted again after the ForceRestart")
	// The restart's issue carries the failed boot's journal, read once the
	// host answered again.
	if len(w.issues) != 1 || !strings.Contains(w.issues[0].body, "### Host journal, previous boot") {
		t.Fatalf("host-restart issue: %+v", w.issues)
	}
}

func TestOtherBootOpensNewWindow(t *testing.T) {
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true
	w.runFor(10 * time.Minute)
	w.wantActs("start 300")
	thread := w.st.Report.ID
	w.bootID = "boot-3" // power cycled from the iDRAC GUI between two runs
	w.runFor(15 * time.Minute)
	if w.st.Report.ID == thread {
		t.Fatal("another boot kept the old report")
	}
	w.wantActs("start 300", "start 300") // fresh limits
}

func TestAPIServerDownNoNodeHeal(t *testing.T) {
	w := newWorld(t).boot("boot-2")
	w.nodes = nil
	w.runFor(2 * time.Hour)
	w.wantActs()
	if w.posted("nodes Ready") {
		t.Fatal("posted nodes Ready without the API server")
	}
	w.wantPosted("needs a human", "nodes unknown")
}

// ---- false heals and repeats the council review found (2026-12-26) ----

// One run where ssh and :8006 both miss opens a window on a host that never
// rebooted; the next run's uptime shows it, and nothing is healed, not even
// a VM whose agent has been dead for days.
func TestBlipOnRunningHostIsNotABoot(t *testing.T) { // watchdog.not-a-boot
	w := newWorld(t)
	w.vms[102].agentDead = true
	w.pveUp, w.hostDown = false, true
	w.advance(5 * time.Minute).run()
	if w.st.Window == nil {
		t.Fatal("no window opened on a silent host")
	}
	w.hostDown = false // ssh is back, same boot; pveproxy stays dead
	w.runFor(time.Hour)
	w.wantActs()
	w.wantPosted("not a boot")
	if w.st.Window != nil {
		t.Fatal("the window stayed open on a host up for 48 h")
	}
}

// A stale stored boot ID (a restored state file, a watchdog host that was off) opens no
// window on a host up for hours, so a VM stopped by hand stays stopped.
func TestStaleStateOpensNoWindow(t *testing.T) { // watchdog.not-a-boot
	w := newWorld(t)
	w.st.BootID = "boot-0"
	w.vms[300].Status, w.vms[300].QMP = "stopped", "stopped"
	w.runFor(time.Hour)
	w.wantActs()
	if w.st.Window != nil {
		t.Fatal("a window is open on a host up for 48 h")
	}
}

// A host that stays hung gets one ForceRestart, then "needs a human", and no
// new window until it answers or the power goes Off.
func TestHungHostOneForceRestart(t *testing.T) { // watchdog.heals-once-per-hang
	w := newWorld(t).hang()
	w.runFor(8 * time.Hour)
	w.wantActs("ForceRestart")
	w.pveUp, w.bootID = true, "boot-2"
	w.runFor(10 * time.Minute)
	if w.st.SilentHeld {
		t.Fatal("the hold outlived the host answering")
	}
}

// :8006 and ssh silent while OPNsense and Home Assistant answer is a running
// host (pmxcfs down takes root's authorized_keys with it), not a hung boot.
func TestGuestsAnswerNoForceRestart(t *testing.T) { // watchdog.guests-answer
	w := newWorld(t)
	w.pveUp, w.hostDown, w.guestsLive = false, true, true
	w.runFor(3 * time.Hour)
	w.wantActs()
	w.wantPosted("needs a human", "OPNsense or Home Assistant answer")
}

// An agent ping whose ssh call fails says nothing about the agent; one run
// that sees an agent silent is not enough either.
func TestOneMissedAgentPingNoReset(t *testing.T) { // watchdog.vm-hung-twice
	w := newWorld(t).boot("boot-2")
	w.nodes["k8s-node5"] = false // keeps the window open
	w.vms[102].agentLost = true
	w.runFor(30 * time.Minute)
	w.vms[102].agentLost = false
	for i := 0; i < 3; i++ { // silent on every other run
		w.vms[102].agentDead = true
		w.runFor(5 * time.Minute)
		w.vms[102].agentDead = false
		w.runFor(5 * time.Minute)
	}
	// Silent, then a run that could not ask, then silent: not two in a row.
	w.vms[102].agentDead = true
	w.runFor(5 * time.Minute)
	w.vms[102].agentLost = true
	w.runFor(5 * time.Minute)
	w.vms[102].agentLost = false
	w.runFor(5 * time.Minute)
	for _, a := range w.acts {
		if a == "reset 102" {
			t.Fatalf("devvm reset on single samples: %v", w.acts)
		}
	}
}

// A drill without -dryRun never power-cycles the host.
func TestDrillNeverForceRestarts(t *testing.T) { // watchdog.drill
	w := newWorld(t)
	w.pveUp = false
	w.advance(time.Minute).drill(16*time.Minute, false)
	w.runFor(30 * time.Minute)
	w.wantActs()
	w.wantPosted("a drill never power-cycles the host")
}

// The watchdog's own ForceRestart reading Off for a run keeps the boot's one
// report, so "apps released" still comes in its thread.
func TestOwnRestartOffKeepsReport(t *testing.T) { // report.one-thread-per-boot
	w := newWorld(t).hang()
	w.runFor(15 * time.Minute)
	w.wantActs("ForceRestart")
	report := w.st.Report.ID
	w.power = "Off"
	w.advance(5 * time.Minute).run()
	w.power, w.pveUp, w.bootID = "On", true, "boot-2"
	w.runFor(20 * time.Minute)
	if w.st.Report.ID != report || w.st.Report.AppsReleasedAt == 0 {
		t.Fatalf("report %s (was %s), apps released at %d", w.st.Report.ID, report, w.st.Report.AppsReleasedAt)
	}
}

// A heal is never sent before the state that records it is on disk, and one
// that was not sent is not used up: the next run that can save sends it.
func TestHealNotSentUnsaved(t *testing.T) {
	w := newWorld(t).hang()
	w.runFor(10 * time.Minute)
	w.saveErr = fmt.Errorf("no space left on device")
	w.runFor(5 * time.Minute)
	w.wantActs()
	w.wantPosted("heal skipped", "no space left on device")
	w.saveErr = nil
	w.runFor(5 * time.Minute)
	w.wantActs("ForceRestart")
	if w.posted("still silent 15 min after the ForceRestart") {
		t.Fatal("reported a ForceRestart that was never sent")
	}
}

// Most nodes NotReady is a cluster fault: no worker is reset for it.
func TestClusterFaultNoNodeReset(t *testing.T) { // watchdog.node-reset-cluster-fault
	w := newWorld(t).boot("boot-2")
	for n := range w.nodes {
		w.nodes[n] = false
	}
	w.runFor(time.Hour)
	w.wantActs()
	w.wantPosted("most nodes are NotReady")
}

// hasAct is true when the watchdog did a.
func (w *world) hasAct(a string) bool {
	for _, x := range w.acts {
		if x == a {
			return true
		}
	}
	return false
}

// A host that hangs while a boot window is already open (a degraded boot,
// then a reboot that hangs) still gets its ForceRestart.
func TestHangInsideOpenWindowHealed(t *testing.T) { // watchdog.host-heal
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true // keeps the window open
	w.runFor(40 * time.Minute)
	w.pveUp, w.bootID = false, "" // warm reboot into a hang; iDRAC stays On
	w.runFor(10 * time.Minute)
	if w.hasAct("ForceRestart") {
		t.Fatal("ForceRestart before the 15 min wait")
	}
	w.runFor(10 * time.Minute)
	if !w.hasAct("ForceRestart") {
		t.Fatalf("no ForceRestart for a hang inside an open window: %v\n%s", w.acts, w.postLog())
	}
}

// A window whose host heal the UPS gate held back for its whole 2 h does not
// hold the next one: once the gate opens, the hang is healed.
func TestHeldHealNotLost(t *testing.T) { // watchdog.heals-once-per-hang
	w := newWorld(t)
	w.gate = upsGate{why: "charge 40% (needs 50%)"}
	w.hang().runFor(2*time.Hour + 10*time.Minute)
	w.wantActs()
	if w.st.SilentHeld {
		t.Fatal("held after a window that sent no ForceRestart")
	}
	w.gate = upsGate{ok: true}
	w.runFor(20 * time.Minute)
	w.wantActs("ForceRestart")
}

// A real hang while a drill window is open closes the drill window and gets a
// real one, with its ForceRestart and a real issue.
func TestHangDuringDrillWindowHealed(t *testing.T) { // watchdog.drill-gives-way
	w := newWorld(t)
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true // keeps the drill window open
	w.advance(time.Minute).drill(11*time.Minute, false)
	w.pveUp, w.bootID = false, ""
	w.runFor(20 * time.Minute)
	if !w.hasAct("ForceRestart") {
		t.Fatalf("no ForceRestart for a hang during a drill: %v\n%s", w.acts, w.postLog())
	}
	if w.st.Window == nil || w.st.Window.Drill {
		t.Fatal("the hang is still watched by a drill window")
	}
}

// A running iDRAC job, such as a firmware flash in the Lifecycle Controller,
// holds the host heal until it ends.
func TestIDRACJobHoldsHostHeal(t *testing.T) { // watchdog.idrac-job
	w := newWorld(t).hang()
	w.idracJob = "JID_1 Firmware Update: BIOS (Running)"
	w.runFor(30 * time.Minute)
	w.wantActs()
	w.wantPosted("waits for an iDRAC job", "Firmware Update: BIOS")
	w.idracJob = ""
	w.runFor(5 * time.Minute)
	w.wantActs("ForceRestart")

	// A job stuck in Running holds the heal 45 min, then the heal goes on.
	w = newWorld(t).hang()
	w.idracJob = "JID_2 Firmware Update: PERC (Running)"
	w.runFor(45 * time.Minute)
	w.wantActs()
	w.runFor(10 * time.Minute)
	w.wantActs("ForceRestart")
	w.wantPosted("the heal goes on")
}

// Guests answering stops only the host heal: a hung VM is reset while :8006
// stays silent, and once Proxmox comes up the VM starts go on too.
func TestGuestsAnswerKeepsVMHeals(t *testing.T) { // watchdog.guests-answer
	w := newWorld(t)
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true
	w.vms[205].QMP = "paused"
	w.pveUp = false
	w.boot("boot-2").runFor(20 * time.Minute)
	w.wantActs("reset 205", "resume 205")
	w.wantPosted("needs a human", "its VMs run")
	w.pveUp = true
	w.runFor(15 * time.Minute)
	w.wantActs("reset 205", "resume 205", "start 300")
}

// One missed probe after a ForceRestart that worked is not "still silent":
// the window keeps healing.
func TestBlipAfterRestartKeepsHealing(t *testing.T) { // watchdog.needs-human
	w := newWorld(t).hang()
	w.runFor(15 * time.Minute)
	w.wantActs("ForceRestart")
	w.pveUp, w.bootID = true, "boot-2"
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true // keeps the window open
	w.runFor(10 * time.Minute)
	w.pveUp, w.bootID = false, "" // one run sees neither :8006 nor ssh
	w.advance(5 * time.Minute).run()
	w.pveUp, w.bootID = true, "boot-2"
	w.runFor(15 * time.Minute)
	if w.posted("still silent 15 min after the ForceRestart") || w.st.Window == nil || w.st.Window.NeedsHuman {
		t.Fatalf("one missed probe after the ForceRestart stopped the window:\n%s", w.postLog())
	}
	if !w.hasAct("start 300") {
		t.Fatalf("the window stopped healing: %v", w.acts)
	}
}

// A slow but healthy boot is timed from its own start, not from the old
// boot's shutdown that opened the window.
func TestSlowBootNotForceRestarted(t *testing.T) { // watchdog.host-heal
	w := newWorld(t)
	w.pveUp, w.bootID = false, "" // shutdown: :8006 and ssh go quiet
	w.advance(5 * time.Minute).run()
	w.runFor(10 * time.Minute)
	w.bootID = "boot-2" // ssh is back 13 min in; the boot started 3 min ago
	for _, v := range w.vms {
		v.Status, v.QMP = "stopped", "stopped"
	}
	w.advance(3 * time.Minute).run()
	w.runFor(5 * time.Minute)
	w.wantActs()
}

// A run that sees neither :8006 nor ssh breaks "hung on two runs in a row".
func TestSilentRunBreaksHungRow(t *testing.T) { // watchdog.vm-hung-twice
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true // keeps the window open
	w.runFor(20 * time.Minute)                               // agents answer; 300 started once
	w.vms[102].agentDead = true
	w.runFor(5 * time.Minute) // hung, run 1
	w.pveUp, w.bootID = false, ""
	w.runFor(5 * time.Minute) // the host is unseen
	w.pveUp, w.bootID = true, "boot-2"
	w.runFor(5 * time.Minute) // hung again, but not two in a row
	if w.hasAct("reset 102") {
		t.Fatalf("reset across an unseen run: %v", w.acts)
	}
}

// Guests answering, then a full lockup: the host heal comes back.
func TestGuestsAnsweredThenHangHealed(t *testing.T) { // watchdog.guests-answer
	w := newWorld(t)
	w.pveUp, w.hostDown, w.guestsLive = false, true, true
	w.runFor(20 * time.Minute)
	w.wantPosted("needs a human", "its VMs run")
	w.guestsLive = false // the host reboots into a hang: VMs quiet
	w.bootID = ""
	w.logReset()
	w.runFor(10 * time.Minute)
	w.wantActs() // 15 min from the VMs going quiet, not from the window
	w.wantPosted("stopped answering too")
	w.runFor(10 * time.Minute)
	w.wantActs("ForceRestart")

	// One run where both guest probes miss does not power-cycle a host that
	// runs its VMs.
	w = newWorld(t)
	w.pveUp, w.hostDown, w.guestsLive = false, true, true
	w.runFor(20 * time.Minute)
	w.guestsLive = false
	w.advance(5 * time.Minute).run()
	w.guestsLive = true
	w.runFor(time.Hour)
	w.wantActs()
}

// After guests-answer, the 2 h close holds new windows while the VMs still
// answer, so one fault files one issue; the hold ends when they go quiet.
func TestGuestsHeldNoNewWindows(t *testing.T) { // watchdog.guests-answer
	w := newWorld(t)
	w.pveUp, w.hostDown, w.guestsLive = false, true, true
	w.runFor(8 * time.Hour)
	opened := 0
	for _, p := range w.posts {
		if strings.Contains(p.text, "boot window open") {
			opened++
		}
	}
	if opened != 1 || !w.st.GuestsHeld {
		t.Fatalf("%d windows opened in 8 h, held %v; want 1 and true", opened, w.st.GuestsHeld)
	}
	w.wantActs()
	w.guestsLive = false // the host reboots and hangs for real
	w.bootID = ""
	w.logReset()
	w.runFor(25 * time.Minute)
	w.wantActs("ForceRestart")
}

// A ForceRestart the iDRAC refuses 3 times: "needs a human", and no hold,
// so the next window tries again.
func TestThirdRefusalNotHeld(t *testing.T) { // watchdog.host-heal
	w := newWorld(t).hang()
	w.restartRefusals = 3
	w.runFor(2*time.Hour + 5*time.Minute)
	w.wantActs()
	w.wantPosted("refused the ForceRestart 3 times")
	if w.posted("still silent 15 min after the ForceRestart") || w.st.SilentHeld {
		t.Fatalf("a refused ForceRestart counted as sent; held %v", w.st.SilentHeld)
	}
	w.runFor(25 * time.Minute)
	w.wantActs("ForceRestart")
}

// A node read NotReady on one run only keeps its VM.
func TestNodeOneNotReadyNoReset(t *testing.T) { // watchdog.vm-hung-twice
	w := newWorld(t).boot("boot-2")
	w.vms[300].Status, w.vms[300].stayDown = "stopped", true // keeps the window open
	w.runFor(40 * time.Minute)
	w.nodes["k8s-node1"] = false
	w.advance(5 * time.Minute).run()
	w.nodes["k8s-node1"] = true
	w.runFor(30 * time.Minute)
	if w.hasAct("reset 201") {
		t.Fatalf("node VM reset on one NotReady read: %v", w.acts)
	}
}

// A guest that answered and then restarts itself for updates keeps its QEMU
// uptime; its agent gets 30 min of silence, not two runs.
func TestGuestRestartForUpdatesNotReset(t *testing.T) { // watchdog.vm-hung
	w := newWorld(t).boot("boot-2")
	w.nodes["k8s-node5"] = false // keeps the window open
	w.runFor(40 * time.Minute)   // VM 300's agent answers throughout
	w.vms[300].agentDead = true  // Windows restarts into "Working on updates"
	w.runFor(20 * time.Minute)
	if w.hasAct("reset 300") {
		t.Fatalf("VM 300 reset 20 min into an update: %v", w.acts)
	}
}

// When the hung boot kept its journal in RAM, the "previous boot" excerpt is
// the healthy boot before it; the issue says so.
func TestHungBootLeftNoJournal(t *testing.T) { // issue.on-heal
	w := newWorld(t)
	w.journal = "--- boot boot-1 ---\n--- errors (priority err and up) ---\nDec 26 a line of the healthy boot"
	w.hang().runFor(15 * time.Minute)
	w.wantActs("ForceRestart")
	w.pveUp, w.bootID = true, "boot-2"
	w.runFor(5 * time.Minute)
	if len(w.issues) == 0 || !strings.Contains(w.issues[0].body, "the hung boot left no journal on disk") {
		t.Fatalf("host-restart issue does not say its journal is of the wrong boot: %+v", w.issues)
	}
}

// Windows installing updates keeps its agent silent before its services
// start: an agent never heard from in the window gets 1 h, not 15 min.
func TestWindowsUpdateNotReset(t *testing.T) { // watchdog.vm-hung
	w := newWorld(t).boot("boot-2")
	w.vms[300].agentDead = true
	w.nodes["k8s-node5"] = false // keeps the window open
	w.runFor(50 * time.Minute)
	if w.hasAct("reset 300") {
		t.Fatalf("VM 300 reset while its agent had not yet started: %v", w.acts)
	}
	w.runFor(15 * time.Minute)
	if !w.hasAct("reset 300") {
		t.Fatalf("VM 300 never reset after 1 h: %v", w.acts)
	}
}

// A ForceRestart the iDRAC refuses is not done, so the next run tries again.
func TestRefusedForceRestartRetried(t *testing.T) { // watchdog.host-heal
	w := newWorld(t).hang()
	w.restartRefusals = 1
	w.runFor(15 * time.Minute)
	w.wantActs()
	w.wantPosted("refused the ForceRestart")
	w.runFor(5 * time.Minute)
	w.wantActs("ForceRestart")
	if w.posted("still silent 15 min after the ForceRestart") {
		t.Fatal("reported a refused ForceRestart as sent")
	}
}

// A network cut is not a boot: :8006, ssh, OPNsense and Home Assistant all
// go silent, but the iDRAC logged no reset and the host's kernel does not
// answer TCP. No ForceRestart; one "needs a human", and no new window every
// 2 h while the cut lasts.
func TestNetworkCutNoForceRestart(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.hostDown, w.kernelDown = false, true, true
	w.runFor(5 * time.Hour)
	w.wantActs()
	w.wantPosted("needs a human", "a network cut or a frozen host")
	if n := w.countPosts("a network cut or a frozen host"); n != 1 {
		t.Fatalf("the network cut was reported %d times, want once", n)
	}
	opened := 0
	for _, p := range w.posts {
		if strings.Contains(p.text, "boot window open") {
			opened++
		}
	}
	if opened != 1 || !w.st.NoRebootHeld {
		t.Fatalf("%d windows opened, held %v; want 1 and true", opened, w.st.NoRebootHeld)
	}
	w.pveUp, w.hostDown, w.kernelDown = true, false, false // the cut ends
	w.runFor(10 * time.Minute)
	w.wantActs()
	if w.st.NoRebootHeld || w.st.Window != nil {
		t.Fatal("the hold or a window outlived the cut")
	}
}

// A warm reboot that hangs before the network comes up: the kernel is
// silent, but the iDRAC logged the reset, so the host heal applies.
func TestWarmRebootLoggedResetHealed(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.bootID, w.kernelDown = false, "", true
	w.logReset()
	w.runFor(20 * time.Minute)
	w.wantActs("ForceRestart")
}

// A network cut, then someone power-cycles the host from the iDRAC between
// two runs, and the boot hangs: the reset shows, and the heal follows 15 min
// later.
func TestNetworkCutThenRebootHealed(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.hostDown, w.kernelDown = false, true, true
	w.runFor(20 * time.Minute)
	w.wantActs()
	w.logReset()
	w.runFor(10 * time.Minute)
	w.wantActs()
	w.wantPosted("the host shows a reboot now")
	w.runFor(10 * time.Minute)
	w.wantActs("ForceRestart")
}

func (w *world) countPosts(part string) int {
	n := 0
	for _, p := range w.posts {
		if strings.Contains(p.text, part) {
			n++
		}
	}
	return n
}

// A host that rebooted cleanly and then loses its network within 30 min:
// the reboot's own reset is before the new mark, so it is no sign.
func TestRebootThenCutNoForceRestart(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.runFor(10 * time.Minute)
	w.bootID = "boot-2" // an in-OS reboot between two runs
	w.logReset()
	w.runFor(10 * time.Minute) // healthy again, under its new boot ID
	w.pveUp, w.hostDown, w.kernelDown = false, true, true
	w.runFor(time.Hour)
	if w.hasAct("ForceRestart") {
		t.Fatalf("a network cut after a clean reboot got a ForceRestart: %v", w.acts)
	}
}

// A lifecycle log that cannot be read is not "no reset": the heal waits a
// run instead of reporting a network cut and restarting its 15 min wait.
func TestUnreadableLogWaits(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.bootID, w.kernelDown = false, "", true // hangs before its network is up
	w.logReset()                                      // a power cycle the watchdog missed
	w.runFor(15 * time.Minute)
	w.lcErrs = 1
	w.runFor(5 * time.Minute) // the heal is due, and the read fails
	w.wantActs()
	if w.posted("a network cut") {
		t.Fatal("an unreadable log was reported as a network cut")
	}
	w.runFor(5 * time.Minute)
	w.wantActs("ForceRestart")
}

// A window opened by power Off then On needs no further sign while :8006
// has not answered, even with the kernel silent and the log unreadable.
func TestPowerOnWindowNeedsNoSign(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.lcBroken, w.kernelDown = true, true
	w.hang().runFor(15 * time.Minute)
	w.wantActs("ForceRestart")
}

// A drill skips the check: its dry run still says what it would do.
func TestDrillNeedsNoSign(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.bootID, w.kernelDown = false, "", true
	w.advance(time.Minute).drill(16*time.Minute, true)
	w.wantActs()
	w.wantPosted("would ForceRestart the host", "dry run")
}

// After a network cut report, ssh answers with a new boot (it rebooted and
// its network came up late) while :8006 stays silent: the heal applies.
func TestNoRebootClearsWhenSSHAnswers(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.hostDown, w.kernelDown = false, true, true
	w.runFor(20 * time.Minute)
	w.wantPosted("a network cut or a frozen host")
	w.hostDown, w.bootID = false, "boot-2" // ssh answers; the boot is 3 min old
	for _, v := range w.vms {
		v.Status, v.QMP = "stopped", "stopped"
	}
	w.runFor(25 * time.Minute)
	w.wantActs("ForceRestart")
}

// During a cut, one run where the kernel refuses (a sign) and then the
// silence again: the cut is still reported once a window.
func TestNetworkCutFlapReportedOnce(t *testing.T) { // watchdog.not-a-network-cut
	w := newWorld(t)
	w.pveUp, w.hostDown, w.kernelDown = false, true, true
	w.runFor(20 * time.Minute)
	w.bootID, w.kernelDown = "", false // one run: the kernel refuses :22
	w.advance(5 * time.Minute).run()
	w.bootID, w.kernelDown = "boot-1", true
	w.runFor(90 * time.Minute)
	w.wantActs()
	if n := w.countPosts("a network cut or a frozen host"); n != 1 {
		t.Fatalf("the network cut was reported %d times, want once", n)
	}
}
