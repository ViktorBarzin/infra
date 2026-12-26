package main

// The boot watchdog's decision (specs/008-host-boot/spec.md, User Stories 4 to
// 7). decideBoot is pure: it reads one run's observations and the saved state,
// updates the state (the boot window, the report's milestones) and returns the
// heals that are due, first one first. boot_run.go takes at most one of them.

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

// The waits the spec names. Each is counted from a time saved in the state, so
// a run every 5 min acts at most one run interval after the wait ends.
const (
	hostHealWait    = 15 * time.Minute // watchdog.host-heal
	restartWait     = 15 * time.Minute // watchdog.needs-human
	vmStartWait     = 10 * time.Minute // watchdog.vm-start
	vmHungWait      = 15 * time.Minute // watchdog.vm-hung
	nodeResetWait   = 30 * time.Minute // watchdog.node-reset
	windowMax       = 2 * time.Hour    // watchdog.window-closes
	appCheckWait    = 30 * time.Minute // issue.apps
	offRestartGrace = 10 * time.Minute // a ForceRestart may read as Off for a moment
	reportMaxAge    = 24 * time.Hour   // stop waiting for "apps released"
	timelineMax     = 100
)

// The agentless boot VMs and the service that shows each is alive
// (watchdog.vm-hung).
const (
	vmOPNsense      = 100
	vmHomeAssistant = 103
)

type bootState struct {
	BootID    string                 `json:"boot_id,omitempty"`    // the host's boot ID, last read
	LastPower string                 `json:"last_power,omitempty"` // iDRAC power state, last run
	Window    *bootWindow            `json:"window,omitempty"`
	Report    *bootReport            `json:"report,omitempty"` // the latest boot's report; outlives its window
	Outbox    []slackPost            `json:"outbox,omitempty"` // milestones not yet in Slack, oldest first
	Threads   map[string]slackThread `json:"threads,omitempty"`
}

type bootWindow struct {
	OpenedAt        int64            `json:"opened_at"`
	Reason          string           `json:"reason"`
	Drill           bool             `json:"drill,omitempty"`
	DryRun          bool             `json:"dry_run,omitempty"`
	BootID          string           `json:"boot_id,omitempty"` // the boot this window watches, once read
	ProxmoxUpAt     int64            `json:"proxmox_up_at,omitempty"`
	ForceRestartAt  int64            `json:"force_restart_at,omitempty"`
	RestartBootSeen bool             `json:"restart_boot_seen,omitempty"`
	NeedsHuman      bool             `json:"needs_human,omitempty"`
	VMsUp           bool             `json:"vms_up,omitempty"`
	NodesReady      bool             `json:"nodes_ready,omitempty"`
	UPSWaitPosted   bool             `json:"ups_wait_posted,omitempty"`
	Healed          map[string]int64 `json:"healed,omitempty"` // heal key -> when it was taken
	Would           map[string]bool  `json:"would,omitempty"`  // heal keys reported as "would"
}

type bootReport struct {
	ID             string          `json:"id"`
	StartedAt      int64           `json:"started_at"`
	Drill          bool            `json:"drill,omitempty"`
	HadWindow      bool            `json:"had_window,omitempty"`
	Timeline       []timelineEntry `json:"timeline,omitempty"`
	AppsReleasedAt int64           `json:"apps_released_at,omitempty"`
	AppCheckDone   bool            `json:"app_check_done,omitempty"`
}

type timelineEntry struct {
	At   int64  `json:"at"`
	Text string `json:"text"`
}

type slackPost struct {
	Report string `json:"report"`
	At     int64  `json:"at"`
	Text   string `json:"text"`
}

type slackThread struct {
	Channel string `json:"channel"`
	TS      string `json:"ts"`
}

// bootObs is what one run saw. Unknown parts are marked as such, because the
// decision differs between "not Ready" and "could not ask".
type bootObs struct {
	Now       time.Time
	Power     string // iDRAC: "On" or "Off"
	PVEUp     bool   // :8006 answered
	BootID    string // "" when the wrapper did not answer
	VMsKnown  bool
	VMs       []vmObs
	Nodes     map[string]bool // node name -> Ready; nil when the API server did not answer
	HeldKnown bool
	Held      []string // namespaces carrying downscaler/force-downtime
	UPSGate   bool     // the power logic's power-on gate passes
	UPSWhy    string   // why it does not
}

type vmObs struct {
	ID        int
	Name      string
	Order     int // Proxmox startup order; 0 = none
	Agent     bool
	Status    string // qm status: running, stopped
	QMP       string // qmpstatus: running, paused, prelaunch
	Uptime    int64  // seconds
	AgentOK   bool   // guest agent answered; meaningful when Agent
	ServiceOK bool   // DNS for OPNsense, HTTP for Home Assistant; true for the rest
}

type healKind string

const (
	healHostRestart healKind = "host-restart"
	healVMStart     healKind = "vm-start"
	healVMReset     healKind = "vm-reset"
	healNodeReset   healKind = "node-reset"
)

type heal struct {
	Kind healKind
	VMID int
	Name string // the VM's name; for a node reset, also the node's
	Why  string
}

// key names the failure, for the once-per-window limits and for the issue
// that keeps its history (issue.repeat).
func (h heal) key() string {
	switch h.Kind {
	case healHostRestart:
		return string(h.Kind)
	case healNodeReset:
		return fmt.Sprintf("%s:%s", h.Kind, h.Name)
	default:
		return fmt.Sprintf("%s:%d", h.Kind, h.VMID)
	}
}

func (h heal) describe() string {
	switch h.Kind {
	case healHostRestart:
		return "ForceRestart the host: " + h.Why
	case healVMStart:
		return fmt.Sprintf("start VM %d %s: %s", h.VMID, h.Name, h.Why)
	case healVMReset:
		return fmt.Sprintf("reset VM %d %s: %s", h.VMID, h.Name, h.Why)
	default:
		return fmt.Sprintf("reset VM %d to heal node %s: %s", h.VMID, h.Name, h.Why)
	}
}

type bootDecision struct {
	Window     *bootWindow // the window this run decided in, also when it closed
	Heals      []heal      // due, in watchdog.order; a run takes the first
	NeedsHuman string      // a "needs a human" this run reported; it gets an issue
	AppCheck   bool        // issue.apps is due
}

func secs(d time.Duration) int64 { return int64(d / time.Second) }

func decideBoot(st *bootState, o bootObs) bootDecision {
	var d bootDecision
	now := o.Now.Unix()
	prev := st.LastPower
	st.LastPower = o.Power

	if o.Power != "On" {
		if w := st.Window; w != nil && !(w.ForceRestartAt > 0 && now-w.ForceRestartAt < secs(offRestartGrace)) {
			st.note(now, "power Off: the boot window closes")
			st.Window = nil
		}
		if prev == "On" {
			if r := st.Report; r == nil || r.HadWindow || r.Drill {
				st.startReport(now, false)
			}
			st.note(now, "power Off")
		}
		return d
	}

	if st.Window == nil {
		// watchdog.window: the three ways a boot shows. A first run (no
		// stored ID) only stores the ID.
		switch {
		case prev == "Off":
			st.openWindow(now, "power On", false, false)
			st.note(now, "power On: boot window open")
		case o.BootID != "" && st.BootID != "" && o.BootID != st.BootID:
			st.openWindow(now, "new boot ID", false, false)
			st.note(now, "the host rebooted (new boot ID): boot window open")
		case o.BootID == "" && !o.PVEUp:
			st.openWindow(now, "Proxmox and ssh silent", false, false)
			st.note(now, "Proxmox (:8006) and the host's ssh are silent with power On: boot window open")
		}
	}

	if o.BootID != "" {
		if w := st.Window; w != nil {
			switch {
			case o.BootID != w.BootID && w.ForceRestartAt > 0 && !w.RestartBootSeen:
				// watchdog.window-own-restart: the first boot after the
				// watchdog's ForceRestart is this window's.
				w.RestartBootSeen = true
				w.BootID = o.BootID
				st.note(now, "the host booted again after the ForceRestart")
			case w.BootID == "":
				w.BootID = o.BootID
			case o.BootID != w.BootID:
				st.note(now, "another boot (new boot ID): this window closes")
				st.Window = nil
				st.openWindow(now, "new boot ID", false, false)
				st.Window.BootID = o.BootID
				st.note(now, "the host rebooted (new boot ID): boot window open")
			}
		}
		st.BootID = o.BootID
	}

	if st.Window != nil {
		st.windowStep(o, &d)
	}
	st.reportStep(o, &d)
	return d
}

func (st *bootState) windowStep(o bootObs, d *bootDecision) {
	w := st.Window
	d.Window = w
	now := o.Now.Unix()
	if o.PVEUp && w.ProxmoxUpAt == 0 {
		w.ProxmoxUpAt = now
		st.note(now, "Proxmox up (:8006 answers)")
	}
	vmProblems := vmHealth(o)
	nodeProblems := nodeHealth(o)
	if len(vmProblems) == 0 && !w.VMsUp {
		w.VMsUp = true
		st.note(now, fmt.Sprintf("VMs up: all %d boot VMs run", len(o.VMs)))
	}
	if len(nodeProblems) == 0 && !w.NodesReady {
		w.NodesReady = true
		st.note(now, "nodes Ready")
	}

	age := now - w.OpenedAt
	if o.PVEUp && len(vmProblems) == 0 && len(nodeProblems) == 0 {
		st.note(now, fmt.Sprintf("healthy %s after the window opened: the boot window closes", fmtDur(age)))
		st.Window = nil
		return
	}
	if age >= secs(windowMax) {
		// watchdog.window-close-unhealthy
		var problems []string
		if !o.PVEUp {
			problems = append(problems, "Proxmox (:8006) silent")
		}
		problems = append(append(problems, vmProblems...), nodeProblems...)
		if w.NeedsHuman {
			st.note(now, "2 h: the boot window closes, still not healthy: "+strings.Join(problems, "; "))
		} else {
			d.NeedsHuman = "needs a human: the boot window closed after 2 h and these are not healthy: " + strings.Join(problems, "; ")
			st.note(now, d.NeedsHuman)
		}
		st.Window = nil
		return
	}
	if w.NeedsHuman {
		return
	}

	if w.ProxmoxUpAt == 0 {
		if w.ForceRestartAt > 0 {
			if now-w.ForceRestartAt >= secs(restartWait) {
				w.NeedsHuman = true
				d.NeedsHuman = "needs a human: Proxmox (:8006) is still silent 15 min after the ForceRestart; the watchdog acts on nothing more in this window"
				st.note(now, d.NeedsHuman)
			}
			return
		}
		if age >= secs(hostHealWait) {
			if !o.UPSGate {
				if !w.UPSWaitPosted {
					w.UPSWaitPosted = true
					st.note(now, "the host heal waits for the UPS: "+o.UPSWhy)
				}
				return
			}
			d.Heals = []heal{{Kind: healHostRestart, Why: fmt.Sprintf("Proxmox (:8006) silent %s after the window opened", fmtDur(age))}}
		}
		return
	}
	if !o.VMsKnown {
		return
	}

	vms := bootOrder(o.VMs)
	if now-w.ProxmoxUpAt >= secs(vmStartWait) {
		for _, vm := range vms {
			h := heal{Kind: healVMStart, VMID: vm.ID, Name: vm.Name, Why: fmt.Sprintf("stopped %s after Proxmox came up", fmtDur(now-w.ProxmoxUpAt))}
			if vm.Status == "stopped" && w.Healed[h.key()] == 0 {
				d.Heals = append(d.Heals, h)
			}
		}
	}
	for _, vm := range vms {
		if vm.Status != "running" || w.runFor(vm, now) < secs(vmHungWait) {
			continue
		}
		h := heal{Kind: healVMReset, VMID: vm.ID, Name: vm.Name, Why: hungWhy(vm)}
		if h.Why != "" && w.Healed[h.key()] == 0 {
			d.Heals = append(d.Heals, h)
		}
	}
	for _, vm := range vms {
		ready, isNode := o.Nodes[vm.Name]
		if !isNode || ready || vm.Status != "running" || w.runFor(vm, now) < secs(nodeResetWait) {
			continue
		}
		h := heal{Kind: healNodeReset, VMID: vm.ID, Name: vm.Name, Why: fmt.Sprintf("NotReady %s after its VM started", fmtDur(w.runFor(vm, now)))}
		if w.Healed[h.key()] == 0 {
			d.Heals = append(d.Heals, h)
		}
	}
}

// runFor is how long a VM has run since it started or since the watchdog last
// started or reset it, whichever is later.
func (w *bootWindow) runFor(vm vmObs, now int64) int64 {
	run := vm.Uptime
	for _, k := range []string{
		heal{Kind: healVMStart, VMID: vm.ID}.key(),
		heal{Kind: healVMReset, VMID: vm.ID}.key(),
		heal{Kind: healNodeReset, Name: vm.Name}.key(),
	} {
		if t := w.Healed[k]; t > 0 && now-t < run {
			run = now - t
		}
	}
	return run
}

// hungWhy says why a running VM counts as hung, or "" (watchdog.vm-hung).
func hungWhy(vm vmObs) string {
	switch {
	case vm.QMP == "paused" || vm.QMP == "prelaunch":
		return "QEMU reports it " + vm.QMP
	case vm.Agent && !vm.AgentOK:
		return "its guest agent does not answer"
	case vm.ID == vmOPNsense && !vm.ServiceOK:
		return "10.0.20.1 does not answer DNS on port 53"
	case vm.ID == vmHomeAssistant && !vm.ServiceOK:
		return "it does not answer HTTP on port 8123"
	}
	return ""
}

func vmHealth(o bootObs) []string {
	if !o.VMsKnown {
		return []string{"boot VMs unknown (the host's ssh wrapper does not answer)"}
	}
	var problems []string
	for _, vm := range bootOrder(o.VMs) {
		switch {
		case vm.Status != "running":
			problems = append(problems, fmt.Sprintf("VM %d %s %s", vm.ID, vm.Name, vm.Status))
		case hungWhy(vm) != "":
			problems = append(problems, fmt.Sprintf("VM %d %s: %s", vm.ID, vm.Name, hungWhy(vm)))
		}
	}
	return problems
}

// nodeHealth covers the nodes that have a boot VM; the window waits for no
// other node (the Dell Precision, for one).
func nodeHealth(o bootObs) []string {
	if !o.VMsKnown || o.Nodes == nil {
		return []string{"nodes unknown (the API server or the host's ssh wrapper does not answer)"}
	}
	var problems []string
	for _, vm := range bootOrder(o.VMs) {
		if ready, isNode := o.Nodes[vm.Name]; isNode && !ready {
			problems = append(problems, fmt.Sprintf("node %s NotReady", vm.Name))
		}
	}
	return problems
}

// bootOrder sorts VMs as Proxmox starts them: by startup order, VMs without
// one last, then by ID.
func bootOrder(vms []vmObs) []vmObs {
	out := append([]vmObs(nil), vms...)
	rank := func(v vmObs) int {
		if v.Order == 0 {
			return 1 << 30
		}
		return v.Order
	}
	sort.SliceStable(out, func(i, j int) bool {
		if rank(out[i]) != rank(out[j]) {
			return rank(out[i]) < rank(out[j])
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// reportStep posts "apps released" once and says when the app check is due
// (report.apps-released-once, issue.apps). Drill reports skip both.
func (st *bootState) reportStep(o bootObs, d *bootDecision) {
	r := st.Report
	now := o.Now.Unix()
	if r == nil || r.Drill || !r.HadWindow || r.AppCheckDone {
		return
	}
	if now-r.StartedAt > secs(reportMaxAge) {
		r.AppCheckDone = true
		return
	}
	if r.AppsReleasedAt == 0 {
		if o.Power == "On" && len(nodeHealth(o)) == 0 && o.HeldKnown && len(o.Held) == 0 {
			r.AppsReleasedAt = now
			st.note(now, "apps released: every node Ready and no namespace held")
		}
		return
	}
	if now-r.AppsReleasedAt >= secs(appCheckWait) {
		d.AppCheck = true
	}
}

// reportWaiting is true while the report still watches for "apps released"
// or the app check, so the run reads nodes and namespaces.
func (st *bootState) reportWaiting() bool {
	r := st.Report
	return r != nil && !r.Drill && r.HadWindow && !r.AppCheckDone
}

func (st *bootState) startReport(now int64, drill bool) *bootReport {
	kind := "boot"
	if drill {
		kind = "drill"
	}
	st.Report = &bootReport{ID: fmt.Sprintf("%s-%d", kind, now), StartedAt: now, Drill: drill}
	if st.Threads == nil {
		st.Threads = map[string]slackThread{}
	}
	// Forget threads nothing will post to again.
	for id := range st.Threads {
		pending := false
		for _, p := range st.Outbox {
			pending = pending || p.Report == id
		}
		if !pending {
			delete(st.Threads, id)
		}
	}
	return st.Report
}

func (st *bootState) openWindow(now int64, reason string, drill, dryRun bool) *bootWindow {
	if r := st.Report; r == nil || r.HadWindow || r.Drill != drill {
		st.startReport(now, drill)
	}
	st.Report.HadWindow = true
	st.Window = &bootWindow{OpenedAt: now, Reason: reason, Drill: drill, DryRun: dryRun,
		Healed: map[string]int64{}, Would: map[string]bool{}}
	return st.Window
}

// note records a milestone in the report's timeline and queues it for Slack
// (report.milestones, report.kept-until-posted).
func (st *bootState) note(now int64, text string) {
	r := st.Report
	if r == nil {
		r = st.startReport(now, false)
	}
	r.Timeline = append(r.Timeline, timelineEntry{At: now, Text: text})
	if len(r.Timeline) > timelineMax {
		r.Timeline = r.Timeline[len(r.Timeline)-timelineMax:]
	}
	st.Outbox = append(st.Outbox, slackPost{Report: r.ID, At: now, Text: text})
}

func fmtDur(s int64) string {
	d := time.Duration(s) * time.Second
	if d < time.Hour {
		return fmt.Sprintf("%d min", int(d.Minutes()))
	}
	return fmt.Sprintf("%dh%02dm", int(d.Hours()), int(d.Minutes())%60)
}
