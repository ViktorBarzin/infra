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
	agentFirstWait  = time.Hour        // watchdog.vm-hung: an agent not yet heard from in the window
	agentSilentWait = 30 * time.Minute // watchdog.vm-hung: an agent silent since it last answered
	idracJobMax     = 45 * time.Minute // watchdog.idrac-job: the longest a running job holds the host heal
	hostRetries     = 3                // watchdog.host-heal: ForceRestarts the iDRAC may refuse in a window
	offRestartGrace = 10 * time.Minute // a ForceRestart may read as Off for a moment
	reportMaxAge    = 24 * time.Hour   // stop waiting for "apps released"
	timelineMax     = 100
	// runSlack lets a wait end up to a minute early: each run reads the clock
	// a few seconds later or earlier in its 5 min slot, and a wait that misses
	// by seconds would slip a whole run (outcome.hung-boot-healed-20min).
	runSlack = time.Minute
	// notBootSlack: a window whose host has been up this much longer than the
	// window itself was not opened by a boot (watchdog.not-a-boot).
	notBootSlack = 30 * time.Minute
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
	// SilentHeld: a window closed with the host still silent. No new "silent"
	// window opens until the host answers or the power goes Off, so a host
	// that stays hung gets one ForceRestart, not one every 2 h
	// (watchdog.heals-once-per-hang).
	SilentHeld bool `json:"silent_held,omitempty"`
	// GuestsHeld: a window closed while :8006 and ssh were silent and the
	// host's VMs answered. No new "silent" window opens while that lasts;
	// the guests are still probed every run, and the hold ends when they go
	// quiet, the host answers or the power goes Off (watchdog.guests-answer).
	GuestsHeld bool `json:"guests_held,omitempty"`
	// NoRebootHeld: a window closed with the host silent and no sign that it
	// rebooted, which is a network cut or a frozen host, not a boot. No new
	// "silent" window opens until the host answers, powers Off, or shows a
	// reboot (watchdog.not-a-network-cut).
	NoRebootHeld bool `json:"no_reboot_held,omitempty"`
	// LCMark: the iDRAC lifecycle log's newest entry while the host last
	// answered. A host reset logged after it means the host rebooted since.
	LCMark       int64  `json:"lc_mark,omitempty"`
	LCMarkAt     int64  `json:"lc_mark_at,omitempty"`
	LCMarkBootID string `json:"lc_mark_boot_id,omitempty"` // the boot the mark was taken in
	// LCChecked: the newest entry already read with no reset in it, so a
	// long hold reads only the entries since.
	LCChecked int64 `json:"lc_checked,omitempty"`
	// JobSeen: when each running iDRAC job was first seen, so a job stuck in
	// Running holds the host heal 45 min in all, not 45 min a window.
	JobSeen map[string]int64 `json:"job_seen,omitempty"`
}

type bootWindow struct {
	OpenedAt        int64  `json:"opened_at"`
	Reason          string `json:"reason"`
	Drill           bool   `json:"drill,omitempty"`
	DryRun          bool   `json:"dry_run,omitempty"`
	BootID          string `json:"boot_id,omitempty"` // the boot this window watches, once read
	ProxmoxUpAt     int64  `json:"proxmox_up_at,omitempty"`
	ForceRestartAt  int64  `json:"force_restart_at,omitempty"`
	RestartBootSeen bool   `json:"restart_boot_seen,omitempty"`
	NeedsHuman      bool   `json:"needs_human,omitempty"`
	VMsUp           bool   `json:"vms_up,omitempty"`
	NodesReady      bool   `json:"nodes_ready,omitempty"`
	UPSWaitPosted   bool   `json:"ups_wait_posted,omitempty"`
	// SilentSince: the first run of the current stretch in which :8006 and
	// the ssh wrapper were both silent after the host had answered in this
	// window (watchdog.host-heal); 0 while either answers.
	SilentSince int64 `json:"silent_since,omitempty"`
	// GuestsAnswered: the host heal found the host running its VMs and
	// reported it instead (watchdog.guests-answer).
	GuestsAnswered bool `json:"guests_answered,omitempty"`
	// HostBootAt: when the newest boot the wrapper reported in this window
	// started (now less its uptime), so a slow boot is not counted as hung
	// from the old boot's shutdown.
	HostBootAt       int64            `json:"host_boot_at,omitempty"`
	GuestsQuietAt    int64            `json:"guests_quiet_at,omitempty"`    // when the VMs went quiet after guests-answer
	NoReboot         bool             `json:"no_reboot,omitempty"`          // the host heal found no sign of a reboot
	NoRebootReported bool             `json:"no_reboot_reported,omitempty"` // and said so, once a window
	RebootSeenAt     int64            `json:"reboot_seen_at,omitempty"`     // when a reboot showed after that report
	HostTries        int              `json:"host_tries,omitempty"`         // ForceRestarts the iDRAC refused
	AgentOKAt        map[string]int64 `json:"agent_ok_at,omitempty"`        // VM ID -> its agent's last answer in this window
	Healed           map[string]int64 `json:"healed,omitempty"`             // heal key -> when it was taken
	Would            map[string]bool  `json:"would,omitempty"`              // heal keys reported as "would"
	Suspect          map[string]int64 `json:"suspect,omitempty"`            // VM reset key -> the run it first looked hung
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
	Now    time.Time
	Power  string // iDRAC: "On" or "Off"
	PVEUp  bool   // :8006 answered
	BootID string // "" when the wrapper did not answer
	Uptime int64  // the host's uptime in seconds; 0 when unknown
	// GuestsAnswer: OPNsense's DNS or Home Assistant's HTTP answered while
	// :8006 was silent, so the host is running its VMs (watchdog.guests-answer).
	GuestsAnswer bool
	// IDRACJob: an iDRAC job running now, such as a firmware flash, read
	// while :8006 was silent in a window (watchdog.idrac-job).
	IDRACJob string
	// LCNewest: the lifecycle log's newest entry, read while the host
	// answered; 0 when not read this run.
	LCNewest int64
	// Reboot signs while :8006 and ssh are silent (watchdog.not-a-network-cut):
	// ResetLogged names a host reset the iDRAC logged after LCMark;
	// ResetsKnown is false when the log could not be read; KernelRefused is
	// true when the host's kernel refuses TCP on :22: its network is up and
	// sshd is not, as in emergency mode. A connect that is accepted is no
	// sign: sshd runs, and only the path to it may be broken.
	ResetLogged   string
	ResetsKnown   bool
	KernelRefused bool
	LCCheckedTo   int64 // the newest entry read with no reset in it
	LCRenumbered  bool  // the log's entry numbers went back: forget the mark
	JobsRead      bool  // the job list was read this run
	VMsKnown      bool
	VMs           []vmObs
	Nodes         map[string]bool // node name -> Ready; nil when the API server did not answer
	HeldKnown     bool
	Held          []string // namespaces carrying downscaler/force-downtime
	UPSGate       bool     // the power logic's power-on gate passes
	UPSWhy        string   // why it does not
}

type vmObs struct {
	ID      int
	Name    string
	Order   int // Proxmox startup order; 0 = none
	Agent   bool
	Status  string // qm status: running, stopped
	QMP     string // qmpstatus: running, paused, prelaunch
	Uptime  int64  // seconds
	AgentOK bool   // guest agent answered; meaningful when AgentKnown
	// AgentKnown: the wrapper itself said ok or silent. An ssh error or a
	// timeout leaves it false, and an unknown agent is never counted as hung.
	AgentKnown bool
	ServiceOK  bool // DNS for OPNsense, HTTP for Home Assistant; true for the rest
}

// agentJudged says whether the VM's guest agent decides if it is hung
// (watchdog.service-vm-ignores-agent). OPNsense and Home Assistant are judged by their service
// even with the agent on: a working firewall is not reset for a dead agent,
// and a silent one is reset after the service's 15 min, not the agent's 1 h.
func (vm vmObs) agentJudged() bool {
	return vm.Agent && vm.ID != vmOPNsense && vm.ID != vmHomeAssistant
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
	if w := st.Window; w != nil && !o.VMsKnown {
		// watchdog.vm-hung-twice: a run that cannot see the VMs breaks the row.
		clear(w.Suspect)
	}

	if o.Power != "On" {
		st.SilentHeld, st.GuestsHeld, st.NoRebootHeld = false, false, false
		if w := st.Window; w != nil && w.ForceRestartAt > 0 && now-w.ForceRestartAt < secs(offRestartGrace) {
			// The watchdog's own ForceRestart reads as Off for a moment: the
			// window and its report go on.
			return d
		}
		if st.Window != nil {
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

	if o.BootID != "" || o.PVEUp {
		st.SilentHeld, st.GuestsHeld, st.NoRebootHeld = false, false, false
	}
	if (o.BootID != "" || o.PVEUp) && o.LCNewest > 0 {
		st.LCMark, st.LCMarkAt = o.LCNewest, now
		if o.BootID != "" {
			st.LCMarkBootID = o.BootID
		}
	}
	if o.LCCheckedTo > 0 {
		st.LCChecked = o.LCCheckedTo
	}
	if o.LCRenumbered {
		st.LCMark, st.LCChecked, st.LCMarkBootID = 0, 0, ""
	}
	if st.NoRebootHeld && rebootSign(o) {
		st.NoRebootHeld = false // it rebooted, or its kernel answers: watch it as a boot
	}
	if st.GuestsHeld && !o.GuestsAnswer {
		st.GuestsHeld = false // the VMs went quiet: the host may have hung since
	}
	st.trackJob(o)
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
		case o.BootID == "" && !o.PVEUp && !st.SilentHeld && !st.GuestsHeld && !st.NoRebootHeld:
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

	// watchdog.drill-gives-way: a drill window that had the host answering
	// and now sees :8006 and ssh silent may be watching a real hang, which a
	// drill window would never heal.
	if w := st.Window; w != nil && w.Drill && w.BootID != "" && o.BootID == "" && !o.PVEUp {
		st.note(now, "the host went silent during a drill: the drill window closes")
		st.Window = nil
		st.openWindow(now, "Proxmox and ssh silent", false, false)
		st.note(now, "Proxmox (:8006) and the host's ssh are silent with power On: boot window open")
	}

	// watchdog.not-a-boot: a window whose host has been up far longer than
	// the window opened on a network blip, a stale state file or a stale
	// power reading, not on a boot. It acts on nothing.
	if w := st.Window; w != nil && !w.Drill && o.Uptime > 0 && o.Uptime > now-w.OpenedAt+secs(notBootSlack) {
		st.note(now, fmt.Sprintf("not a boot: the host has been up %s, longer than this window; the window closes and the watchdog acts on nothing", fmtDur(o.Uptime)))
		st.Window = nil
		if r := st.Report; r != nil {
			r.AppCheckDone = true
		}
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
	if w.Suspect == nil { // a window saved before the field existed
		w.Suspect = map[string]int64{}
	}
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
		if w.NeedsHuman || w.NoRebootReported {
			st.note(now, "2 h: the boot window closes, still not healthy: "+strings.Join(problems, "; "))
		} else {
			d.NeedsHuman = "needs a human: the boot window closed after 2 h and these are not healthy: " + strings.Join(problems, "; ")
			st.note(now, d.NeedsHuman)
		}
		st.Window = nil
		// watchdog.heals-once-per-hang: only a window that sent its
		// ForceRestart holds. One whose heal the UPS gate, a pause, a running
		// job or guests answering held back leaves the next window free to
		// try, and a drill window leaves the hold as it was.
		if !w.Drill {
			st.SilentHeld = o.BootID == "" && !o.PVEUp && w.ForceRestartAt > 0
			st.GuestsHeld = o.BootID == "" && !o.PVEUp && w.GuestsAnswered && o.GuestsAnswer
			st.NoRebootHeld = o.BootID == "" && !o.PVEUp && w.NoReboot
		}
		return
	}
	if w.NeedsHuman {
		return
	}

	if o.Uptime > 0 {
		if b := now - o.Uptime; b > w.HostBootAt {
			w.HostBootAt = b
		}
	}

	// watchdog.host-heal: :8006 has not answered since the window opened or
	// the newest boot started, or :8006 and ssh both went silent after the
	// host had answered.
	silent := o.BootID == "" && !o.PVEUp
	if silent {
		if w.SilentSince == 0 {
			w.SilentSince = now
		}
	} else {
		w.SilentSince = 0
	}
	switch {
	case w.GuestsAnswered && silent && !guestsRun(o):
		// The VMs went quiet too: the host may have hung for real since.
		w.GuestsAnswered = false
		w.GuestsQuietAt = now
		st.note(now, "the host's VMs stopped answering too: the host heal applies again 15 min from now")
	case w.GuestsQuietAt > 0 && guestsRun(o):
		// They answer again before the heal: back to guests-answer, quietly.
		w.GuestsAnswered = true
		w.GuestsQuietAt = 0
	}
	downSince := w.SilentSince
	if w.ProxmoxUpAt == 0 {
		downSince = max(w.OpenedAt, w.HostBootAt)
	}
	switch {
	case w.NoReboot && !silent:
		// ssh or :8006 answer again: what follows is decided on what they say.
		w.NoReboot = false
	case w.NoReboot && rebootSign(o):
		// A sign of a reboot after the report: count 15 min from now.
		w.NoReboot = false
		w.RebootSeenAt = now
		st.note(now, "the host shows a reboot now ("+rebootWhy(o)+"): the host heal applies 15 min from now")
	}
	if downSince > 0 {
		downSince = max(downSince, w.GuestsQuietAt, w.RebootSeenAt)
	}
	if downSince > 0 && !w.GuestsAnswered && !w.NoReboot {
		if w.ForceRestartAt > 0 {
			// After the ForceRestart, count from it, or from a new silence
			// or a new boot that came after it.
			if waited(now, max(w.ForceRestartAt, downSince), restartWait) {
				w.NeedsHuman = true
				d.NeedsHuman = "needs a human: Proxmox (:8006) is still silent 15 min after the ForceRestart; the watchdog acts on nothing more in this window"
				if w.ProxmoxUpAt > 0 && w.SilentSince > w.ForceRestartAt {
					d.NeedsHuman = "needs a human: the host came back after the ForceRestart, then :8006 and ssh went silent again for 15 min; the watchdog acts on nothing more in this window"
				}
				st.note(now, d.NeedsHuman)
			}
			return
		}
		if !waited(now, downSince, hostHealWait) {
			return
		}
		if guestsRun(o) && !w.Drill {
			// watchdog.guests-answer: the host runs its VMs, so it is not
			// a hung boot, whatever :8006 and ssh say (pmxcfs down, for one:
			// root's authorized_keys lives on it). The VM and node heals go
			// on below. A drill skips this: it never power-cycles the host.
			w.GuestsAnswered = true
			d.NeedsHuman = "needs a human: Proxmox (:8006) is silent but its VMs run (OPNsense or Home Assistant answer, or the wrapper lists a running VM); the watchdog does not power-cycle the host"
			st.note(now, d.NeedsHuman)
		} else if silent && !rebootProven(w) && !w.Drill && !rebootSign(o) {
			// watchdog.not-a-network-cut: :8006 and ssh are silent, the iDRAC
			// logged no reset since the host last answered, and its kernel
			// does not refuse TCP. That is a network cut or a frozen host,
			// not a boot, and a ForceRestart would not fix a cut. A log that
			// cannot be read is not "no reset": the heal waits for it.
			if !o.ResetsKnown {
				if !w.Would["lc-unknown"] {
					w.Would["lc-unknown"] = true
					st.note(now, "the host heal waits: the iDRAC lifecycle log cannot be read, so whether the host rebooted is not known yet")
				}
				return
			}
			w.NoReboot = true
			if !w.NoRebootReported {
				w.NoRebootReported = true
				d.NeedsHuman = "needs a human: :8006 and ssh have been silent 15 min, but the iDRAC logged no reset since the host last answered and the host's kernel does not refuse TCP on :22: a network cut or a frozen host, not a boot; the watchdog does not power-cycle it"
				st.note(now, d.NeedsHuman)
			}
		} else {
			if o.IDRACJob != "" {
				// watchdog.idrac-job: a ForceRestart could cut a firmware
				// flash short; wait for the job, but not for a stuck one.
				seen := st.JobSeen[jobID(o.IDRACJob)]
				if now-seen < secs(idracJobMax) {
					if !w.Would["idrac-job:"+o.IDRACJob] {
						w.Would["idrac-job:"+o.IDRACJob] = true
						st.note(now, "the host heal waits for an iDRAC job that is running: "+o.IDRACJob)
					}
					return
				}
				if !w.Would["idrac-job-over"] {
					w.Would["idrac-job-over"] = true
					st.note(now, fmt.Sprintf("the iDRAC job has been running %s: the heal goes on", fmtDur(now-seen)))
				}
			}
			if w.Drill && !w.DryRun {
				// watchdog.drill: no drill power-cycles the host.
				if !w.Would["drill-no-host-restart"] {
					w.Would["drill-no-host-restart"] = true
					st.note(now, "a drill never power-cycles the host: the host heal is skipped (only -dryRun reports it)")
				}
				return
			}
			if !o.UPSGate {
				if !w.UPSWaitPosted {
					w.UPSWaitPosted = true
					st.note(now, "the host heal waits for the UPS: "+o.UPSWhy)
				}
				return
			}
			why := fmt.Sprintf("Proxmox (:8006) silent for %s", fmtDur(now-downSince))
			if w.ProxmoxUpAt > 0 {
				why = fmt.Sprintf("Proxmox (:8006) and the host's ssh silent for %s after they had answered", fmtDur(now-downSince))
			}
			d.Heals = []heal{{Kind: healHostRestart, Why: why}}
			return
		}
	}
	if !o.VMsKnown {
		return
	}

	vms := bootOrder(o.VMs)
	if w.ProxmoxUpAt > 0 && waited(now, w.ProxmoxUpAt, vmStartWait) {
		for _, vm := range vms {
			h := heal{Kind: healVMStart, VMID: vm.ID, Name: vm.Name, Why: fmt.Sprintf("stopped %s after Proxmox came up", fmtDur(now-w.ProxmoxUpAt))}
			if vm.Status == "stopped" && w.Healed[h.key()] == 0 {
				d.Heals = append(d.Heals, h)
			}
		}
	}
	if w.AgentOKAt == nil {
		w.AgentOKAt = map[string]int64{}
	}
	for _, vm := range vms {
		if vm.AgentOK {
			w.AgentOKAt[fmt.Sprint(vm.ID)] = now
		}
		h := heal{Kind: healVMReset, VMID: vm.ID, Name: vm.Name, Why: hungWhy(vm)}
		switch {
		case vm.Status != "running":
			delete(w.Suspect, h.key())
			continue
		case h.Why == "":
			// Healthy or unknown: either way not hung on two runs in a row.
			delete(w.Suspect, h.key())
			continue
		case w.Suspect[h.key()] == 0:
			// watchdog.vm-hung-twice: one run that sees a VM hung only marks
			// it; the next run in a row that sees it hung may reset it.
			w.Suspect[h.key()] = now
			continue
		}
		if !w.hungLongEnough(vm, now, now-w.Suspect[h.key()]) {
			continue
		}
		if w.Healed[h.key()] == 0 {
			d.Heals = append(d.Heals, h)
		}
	}
	if clusterFault(o, vms) {
		// watchdog.node-reset-cluster-fault: most nodes NotReady is a CNI or
		// control-plane fault, which no VM reset heals.
		if !w.Would["node-reset-cluster-fault"] && w.ProxmoxUpAt > 0 && now-w.ProxmoxUpAt >= secs(nodeResetWait-runSlack) {
			w.Would["node-reset-cluster-fault"] = true
			st.note(now, "most nodes are NotReady: a cluster fault, not a VM one, so no node VM is reset")
		}
		return
	}
	for _, vm := range vms {
		ready, isNode := o.Nodes[vm.Name]
		h := heal{Kind: healNodeReset, VMID: vm.ID, Name: vm.Name, Why: fmt.Sprintf("NotReady %s after its VM started", fmtDur(w.runFor(vm, now)))}
		switch {
		case !isNode || ready || vm.Status != "running":
			delete(w.Suspect, h.key())
			continue
		case w.Suspect[h.key()] == 0:
			// watchdog.vm-hung-twice, for nodes: NotReady on two runs in a row.
			w.Suspect[h.key()] = now
			continue
		}
		if w.runFor(vm, now) < secs(nodeResetWait-runSlack) {
			continue
		}
		if w.Healed[h.key()] == 0 {
			d.Heals = append(d.Heals, h)
		}
	}
}

// hungLongEnough says whether a VM that looked hung on two runs in a row has
// been hung long enough to reset (watchdog.vm-hung). streak is how long it
// has looked hung without a break.
func (w *bootWindow) hungLongEnough(vm vmObs, now, streak int64) bool {
	run := w.runFor(vm, now)
	switch {
	case vm.QMP == "paused" || vm.QMP == "prelaunch":
		return run >= secs(vmHungWait-runSlack)
	case vm.agentJudged() && vm.AgentKnown && !vm.AgentOK:
		last := w.AgentOKAt[fmt.Sprint(vm.ID)]
		if last == 0 {
			// Not heard from in this window: maybe a slow guest boot, such
			// as Windows installing updates before its services start.
			return run >= secs(agentFirstWait-runSlack)
		}
		// Silent since it last answered, or since its VM was last started
		// or reset; a guest that restarts itself for updates keeps its
		// QEMU uptime, so the silence is what counts.
		return min(now-last, run) >= secs(agentSilentWait-runSlack)
	default:
		// OPNsense's DNS or Home Assistant's HTTP, silent without a break.
		return run >= secs(vmHungWait-runSlack) && streak >= secs(vmHungWait-runSlack)
	}
}

// trackJob keeps when each running iDRAC job was first seen, and forgets
// them once none runs (watchdog.idrac-job).
func (st *bootState) trackJob(o bootObs) {
	if o.IDRACJob == "" {
		if o.JobsRead {
			st.JobSeen = nil
		}
		return
	}
	id := jobID(o.IDRACJob)
	if st.JobSeen == nil {
		st.JobSeen = map[string]int64{}
	}
	if _, ok := st.JobSeen[id]; !ok {
		st.JobSeen[id] = o.Now.Unix()
	}
}

// jobID is the job's ID, the first word of how runningJob names it.
func jobID(job string) string {
	id, _, _ := strings.Cut(job, " ")
	return id
}

// rebootSign is true when the host shows it rebooted or is up without
// sshd: a reset the iDRAC logged after the host last answered, or its
// kernel refusing TCP on :22.
func rebootSign(o bootObs) bool { return o.ResetLogged != "" || o.KernelRefused }

func rebootWhy(o bootObs) string {
	if o.ResetLogged != "" {
		return "the iDRAC logged " + o.ResetLogged
	}
	return "its kernel refuses TCP on :22"
}

// rebootProven: the window itself shows the host rebooted (power Off then
// On, or a new boot ID) and :8006 has not answered since, so silence in it
// needs no further sign.
func rebootProven(w *bootWindow) bool {
	return (w.Reason == "power On" || w.Reason == "new boot ID") && w.ProxmoxUpAt == 0
}

// guestsRun is true when the host shows it runs its VMs: OPNsense or Home
// Assistant answered, or the wrapper listed a running boot VM.
func guestsRun(o bootObs) bool {
	if o.GuestsAnswer {
		return true
	}
	for _, vm := range o.VMs {
		if o.VMsKnown && vm.Status == "running" {
			return true
		}
	}
	return false
}

// waited is true once wait has passed since t, less runSlack.
func waited(now, t int64, wait time.Duration) bool { return now-t >= secs(wait-runSlack) }

// clusterFault is true when more than half the nodes that have a boot VM are
// NotReady.
func clusterFault(o bootObs, vms []vmObs) bool {
	nodes, notReady := 0, 0
	for _, vm := range vms {
		if ready, isNode := o.Nodes[vm.Name]; isNode {
			nodes++
			if !ready {
				notReady++
			}
		}
	}
	return notReady*2 > nodes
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
	case vm.agentJudged() && vm.AgentKnown && !vm.AgentOK:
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
		case vm.agentJudged() && !vm.AgentKnown && vm.QMP == "running":
			problems = append(problems, fmt.Sprintf("VM %d %s: its guest agent could not be asked", vm.ID, vm.Name))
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
		Healed: map[string]int64{}, Would: map[string]bool{}, Suspect: map[string]int64{}}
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
