package main

// The slot table (specs/010-build-gate/plan.md, "Daemon"; data-model.md,
// "State transitions"). Gate owns holders and waiters and runs in the
// daemon's one event loop; everything it does to processes and maps goes
// through Kernel, so the rules here run against a fake in the tests.

import (
	"fmt"
	"slices"
	"strings"
	"syscall"
	"time"
)

// Config holds the tunables; spec.md "Assumptions" names them starting
// values to tune from measurements.
type Config struct {
	Slots       int           // slots.box-limit
	UserCap     int           // slots.user-limit
	PSILimit    float64       // slots.pressure-admit-floor, IO full avg10 percent
	MaxWait     time.Duration // wait.agent-timeout
	KillAfter   time.Duration // SIGKILL after the timeout's SIGTERM if still alive
	Reserve     time.Duration // would-wait's soft reservation
	CPUs        int           // online CPUs
	CPUsPerSlot int           // slots.worker-caps
	// OffloadUsers are the OS users who may use the Precision, the Linked
	// environment of ADR-0071. Their wait notice says how to run the work
	// there instead of queueing on the devvm (wait.notice).
	OffloadUsers []string
}

// offloadHint ends the wait notice of an OffloadUsers user.
const offloadHint = " Or run it on the Precision instead: `homelab precision on`, do the work in T3 environment \"Precision\", then `homelab precision off` (docs/architecture/t3-precision.md)."

// DefaultConfig is the spec's starting values for a box with ncpu CPUs.
func DefaultConfig(ncpu int) Config {
	return Config{
		Slots:       3,
		UserCap:     2,
		PSILimit:    40,
		MaxWait:     2 * time.Hour,
		KillAfter:   10 * time.Second,
		Reserve:     10 * time.Second,
		CPUs:        ncpu,
		CPUsPerSlot: 4,
	}
}

// SlotCPUs is the CPU set of a slot: the highest CPUs, away from the low
// ones most services start on (slot 0: 20-23 on 32 CPUs). nil when the box
// has too few CPUs, which leaves affinity alone.
func (c Config) SlotCPUs(slot int) []int {
	firstCPU := c.CPUs - c.CPUsPerSlot*(c.Slots-slot)
	if slot < 0 || firstCPU < 0 {
		return nil
	}
	cpus := make([]int, c.CPUsPerSlot)
	for i := range cpus {
		cpus[i] = firstCPU + i
	}
	return cpus
}

// NoSlot marks a holder without CPUs of its own: one resumed by something
// other than the gate. The pinned holders map stores it as 255.
const NoSlot = -1

// How a holder got its place.
type How string

const (
	HowAdmitted       How = "admitted"
	HowResumedByOther How = "resumed-by-other"
)

// Exec is one ring buffer event: a candidate exec in an agent's tree. It runs
// until the daemon holds it.
type Exec struct {
	PID   int
	Start uint64 // task start_boottime in ns
	UID   uint32
	PGID  int
	Comm  string
	Argv  []string // the first 512 bytes; the daemon reads the rest from /proc
}

// ProcStat is what the gate reads from /proc/<pid>/stat.
type ProcStat struct {
	Comm  string
	State byte
	PPID  int
	PGID  int
}

// HolderRecord is a pinned holders map entry, so a restarted daemon finds
// the slots it had given out.
type HolderRecord struct {
	Start uint64
	UID   uint32
	PGID  int
	Slot  int
}

// HeldEntry and HolderEntry are the pinned maps' contents at start.
type HeldEntry struct {
	PID   int
	Start uint64
}

type HolderEntry struct {
	PID int
	Rec HolderRecord
}

// ErrGone means the process is not the one the event named any more.
var ErrGone = fmt.Errorf("process gone")

// Kernel is the gate's view of BPF maps, pidfds, signals and /proc.
type Kernel interface {
	// Watch opens a pidfd for pid, checks its start time and reports its
	// exit to the event loop. ErrGone when it is not that process.
	Watch(pid int, start uint64) error
	// Exited is true when the watched pidfd of pid is readable.
	Exited(pid int) bool
	Forget(pid int)
	// Hold freezes a waiting command and the processes it started (cgroup
	// freezer, freezer.go); Held is true while it stays frozen; Resume
	// thaws it, and does nothing to a process that was never held.
	Hold(pid int) error
	Held(pid int) bool
	Resume(pid int) error
	Kill(pid int, sig syscall.Signal) error
	SetJob(pid int, job uint32) error
	SetCPUs(pid int, cpus []int) error
	Stat(pid int) (ProcStat, error)
	// PendingFatal is true when a signal whose default action ends the
	// process is pending on it and not ignored. A frozen task takes no
	// signal but SIGKILL (kernel/signal.c wants_signal), so SIGTERM and
	// SIGINT wait there until the task is continued.
	PendingFatal(pid int) bool
	UID(pid int) (uint32, error)
	Cmdline(pid int) ([]string, error)
	DeleteHeld(pid int)
	PutHolder(pid int, h HolderRecord)
	DeleteHolder(pid int)
	// Notify writes line to the process's stderr without blocking the
	// caller, then sends then unless it is 0.
	Notify(pid int, line string, then syscall.Signal)
	PSI() (float64, error)
}

// job is a holder or a waiter.
type job struct {
	pid      int
	start    uint64
	uid      uint32
	user     string
	pgid     int
	argv     []string
	arrived  time.Time
	admitted time.Time
	slot     int
	how      How
	mark     uint32
	ending   time.Time // set when the gate lets a waiter end: timeout or signal
	resumed  bool      // an ending waiter was continued so its signal lands
}

type reservation struct {
	uid     uint32
	expires time.Time
}

// Gate is the slot table.
type Gate struct {
	cfg          Config
	k            Kernel
	users        func(uint32) string
	log          func(string)
	holders      []*job
	waiters      []*job
	reservations []reservation
	psi          float64
	light        uint64 // light results since start; counted, not logged
}

// NewGate makes an empty slot table.
func NewGate(cfg Config, k Kernel, users func(uint32) string, log func(string)) *Gate {
	return &Gate{cfg: cfg, k: k, users: users, log: log}
}

const argvShown = 120

func shortArgv(argv []string) string {
	s := strings.Join(argv, " ")
	if len(s) > argvShown {
		s = s[:argvShown]
	}
	return s
}

func (g *Gate) logEvent(event string, j *job, now time.Time) {
	wait := now.Sub(j.arrived)
	if !j.admitted.IsZero() {
		wait = j.admitted.Sub(j.arrived)
	}
	g.log(fmt.Sprintf("build-gate: event=%s user=%s pid=%d wait_s=%d slot=%d argv=%q",
		event, j.user, j.pid, int(wait.Seconds()), j.slot, shortArgv(j.argv)))
}

func (g *Gate) find(pid int) (*job, bool) {
	for _, j := range g.holders {
		if j.pid == pid {
			return j, true
		}
	}
	for _, j := range g.waiters {
		if j.pid == pid {
			return j, false
		}
	}
	return nil, false
}

func remove(list []*job, j *job) []*job {
	for i, x := range list {
		if x == j {
			return append(list[:i:i], list[i+1:]...)
		}
	}
	return list
}

// Exec handles a candidate: light and nested ones go on, a heavy one takes a
// free slot or is frozen until one frees.
func (g *Gate) Exec(now time.Time, e Exec) {
	if old, _ := g.find(e.PID); old != nil {
		if old.start == e.Start {
			return // already known: a restart replaying the ring buffer
		}
		g.drop(now, old) // the old process is gone and its pid reused
	}
	if err := g.k.Watch(e.PID, e.Start); err != nil {
		g.k.DeleteHeld(e.PID)
		return
	}
	argv := e.Argv
	if full, err := g.k.Cmdline(e.PID); err == nil && len(full) > 0 {
		argv = full
	}
	j := &job{pid: e.PID, start: e.Start, uid: e.UID, user: g.users(e.UID), pgid: e.PGID,
		argv: argv, arrived: now, slot: NoSlot}
	if !Classify(e.Comm, argv).Heavy {
		g.release(j)
		g.light++
		return
	}
	if h := g.parentHolder(j); h != nil {
		g.nest(now, j, h)
		return
	}
	g.waiters = append(g.waiters, j)
	g.pump(now)
	if _, holder := g.find(j.pid); !holder {
		if err := g.k.Hold(j.pid); err != nil {
			// It cannot be held, so it runs; count it like a thaw by someone else.
			g.logEvent("hold-failed", j, now)
			g.resumedByOther(now, j)
			return
		}
		g.logEvent("wait", j, now)
		g.k.Notify(j.pid, g.notice(now, j.uid), 0)
	}
}

// release resumes a process the gate will not track and forgets it.
func (g *Gate) release(j *job) {
	_ = g.k.Resume(j.pid)
	g.k.DeleteHeld(j.pid)
	g.k.Forget(j.pid)
}

// parentHolder finds the holder whose job this candidate belongs to: the
// same process group (one agent tool call) or a holder among its ancestors
// (a child that lost its job mark).
func (g *Gate) parentHolder(j *job) *job {
	for _, h := range g.holders {
		if j.pgid != 0 && h.pgid == j.pgid {
			return h
		}
	}
	pid := j.pid
	for depth := 0; depth < 64; depth++ {
		st, err := g.k.Stat(pid)
		if err != nil || st.PPID <= 1 {
			return nil
		}
		for _, h := range g.holders {
			if h.pid == st.PPID {
				return h
			}
		}
		pid = st.PPID
	}
	return nil
}

// nest runs j in holder h's slot: its job mark and CPUs, no slot of its own.
func (g *Gate) nest(now time.Time, j, h *job) {
	_ = g.k.SetJob(j.pid, h.mark)
	if cpus := g.cfg.SlotCPUs(h.slot); cpus != nil {
		_ = g.k.SetCPUs(j.pid, cpus)
	}
	j.slot = h.slot
	g.release(j)
	g.logEvent("nested", j, now)
}

func (g *Gate) countUser(uid uint32, reserved []reservation) int {
	n := 0
	for _, h := range g.holders {
		if h.uid == uid {
			n++
		}
	}
	for _, r := range reserved {
		if r.uid == uid {
			n++
		}
	}
	return n
}

// next picks the waiter to admit now, or nil. extra counts would-wait
// reservations as holders.
func (g *Gate) next(queue []*job, extra []reservation) *job {
	busy := len(g.holders) + len(extra)
	if busy >= g.cfg.Slots {
		return nil
	}
	if busy > 0 && g.psi >= g.cfg.PSILimit {
		return nil
	}
	for _, w := range queue {
		if !w.ending.IsZero() {
			continue
		}
		if g.countUser(w.uid, extra) >= g.cfg.UserCap && g.otherUserWaits(queue, w.uid) {
			continue
		}
		return w
	}
	return nil
}

func (g *Gate) otherUserWaits(queue []*job, uid uint32) bool {
	for _, w := range queue {
		if w.uid != uid && w.ending.IsZero() {
			return true
		}
	}
	return false
}

func (g *Gate) pump(now time.Time) {
	for {
		w := g.next(g.waiters, nil)
		if w == nil {
			return
		}
		g.admit(now, w)
	}
}

func (g *Gate) freeSlot() int {
	for s := 0; s < g.cfg.Slots; s++ {
		taken := false
		for _, h := range g.holders {
			if h.slot == s {
				taken = true
			}
		}
		if !taken {
			return s
		}
	}
	return NoSlot
}

// admit moves w from the queue to a slot: job mark, CPUs, pinned record,
// then a thaw if it was frozen.
func (g *Gate) admit(now time.Time, w *job) {
	g.waiters = remove(g.waiters, w)
	w.slot = g.freeSlot()
	w.how = HowAdmitted
	w.admitted = now
	w.mark = uint32(w.pid)
	if err := g.k.SetJob(w.pid, w.mark); err != nil {
		g.forget(w)
		return
	}
	if cpus := g.cfg.SlotCPUs(w.slot); cpus != nil {
		_ = g.k.SetCPUs(w.pid, cpus)
	}
	g.k.PutHolder(w.pid, HolderRecord{Start: w.start, UID: w.uid, PGID: w.pgid, Slot: w.slot})
	g.holders = append(g.holders, w)
	_ = g.k.Resume(w.pid)
	g.k.DeleteHeld(w.pid)
	g.useReservation(w.uid)
	g.logEvent("admit", w, now)
	g.joinGroup(now, w)
}

// joinGroup resolves waiters of the new holder's process group, so a
// pipeline of two heavy commands never waits on itself.
func (g *Gate) joinGroup(now time.Time, h *job) {
	for _, w := range append([]*job(nil), g.waiters...) {
		if w.pgid != 0 && w.pgid == h.pgid && w.ending.IsZero() {
			g.waiters = remove(g.waiters, w)
			g.nest(now, w, h)
		}
	}
}

func (g *Gate) useReservation(uid uint32) {
	for i, r := range g.reservations {
		if r.uid == uid {
			g.reservations = append(g.reservations[:i:i], g.reservations[i+1:]...)
			return
		}
	}
}

// forget drops a job whose process is gone.
func (g *Gate) forget(j *job) {
	g.holders = remove(g.holders, j)
	g.waiters = remove(g.waiters, j)
	g.k.DeleteHeld(j.pid)
	g.k.DeleteHolder(j.pid)
	g.k.Forget(j.pid)
}

// drop removes a job whose process ended and admits the next waiter.
func (g *Gate) drop(now time.Time, j *job) {
	_, holder := g.find(j.pid)
	g.forget(j)
	if holder {
		g.logEvent("release", j, now)
	} else {
		g.logEvent("gone", j, now)
	}
	g.pump(now)
}

// Exit handles a readable pidfd.
func (g *Gate) Exit(now time.Time, pid int) {
	j, _ := g.find(pid)
	if j == nil || !g.k.Exited(pid) {
		return
	}
	g.drop(now, j)
}

// Tick runs every second: PSI, reservations, thaws by others, timeouts, then
// admission.
func (g *Gate) Tick(now time.Time) {
	if psi, err := g.k.PSI(); err == nil {
		g.psi = psi
	} else {
		g.psi = 0 // an unreadable PSI never holds a job back
	}
	kept := g.reservations[:0]
	for _, r := range g.reservations {
		if now.Before(r.expires) {
			kept = append(kept, r)
		}
	}
	g.reservations = kept

	for _, w := range append([]*job(nil), g.waiters...) {
		g.checkWaiter(now, w)
	}
	g.pump(now)
}

// checkWaiter looks at one waiter each tick: a pending signal, the 2 h
// timeout, then a thaw by someone else.
func (g *Gate) checkWaiter(now time.Time, w *job) {
	if g.k.PendingFatal(w.pid) {
		if w.ending.IsZero() {
			w.ending = now
			g.k.DeleteHeld(w.pid)
			g.logEvent("signalled", w, now)
		}
		if !w.resumed {
			w.resumed = true
			_ = g.k.Resume(w.pid) // the pending signal ends it before its first instruction
		}
	}
	if !w.ending.IsZero() {
		if now.Sub(w.ending) >= g.cfg.KillAfter {
			_ = g.k.Kill(w.pid, syscall.SIGKILL)
		}
		return
	}
	if now.Sub(w.arrived) >= g.cfg.MaxWait {
		g.timeout(now, w)
		return
	}
	st, err := g.k.Stat(w.pid)
	if err != nil || st.State == 'Z' || st.State == 'X' {
		return // its exit is on the way
	}
	if !g.k.Held(w.pid) {
		g.resumedByOther(now, w) // someone thawed it
	}
}

// resumedByOther counts a waiter that something else thawed, or one the gate
// could not freeze,
// as a holder without CPUs of its own (slots.cont-counted).
func (g *Gate) resumedByOther(now time.Time, w *job) {
	g.waiters = remove(g.waiters, w)
	w.how = HowResumedByOther
	w.admitted = now
	w.slot = NoSlot
	w.mark = uint32(w.pid)
	_ = g.k.SetJob(w.pid, w.mark)
	g.k.PutHolder(w.pid, HolderRecord{Start: w.start, UID: w.uid, PGID: w.pgid, Slot: NoSlot})
	g.k.DeleteHeld(w.pid)
	g.holders = append(g.holders, w)
	g.logEvent("resumed-by-other", w, now)
	g.joinGroup(now, w)
}

func (g *Gate) timeout(now time.Time, w *job) {
	w.ending = now
	g.k.DeleteHeld(w.pid)
	g.logEvent("timeout", w, now)
	msg := fmt.Sprintf("build-gate stopped this command after waiting %s for a build slot. Holders: %s\n",
		g.cfg.MaxWait, g.holderList(now))
	g.k.Notify(w.pid, msg, syscall.SIGTERM)
}

func (g *Gate) holderList(now time.Time) string {
	if len(g.holders) == 0 {
		return "none"
	}
	parts := make([]string, 0, len(g.holders))
	for _, h := range g.holders {
		parts = append(parts, fmt.Sprintf("%s %q (%s)", h.user, shortArgv(h.argv),
			now.Sub(h.admitted).Round(time.Second)))
	}
	return strings.Join(parts, ", ")
}

// notice is the one stderr line for a command that must wait
// (wait.notice), also the would-wait answer's text.
func (g *Gate) notice(now time.Time, uid uint32) string {
	reason := fmt.Sprintf("%d of %d build slots in use", len(g.holders), g.cfg.Slots)
	switch {
	case len(g.holders) >= g.cfg.Slots:
	case len(g.holders) > 0 && g.psi >= g.cfg.PSILimit:
		reason += fmt.Sprintf(" and devvm IO pressure is %.0f%%, over %.0f%%", g.psi, g.cfg.PSILimit)
	case g.countUser(uid, nil) >= g.cfg.UserCap:
		reason += fmt.Sprintf(" and you run %d while another user waits", g.countUser(uid, nil))
	}
	hint := ""
	if slices.Contains(g.cfg.OffloadUsers, g.users(uid)) {
		hint = offloadHint
	}
	return fmt.Sprintf("build-gate: waiting, %s. Holders: %s. It starts when one ends; after %s waiting it stops.%s\n",
		reason, g.holderList(now), g.cfg.MaxWait, hint)
}

// WouldWait answers the Claude hook: would a command with this text, run
// now by uid, have to wait? A no for a heavy command reserves a place for
// that user for cfg.Reserve, so many hooks asking at once do not all hear
// no. The answer is advice; the kernel hold is the enforcement.
func (g *Gate) WouldWait(now time.Time, uid uint32, text string) (bool, string) {
	if !ClassifyShell(text).Heavy {
		return false, ""
	}
	var live []reservation
	for _, r := range g.reservations {
		if now.Before(r.expires) {
			live = append(live, r)
		}
	}
	asker := &job{uid: uid, arrived: now}
	queue := append(append([]*job(nil), g.waiters...), asker)
	for {
		w := g.next(queue, live)
		if w == nil {
			return true, strings.TrimSuffix(g.notice(now, uid), "\n")
		}
		if w == asker {
			g.reservations = append(live, reservation{uid: uid, expires: now.Add(g.cfg.Reserve)})
			return false, ""
		}
		// A queued waiter would go first; count it as a holder.
		queue = remove(queue, w)
		live = append(live, reservation{uid: w.uid})
	}
}

// Adopt takes over the pinned maps of a previous daemon (plan.md "Start"):
// live held entries are resumed and counted as holders, so a restart never
// leaves the old daemon's waiters uncounted; live holders keep their slots;
// entries of processes that are gone are deleted.
func (g *Gate) Adopt(now time.Time, held []HeldEntry, holders []HolderEntry) {
	for _, e := range holders {
		if err := g.k.Watch(e.PID, e.Rec.Start); err != nil {
			g.k.DeleteHolder(e.PID)
			continue
		}
		argv, _ := g.k.Cmdline(e.PID)
		how := HowAdmitted
		if e.Rec.Slot == NoSlot {
			how = HowResumedByOther
		}
		g.holders = append(g.holders, &job{pid: e.PID, start: e.Rec.Start, uid: e.Rec.UID,
			user: g.users(e.Rec.UID), pgid: e.Rec.PGID, argv: argv, arrived: now, admitted: now,
			slot: e.Rec.Slot, how: how, mark: uint32(e.PID)})
	}
	for _, e := range held {
		if j, _ := g.find(e.PID); j != nil {
			g.k.DeleteHeld(e.PID)
			continue
		}
		if err := g.k.Watch(e.PID, e.Start); err != nil {
			g.k.DeleteHeld(e.PID)
			continue
		}
		uid, _ := g.k.UID(e.PID)
		st, _ := g.k.Stat(e.PID)
		argv, _ := g.k.Cmdline(e.PID)
		j := &job{pid: e.PID, start: e.Start, uid: uid, user: g.users(uid), pgid: st.PGID,
			argv: argv, arrived: now, slot: NoSlot}
		switch h := g.parentHolder(j); {
		case !Classify(st.Comm, argv).Heavy:
			g.release(j)
		case h != nil:
			g.nest(now, j, h)
		default:
			_ = g.k.Resume(e.PID)
			g.resumedByOther(now, j)
		}
	}
}

// StatusJob is one holder or waiter in the status reply.
type StatusJob struct {
	User  string    `json:"user"`
	PID   int       `json:"pid"`
	Argv  string    `json:"argv"`
	Since time.Time `json:"since"`
	How   How       `json:"how,omitempty"`
}

// StatusReply is the status reply (contracts/protocol.md).
type StatusReply struct {
	Holders []StatusJob `json:"holders"`
	Waiters []StatusJob `json:"waiters"`
	PSI     float64     `json:"psi_full_avg10"`
	Slots   int         `json:"slots"`
	Light   uint64      `json:"light"`
}

// Status reports the table.
func (g *Gate) Status(_ time.Time) StatusReply {
	r := StatusReply{Holders: []StatusJob{}, Waiters: []StatusJob{}, PSI: g.psi, Slots: g.cfg.Slots, Light: g.light}
	for _, h := range g.holders {
		r.Holders = append(r.Holders, StatusJob{User: h.user, PID: h.pid, Argv: shortArgv(h.argv), Since: h.admitted, How: h.how})
	}
	for _, w := range g.waiters {
		r.Waiters = append(r.Waiters, StatusJob{User: w.user, PID: w.pid, Argv: shortArgv(w.argv), Since: w.arrived})
	}
	return r
}
