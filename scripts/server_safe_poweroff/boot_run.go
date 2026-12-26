package main

// One run of the boot watchdog: observe, decide (boot_decide.go), take at most
// one heal, then report to Slack and Forgejo. The outside world sits behind
// small interfaces so the tests drive the whole run with fakes.

import (
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/golang/glog"
)

type bootConfig struct {
	pveURL       string // :8006, configurable for the host drill (watchdog.targets)
	markerURL    string // the maintenance-window marker (pause.window)
	disableFile  string // powercheck.disable (pause.file)
	issuesFile   string // boot-issues.json, the issue queue (issue.queue)
	slackChannel string
	drill        bool          // open a drill window now (watchdog.drill)
	drillAge     time.Duration // backdate it
	dryRun       bool          // report what it would do, act on nothing
}

// hostWrapper runs one verb of boot-watchdog-pve on the host over ssh.
type hostWrapper interface {
	call(args ...string) (string, error)
}

type prober interface {
	httpAnswers(url string) bool
	dnsAnswers(addr string) bool
	marker(url string) (int, error)
}

type idracAPI interface {
	forceRestart() error
	lifecycleSince(t time.Time) (string, error)
}

type bootRunner struct {
	cfg     bootConfig
	now     func() time.Time
	host    hostWrapper
	probe   prober
	idrac   idracAPI
	slack   slackAPI   // nil: no token, milestones wait in the outbox
	forgejo forgejoAPI // nil: no token, issues wait in the queue
}

// upsGate is the power logic's power-on gate, which the host heal also needs
// (watchdog.host-heal).
type upsGate struct {
	ok  bool
	why string
}

const (
	pveHomeAssistantURL = "http://192.168.1.8:8123/"
	opnsenseDNS         = "10.0.20.1:53"
)

// bootStatus is what the run pushes to Prometheus, so the alerts see a
// watchdog that cannot reach the host or cannot post its report.
type bootStatus struct {
	wrapperUp     bool // the host wrapper answered this run
	windowOpen    bool
	pendingPosts  int
	pendingIssues int
}

// run is the boot logic of one watchdog run. powerActed is true when the
// power logic sent an iDRAC reset this run; the boot logic then takes no heal
// (watchdog.one-action).
func (b *bootRunner) run(st *bootState, power string, gate upsGate, powerActed bool) (status bootStatus) {
	q := loadIssueQueue(b.cfg.issuesFile)
	defer func() {
		saveIssueQueue(b.cfg.issuesFile, q)
		status.windowOpen = st.Window != nil
		status.pendingPosts, status.pendingIssues = len(st.Outbox), len(q.Pending)
	}()

	o := b.observe(st, power, gate, b.cfg.drill)
	status.wrapperUp = o.BootID != ""
	if b.cfg.drill {
		b.openDrill(st, o)
	}
	d := decideBoot(st, o)
	b.finishWaitingIssues(st, q, o)
	if w := st.Window; w != nil {
		glog.Infof("boot: window open since %s (%s), :8006 answers %v, boot ID %q, %d heals due",
			time.Unix(w.OpenedAt, 0).Format("15:04"), w.Reason, o.PVEUp, o.BootID, len(d.Heals))
	} else {
		glog.Infof("boot: watching, no window; :8006 answers %v, boot ID %q", o.PVEUp, o.BootID)
	}

	var paused, markerNote string
	if len(d.Heals) > 0 || d.NeedsHuman != "" || d.AppCheck {
		paused, markerNote = b.pause()
	}
	w := d.Window
	dry := b.cfg.dryRun || (w != nil && w.DryRun)
	now := b.now().Unix()
	switch {
	case len(d.Heals) == 0:
	case powerActed:
		glog.Warningf("boot: the power logic acted this run; %s waits for the next run", d.Heals[0].describe())
	case paused != "" || dry:
		// pause.disable-file-logs-only, pause.window-open-logs-only, watchdog.drill
		why := paused
		if why == "" {
			why = "dry run"
		}
		for _, h := range d.Heals {
			glog.Warningf("[DRY-RUN] boot: would %s (%s)", h.describe(), why)
			if w.Would[h.key()] {
				continue
			}
			w.Would[h.key()] = true
			text := fmt.Sprintf("would %s (%s, so nothing was done)", h.describe(), why)
			st.note(now, text)
			if paused == "" && w.Drill {
				q.add(b.newIssue(st, w, h.key(), "would "+h.describe(), text, "current"))
			}
		}
	default:
		b.take(st, q, w, d.Heals[0], markerNote)
	}

	if d.NeedsHuman != "" && paused == "" && (!dry || w.Drill) {
		q.add(b.newIssue(st, w, "needs-human", "needs a human after a boot", d.NeedsHuman, "current"))
	}
	if d.AppCheck {
		b.appCheck(st, q, paused)
	}

	b.flushSlack(st)
	b.fileIssues(q)
	return status
}

func (b *bootRunner) observe(st *bootState, power string, gate upsGate, drill bool) bootObs {
	o := bootObs{Now: b.now(), Power: power, UPSGate: gate.ok, UPSWhy: gate.why}
	if power != "On" {
		return o
	}
	o.PVEUp = b.probe.httpAnswers(b.cfg.pveURL)
	if out, err := b.host.call("boot-id"); err != nil {
		glog.Warningf("boot: the host wrapper does not answer: %v", err)
	} else {
		o.BootID = strings.TrimSpace(out)
	}
	inWindow := st.Window != nil || drill
	if o.BootID == "" || !(inWindow || st.reportWaiting()) {
		return o
	}

	if out, err := b.host.call("vms"); err != nil {
		glog.Warningf("boot: list boot VMs: %v", err)
	} else if vms, err := parseVMs(out); err != nil {
		glog.Warningf("boot: parse boot VMs: %v", err)
	} else {
		o.VMs, o.VMsKnown = vms, true
	}
	if out, err := b.host.call("nodes"); err != nil {
		glog.Warningf("boot: list nodes: %v", err)
	} else {
		o.Nodes = parseNodes(out)
	}
	if st.reportWaiting() {
		if out, err := b.host.call("namespaces"); err != nil {
			glog.Warningf("boot: list namespaces: %v", err)
		} else {
			o.Held, o.HeldKnown = parseHeld(out), true
		}
	}
	if !inWindow {
		return o
	}
	for i := range o.VMs {
		vm := &o.VMs[i]
		vm.ServiceOK = true
		if vm.Status != "running" || vm.QMP != "running" {
			continue
		}
		if vm.Agent {
			out, err := b.host.call("agent-ping", strconv.Itoa(vm.ID))
			vm.AgentOK = err == nil && strings.TrimSpace(out) == "ok"
		}
		switch vm.ID {
		case vmOPNsense:
			vm.ServiceOK = b.probe.dnsAnswers(opnsenseDNS)
		case vmHomeAssistant:
			vm.ServiceOK = b.probe.httpAnswers(pveHomeAssistantURL)
		}
	}
	return o
}

// openDrill opens a drill window now, backdated by -drillAge, so a drill need
// not wait out the spec's waits (drill.*).
func (b *bootRunner) openDrill(st *bootState, o bootObs) {
	now := o.Now.Unix()
	if o.Power != "On" {
		glog.Errorf("boot: -drill needs the host On (iDRAC says %s); no drill window opened", o.Power)
		return
	}
	if st.Window != nil {
		st.note(now, "a drill replaces this open window")
	}
	w := st.openWindow(now, "drill", true, b.cfg.dryRun)
	w.OpenedAt = now - secs(b.cfg.drillAge)
	w.BootID = o.BootID
	if o.PVEUp {
		w.ProxmoxUpAt = w.OpenedAt
	}
	mode := ""
	if b.cfg.dryRun {
		mode = ", dry run"
	}
	st.note(now, fmt.Sprintf("drill window open, backdated %s%s", fmtDur(secs(b.cfg.drillAge)), mode))
}

// pause reads the two pauses: the disable file, then the maintenance-window
// marker. A marker that does not answer 200 or 404 pauses nothing, and the
// report says so (pause.window-unknown).
func (b *bootRunner) pause() (paused, markerNote string) {
	if fileExists(b.cfg.disableFile) {
		return "paused: " + b.cfg.disableFile + " is set", ""
	}
	code, err := b.probe.marker(b.cfg.markerURL)
	switch {
	case err != nil:
		return "", fmt.Sprintf(" (the maintenance-window marker could not be read: %v)", err)
	case code == 200:
		return "paused: a maintenance window is open", ""
	case code == 404:
		return "", ""
	default:
		return "", fmt.Sprintf(" (the maintenance-window marker could not be read: HTTP %d)", code)
	}
}

// take sends one heal. A heal that fails still uses its once-per-window
// limit, and the report says it failed.
func (b *bootRunner) take(st *bootState, q *issueQueue, w *bootWindow, h heal, markerNote string) {
	now := b.now().Unix()
	w.Healed[h.key()] = now
	glog.Warningf("boot: heal: %s", h.describe())
	id := strconv.Itoa(h.VMID)
	var err error
	result := "done"
	switch h.Kind {
	case healHostRestart:
		w.ForceRestartAt = now
		err = b.idrac.forceRestart()
		result = "Redfish ForceRestart sent"
	case healVMStart:
		_, err = b.host.call("start", id)
	default:
		// Proxmox's reset is QEMU system_reset, which leaves a paused guest
		// paused, so resume it when it is.
		if _, err = b.host.call("reset", id); err == nil {
			out, serr := b.host.call("status", id)
			if serr == nil && qmpPaused(out) {
				result = "done; QEMU left it paused, so it was resumed"
				if _, rerr := b.host.call("resume", id); rerr != nil {
					err = fmt.Errorf("reset done, resume failed: %w", rerr)
				}
			}
		}
	}
	if err != nil {
		result = "FAILED: " + err.Error()
		glog.Errorf("boot: heal %s failed: %v", h.key(), err)
	}
	text := fmt.Sprintf("heal: %s. %s%s", h.describe(), result, markerNote)
	st.note(now, text)
	journal := "current"
	if h.Kind == healHostRestart {
		journal = "previous" // read once the host is back (issue.on-heal)
	}
	q.add(b.newIssue(st, w, h.key(), h.describe(), text, journal))
}

func qmpPaused(status string) bool {
	for _, line := range strings.Split(status, "\n") {
		if k, v, ok := strings.Cut(line, ":"); ok && strings.TrimSpace(k) == "qmpstatus" {
			v = strings.TrimSpace(v)
			return v == "paused" || v == "prelaunch"
		}
	}
	return false
}

// newIssue queues an issue for a heal or a "needs a human". Its journal
// excerpt and iDRAC log are read now, or for a host restart once the host
// answers again (finishWaitingIssues).
func (b *bootRunner) newIssue(st *bootState, w *bootWindow, key, summary, text, journal string) issueItem {
	now := b.now().Unix()
	title := fmt.Sprintf("[boot-watchdog: %s] %s", key, summary)
	drill := w != nil && w.Drill
	if drill {
		title = "[drill] " + title
	}
	it := issueItem{Key: key, Title: title, Drill: drill, At: now, Text: text, Report: st.Report.ID,
		Timeline: append([]timelineEntry(nil), st.Report.Timeline...)}
	if w != nil {
		it.WindowOpenedAt, it.WindowReason = w.OpenedAt, w.Reason
	}
	if journal == "previous" {
		it.WaitJournal, it.WaitBootID, it.WaitUntil = journal, st.BootID, it.WindowOpenedAt+secs(windowMax)
		return it
	}
	b.finishIssue(st, &it, journal)
	return it
}

// finishWaitingIssues reads the failed boot's journal for a host restart once
// the host answers with a new boot ID, or gives up when the window would have
// closed.
func (b *bootRunner) finishWaitingIssues(st *bootState, q *issueQueue, o bootObs) {
	for i := range q.Pending {
		it := &q.Pending[i]
		if it.Body != "" || it.WaitJournal == "" {
			continue
		}
		switch {
		case o.BootID != "" && o.BootID != it.WaitBootID:
			b.finishIssue(st, it, it.WaitJournal)
		case o.Now.Unix() >= it.WaitUntil:
			it.Journal = "(the host did not answer with a new boot within 2 h of the window opening, so its journal was not read)"
			b.finishIssue(st, it, "")
		}
	}
}

func (b *bootRunner) finishIssue(st *bootState, it *issueItem, journal string) {
	if journal != "" {
		it.JournalBoot = journal
		out, err := b.host.call("journal", journal)
		if err != nil {
			out = fmt.Sprintf("(could not read the host journal: %v)", err)
		}
		it.Journal = out
	}
	lc, err := b.idrac.lifecycleSince(time.Unix(it.WindowOpenedAt, 0))
	if err != nil {
		lc = fmt.Sprintf("(could not read the iDRAC lifecycle log: %v)", err)
	}
	if r := st.Report; r != nil && r.ID == it.Report {
		it.Timeline = append([]timelineEntry(nil), r.Timeline...)
	}
	it.Body = redact(renderIssueBody(*it, lc))
	it.WaitJournal = ""
}

const appIssueCap = 10 // issue.apps-cap

// appCheck files one issue per Deployment or StatefulSet that is not Ready 30
// min after "apps released", and acts on none (issue.apps).
func (b *bootRunner) appCheck(st *bootState, q *issueQueue, paused string) {
	now := b.now().Unix()
	out, err := b.host.call("workloads")
	if err != nil {
		glog.Warningf("boot: app check: list workloads: %v (retry next run)", err)
		return
	}
	all := parseWorkloads(out)
	var bad []workload
	for _, wl := range all {
		if !strings.HasPrefix(wl.Namespace, "p-") && wl.Ready < wl.Replicas {
			bad = append(bad, wl)
		}
	}
	st.Report.AppCheckDone = true
	if len(bad) == 0 {
		st.note(now, fmt.Sprintf("app check: all %d Deployments and StatefulSets Ready", len(all)))
		return
	}
	var names []string
	for _, wl := range bad {
		names = append(names, wl.id())
	}
	if paused != "" {
		st.note(now, fmt.Sprintf("app check: %d not Ready (%s); %s, so no issues filed", len(bad), strings.Join(names, ", "), paused))
		return
	}
	for i, wl := range bad {
		if i == appIssueCap {
			rest := names[appIssueCap:]
			q.add(b.appIssue(st, "apps-more", fmt.Sprintf("%d more workloads not Ready after a boot", len(rest)),
				"Not Ready 30 min after apps released, beyond the first 10:\n\n- "+strings.Join(rest, "\n- ")))
			break
		}
		q.add(b.appIssue(st, "app:"+wl.id(), wl.id()+" not Ready after a boot", b.workloadDetail(wl)))
	}
	st.note(now, fmt.Sprintf("app check: %d of %d not Ready 30 min after apps released, issues filed: %s", len(bad), len(all), strings.Join(names, ", ")))
}

func (b *bootRunner) appIssue(st *bootState, key, summary, detail string) issueItem {
	it := issueItem{Key: key, Title: fmt.Sprintf("[boot-watchdog: %s] %s", key, summary), At: b.now().Unix(),
		Text: summary, Report: st.Report.ID, Timeline: append([]timelineEntry(nil), st.Report.Timeline...), Detail: detail}
	it.Body = redact(renderIssueBody(it, ""))
	return it
}

// workloadDetail is the pod status of a workload and the last log lines of
// its first pod that is not Ready.
func (b *bootRunner) workloadDetail(wl workload) string {
	var s strings.Builder
	fmt.Fprintf(&s, "%s: %d of %d replicas Ready.\n\n", wl.id(), wl.Ready, wl.Replicas)
	out, err := b.host.call("pods", wl.Namespace)
	if err != nil {
		fmt.Fprintf(&s, "(could not list its pods: %v)\n", err)
		return s.String()
	}
	pods := podsOf(parsePods(out), wl.Selector)
	s.WriteString("```text\nPOD\tPHASE\tREADY\tRESTARTS\tREASON\n")
	logPod := ""
	for _, p := range pods {
		fmt.Fprintf(&s, "%s\t%s\t%s\t%d\t%s\n", p.Name, p.Phase, p.Ready, p.Restarts, p.Reason)
		if logPod == "" && !p.allReady() {
			logPod = p.Name
		}
	}
	s.WriteString("```\n")
	if logPod == "" && len(pods) > 0 {
		logPod = pods[0].Name
	}
	if logPod != "" {
		logs, err := b.host.call("logs", wl.Namespace, logPod)
		if err != nil {
			logs = fmt.Sprintf("(could not read its logs: %v)", err)
		}
		fmt.Fprintf(&s, "\nLast log lines of %s:\n\n```text\n%s\n```\n", logPod, strings.TrimRight(logs, "\n"))
	}
	return s.String()
}
