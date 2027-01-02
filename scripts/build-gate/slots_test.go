package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"syscall"
	"testing"
	"time"
)

// fakeProc is one process as the fake kernel sees it.
type fakeProc struct {
	start   uint64
	alive   bool
	state   byte
	ppid    int
	pgid    int
	uid     uint32
	argv    []string
	job     uint32
	cpus    []int
	resumed int
	frozen  bool
	signals []syscall.Signal
	notices []string
	pending bool // a terminating signal is pending and not ignored
}

// fakeKernel stands in for BPF maps, pidfds, signals and /proc.
type fakeKernel struct {
	procs   map[int]*fakeProc
	held    map[int]uint64
	holders map[int]HolderRecord
	watched map[int]bool
	psi     float64
	psiErr  error
	holdErr error
}

func newFakeKernel() *fakeKernel {
	return &fakeKernel{procs: map[int]*fakeProc{}, held: map[int]uint64{},
		holders: map[int]HolderRecord{}, watched: map[int]bool{}}
}

var errGoneFake = errors.New("no such process")

func (k *fakeKernel) proc(pid int) (*fakeProc, error) {
	p, ok := k.procs[pid]
	if !ok || !p.alive {
		return nil, errGoneFake
	}
	return p, nil
}

func (k *fakeKernel) Watch(pid int, start uint64) error {
	p, err := k.proc(pid)
	if err != nil || p.start != start {
		return ErrGone
	}
	k.watched[pid] = true
	return nil
}

func (k *fakeKernel) Exited(pid int) bool {
	p, ok := k.procs[pid]
	return k.watched[pid] && (!ok || !p.alive)
}

func (k *fakeKernel) Forget(pid int) { delete(k.watched, pid) }

func (k *fakeKernel) Hold(pid int) error {
	p, err := k.proc(pid)
	if err != nil {
		return err
	}
	if k.holdErr != nil {
		return k.holdErr
	}
	p.frozen = true
	return nil
}

func (k *fakeKernel) Held(pid int) bool {
	p, err := k.proc(pid)
	return err == nil && p.frozen
}

func (k *fakeKernel) Resume(pid int) error {
	p, err := k.proc(pid)
	if err != nil {
		return err
	}
	if p.frozen {
		p.resumed++
		p.frozen = false
	}
	return nil
}

func (k *fakeKernel) Kill(pid int, sig syscall.Signal) error {
	p, err := k.proc(pid)
	if err != nil {
		return err
	}
	p.signals = append(p.signals, sig)
	return nil
}

func (k *fakeKernel) SetJob(pid int, job uint32) error {
	p, err := k.proc(pid)
	if err != nil {
		return err
	}
	p.job = job
	return nil
}

func (k *fakeKernel) SetCPUs(pid int, cpus []int) error {
	p, err := k.proc(pid)
	if err != nil {
		return err
	}
	p.cpus = cpus
	return nil
}

func (k *fakeKernel) Stat(pid int) (ProcStat, error) {
	p, err := k.proc(pid)
	if err != nil {
		return ProcStat{}, err
	}
	return ProcStat{State: p.state, PPID: p.ppid, PGID: p.pgid, Comm: commOf(p.argv[0])}, nil
}

func (k *fakeKernel) UID(pid int) (uint32, error) {
	p, err := k.proc(pid)
	if err != nil {
		return 0, err
	}
	return p.uid, nil
}

func (k *fakeKernel) Cmdline(pid int) ([]string, error) {
	p, err := k.proc(pid)
	if err != nil {
		return nil, err
	}
	return p.argv, nil
}

func (k *fakeKernel) PendingFatal(pid int) bool {
	p, err := k.proc(pid)
	return err == nil && p.pending
}

func (k *fakeKernel) DeleteHeld(pid int)                { delete(k.held, pid) }
func (k *fakeKernel) PutHolder(pid int, h HolderRecord) { k.holders[pid] = h }
func (k *fakeKernel) DeleteHolder(pid int)              { delete(k.holders, pid) }
func (k *fakeKernel) PSI() (float64, error)             { return k.psi, k.psiErr }
func (k *fakeKernel) Notify(pid int, line string, then syscall.Signal) {
	if p, ok := k.procs[pid]; ok {
		p.notices = append(p.notices, line)
		if then != 0 {
			p.signals = append(p.signals, then)
		}
	}
}

// harness drives a Gate with a fake kernel and a fake clock.
type harness struct {
	t    *testing.T
	k    *fakeKernel
	g    *Gate
	now  time.Time
	logs []string
}

var testUsers = map[uint32]string{1000: "alice", 1001: "bob", 1002: "carol", 1003: "dave"}

func newHarness(t *testing.T) *harness {
	h := &harness{t: t, k: newFakeKernel(), now: time.Date(2026, 12, 27, 20, 0, 0, 0, time.UTC)}
	cfg := DefaultConfig(32)
	h.g = NewGate(cfg, h.k, func(uid uint32) string {
		if n, ok := testUsers[uid]; ok {
			return n
		}
		return fmt.Sprintf("uid%d", uid)
	}, func(line string) { h.logs = append(h.logs, line) })
	return h
}

// spawn makes a process that the BPF program has just reported at exec, still
// running, and delivers its ring buffer event.
func (h *harness) spawn(pid, ppid, pgid int, uid uint32, cmd string) *fakeProc {
	h.t.Helper()
	argv := strings.Fields(cmd)
	p := &fakeProc{start: uint64(pid) * 1000, alive: true, state: 'R', ppid: ppid, pgid: pgid, uid: uid, argv: argv}
	h.k.procs[pid] = p
	h.k.held[pid] = p.start
	h.g.Exec(h.now, Exec{PID: pid, Start: p.start, UID: uid, PGID: pgid, Comm: commOf(argv[0]), Argv: argv})
	return p
}

// shell makes a running, unheld process such as an agent's tool shell.
func (h *harness) shell(pid, ppid, pgid int, uid uint32) {
	h.k.procs[pid] = &fakeProc{start: uint64(pid) * 1000, alive: true, state: 'S', ppid: ppid, pgid: pgid, uid: uid, argv: []string{"zsh"}}
}

func (h *harness) exit(pid int) {
	h.k.procs[pid].alive = false
	h.g.Exit(h.now, pid)
}

func (h *harness) tick(d time.Duration) {
	h.now = h.now.Add(d)
	h.g.Tick(h.now)
}

func (h *harness) holders() int { return len(h.g.Status(h.now).Holders) }
func (h *harness) waiters() int { return len(h.g.Status(h.now).Waiters) }

func (h *harness) logged(substr string) bool {
	for _, l := range h.logs {
		if strings.Contains(l, substr) {
			return true
		}
	}
	return false
}

func running(p *fakeProc) bool { return p.alive && !p.frozen }

// slots.box-limit, acceptance scenario US1-1: at most 3 run; the 4th starts
// when one of the 3 ends.
func TestBoxLimit(t *testing.T) {
	h := newHarness(t)
	a := h.spawn(101, 1, 101, 1000, "go test ./...")
	b := h.spawn(102, 1, 102, 1001, "go test ./...")
	c := h.spawn(103, 1, 103, 1002, "go test ./...")
	d := h.spawn(104, 1, 104, 1003, "go test ./...")
	if !running(a) || !running(b) || !running(c) {
		t.Fatal("the first 3 heavy commands must run")
	}
	if running(d) || h.holders() != 3 || h.waiters() != 1 {
		t.Fatalf("4th must wait: running=%v holders=%d waiters=%d", running(d), h.holders(), h.waiters())
	}
	h.exit(102)
	if !running(d) || h.holders() != 3 {
		t.Fatalf("4th must start when a slot frees: running=%v holders=%d", running(d), h.holders())
	}
}

// slots.user-limit, US1-2: user A runs 2, 1 slot free, A's 3rd and B's 1st
// wait; B's runs and A's 3rd keeps waiting.
func TestUserCapWhileAnotherUserWaits(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.k.psi = 10
	h.spawn(102, 1, 102, 1000, "go test ./...")
	h.k.psi = 55
	h.tick(time.Second)
	a3 := h.spawn(103, 1, 103, 1000, "npm test")
	b1 := h.spawn(201, 1, 201, 1001, "npm test")
	if running(a3) || running(b1) {
		t.Fatal("both must wait while pressure is high")
	}
	h.k.psi = 10
	h.tick(time.Second)
	if !running(b1) {
		t.Fatal("slots.user-limit: the free slot must go to the waiting user B")
	}
	if running(a3) {
		t.Fatal("slots.user-limit: A already runs 2 while B waited; A's 3rd must wait")
	}
}

// slots.user-limit, US1-3: with no other user waiting one user may use all 3.
func TestUserMayUseAllSlotsWhenAlone(t *testing.T) {
	h := newHarness(t)
	for pid := 101; pid <= 103; pid++ {
		if p := h.spawn(pid, 1, pid, 1000, "go build ./..."); !running(p) {
			t.Fatalf("pid %d: one user alone must get all 3 slots", pid)
		}
	}
}

// slots.user-limit: the cap holds only while another user waits; once B's
// waiter is admitted A's next waiter may take the slot that frees.
func TestUserCapLiftsWhenNoOtherUserWaits(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1000, "go test ./...")
	h.spawn(201, 1, 201, 1001, "go test ./...")
	a3 := h.spawn(103, 1, 103, 1000, "go test ./...")
	if running(a3) {
		t.Fatal("box full: A's 3rd waits")
	}
	h.exit(201)
	if !running(a3) {
		t.Fatal("no other user waits: A's 3rd must take the freed slot")
	}
}

// slots.pressure-admit-floor, US1-5: with no holders the next job is
// admitted whatever the stall.
func TestPressureFloorAdmitsWithNoHolders(t *testing.T) {
	h := newHarness(t)
	h.k.psi = 95
	h.tick(time.Second)
	if p := h.spawn(101, 1, 101, 1000, "go test ./..."); !running(p) {
		t.Fatal("with no holder the first job must run at any IO pressure")
	}
}

// slots.pressure-admit-floor, US1-4: with a holder, another is admitted only
// under 40%, retried every tick, or when the running one ends.
func TestPressureHoldsSecondJobUntilUnder40(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.k.psi = 40
	h.tick(time.Second)
	p := h.spawn(102, 1, 102, 1001, "go test ./...")
	if running(p) {
		t.Fatal("at 40% with a holder the second job must wait")
	}
	h.k.psi = 39.9
	h.tick(time.Second)
	if !running(p) {
		t.Fatal("the next tick under 40% must admit it")
	}
}

func TestPressureWaiterAdmittedWhenHolderEnds(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.k.psi = 80
	h.tick(time.Second)
	p := h.spawn(102, 1, 102, 1001, "go test ./...")
	h.exit(101)
	if !running(p) {
		t.Fatal("when the only holder ends the floor admits the waiter at any pressure")
	}
}

// slots.pressure-admit-floor: running heavy commands are never paused or
// slowed by the pressure rule.
func TestPressureNeverTouchesRunningJobs(t *testing.T) {
	h := newHarness(t)
	a := h.spawn(101, 1, 101, 1000, "go test ./...")
	h.k.psi = 99
	for i := 0; i < 5; i++ {
		h.tick(time.Second)
	}
	if len(a.signals) != 0 || a.frozen || a.resumed != 0 {
		t.Fatalf("a running holder got signals %v or a freeze", a.signals)
	}
}

// A failed PSI read fails open: it never holds a job back.
func TestPressureReadErrorFailsOpen(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.k.psi, h.k.psiErr = 90, errors.New("no psi")
	h.tick(time.Second)
	if p := h.spawn(102, 1, 102, 1001, "go test ./..."); !running(p) {
		t.Fatal("an unreadable PSI must not hold jobs")
	}
}

// Waiters are admitted first in, first out.
func TestFIFO(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	w1 := h.spawn(201, 1, 201, 1003, "go test ./a")
	w2 := h.spawn(202, 1, 202, 1003, "go test ./b")
	w3 := h.spawn(203, 1, 203, 1003, "go test ./c")
	h.exit(101)
	if !running(w1) || running(w2) || running(w3) {
		t.Fatal("first freed slot must go to the first waiter")
	}
	h.exit(102)
	if !running(w2) || running(w3) {
		t.Fatal("second freed slot must go to the second waiter")
	}
}

// slots.worker-caps: an admitted job runs on its slot's 4 CPUs; slot 0 is
// CPUs 20-23, 1 is 24-27 and 2 is 28-31 on the 32-CPU devvm.
func TestSlotCPUs(t *testing.T) {
	cfg := DefaultConfig(32)
	want := [][]int{{20, 21, 22, 23}, {24, 25, 26, 27}, {28, 29, 30, 31}}
	for s, w := range want {
		if got := fmt.Sprint(cfg.SlotCPUs(s)); got != fmt.Sprint(w) {
			t.Errorf("slot %d CPUs = %s, want %v", s, got, w)
		}
	}
	h := newHarness(t)
	a := h.spawn(101, 1, 101, 1000, "go test ./...")
	b := h.spawn(102, 1, 102, 1001, "npx vitest run")
	if fmt.Sprint(a.cpus) != fmt.Sprint(want[0]) || fmt.Sprint(b.cpus) != fmt.Sprint(want[1]) {
		t.Fatalf("cpus a=%v b=%v", a.cpus, b.cpus)
	}
	h.exit(101)
	c := h.spawn(103, 1, 103, 1002, "./gradlew build")
	if fmt.Sprint(c.cpus) != fmt.Sprint(want[0]) {
		t.Fatalf("a freed slot's CPUs go to the next job: %v", c.cpus)
	}
}

// A box with fewer CPUs than the slots need gets no affinity rather than a
// wrong one.
func TestSlotCPUsSmallBox(t *testing.T) {
	if cpus := DefaultConfig(8).SlotCPUs(0); cpus != nil {
		t.Fatalf("8 CPUs cannot hold 3 slots of 4: got %v", cpus)
	}
}

// slots.nested-reuse, US1-7: a heavy command below a holder (here through
// setsid, so in another process group) runs at once in the holder's slot.
func TestNestedViaAncestor(t *testing.T) {
	h := newHarness(t)
	gw := h.spawn(101, 1, 101, 1000, "./gradlew test")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	h.shell(150, 101, 150, 1000) // setsid child of gradlew: new group
	n := h.spawn(160, 150, 160, 1000, "npm install")
	if !running(n) {
		t.Fatal("a heavy command below a holder must run at once, slots full or not")
	}
	if h.holders() != 3 || h.waiters() != 0 {
		t.Fatalf("nested must not raise the count: holders=%d waiters=%d", h.holders(), h.waiters())
	}
	if n.job != gw.job || n.job == 0 || fmt.Sprint(n.cpus) != fmt.Sprint(gw.cpus) {
		t.Fatalf("nested gets the holder's job mark and CPUs: job=%d/%d cpus=%v/%v", n.job, gw.job, n.cpus, gw.cpus)
	}
	if _, ok := h.k.held[160]; ok {
		t.Fatal("held entry must be deleted when resolved as nested")
	}
}

// slots.one-call-one-job, US1-9: heavy commands in the holder's process
// group (one agent tool call) share its slot and CPUs.
func TestOneCallOneJobSamePgid(t *testing.T) {
	h := newHarness(t)
	h.shell(500, 50, 500, 1000) // the tool call's shell leads the group
	g := h.spawn(501, 500, 500, 1000, "go test ./...")
	v := h.spawn(502, 500, 500, 1000, "npx vitest run")
	if !running(g) || !running(v) {
		t.Fatal("both commands of one tool call must run")
	}
	if h.holders() != 1 {
		t.Fatalf("one tool call is one job: holders=%d", h.holders())
	}
	if v.job != g.job || fmt.Sprint(v.cpus) != fmt.Sprint(g.cpus) {
		t.Fatal("the second command shares the holder's job mark and CPUs")
	}
}

// slots.one-call-one-job: `go test ./... | vitest run` with the slots full;
// both queue, and when one is admitted the other joins it at once instead of
// waiting behind its own pipe.
func TestOneCallOneJobBothQueued(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	g := h.spawn(701, 700, 700, 1003, "go test ./...")
	v := h.spawn(702, 700, 700, 1003, "vitest run")
	if running(g) || running(v) {
		t.Fatal("slots full: both wait")
	}
	h.exit(102)
	if !running(g) || !running(v) {
		t.Fatal("the pipeline's second command must join the first's slot")
	}
	if h.holders() != 3 || h.waiters() != 0 {
		t.Fatalf("holders=%d waiters=%d", h.holders(), h.waiters())
	}
	if _, ok := h.k.held[702]; ok {
		t.Fatal("held entry of the joined command must be deleted")
	}
}

// US1-8: a later ./gradlew from another agent command takes its own slot
// even though the Gradle daemon (the kernel lets its work pass by job mark)
// came from an earlier one.
func TestSecondGradlewTakesOwnSlot(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 50, 101, 1000, "./gradlew test")
	h.spawn(201, 60, 201, 1000, "./gradlew build")
	if h.holders() != 2 {
		t.Fatalf("each ./gradlew of its own tool call takes a slot: holders=%d", h.holders())
	}
}

// heavy.light-passes: a light command is resumed at once and recorded
// nowhere.
func TestLightResumedAtOnce(t *testing.T) {
	h := newHarness(t)
	for pid, cmd := range map[int]string{101: "go version", 102: "docker ps", 103: "npm view x", 104: "bun run dev"} {
		p := h.spawn(pid, 1, pid, 1000, cmd)
		if !running(p) {
			t.Errorf("%q must not wait", cmd)
		}
		if _, ok := h.k.held[pid]; ok {
			t.Errorf("%q: held entry must be deleted", cmd)
		}
	}
	if h.holders() != 0 || h.waiters() != 0 {
		t.Fatal("light commands take no slot")
	}
	// ops.observable: agents run node and python constantly, so a light result
	// writes no journal line on the slow disk; it is counted in status instead.
	if len(h.logs) != 0 {
		t.Fatalf("light commands must not log, got %q", h.logs)
	}
	if got := h.g.Status(h.now).Light; got != 4 {
		t.Fatalf("status light count = %d, want 4", got)
	}
}

// The daemon classifies the full /proc cmdline, not the 512 bytes the ring
// buffer carries.
func TestClassifiesFullCmdline(t *testing.T) {
	h := newHarness(t)
	p := &fakeProc{start: 7, alive: true, state: 'T', ppid: 1, pgid: 9, uid: 1000,
		argv: []string{"/usr/bin/env", "node", "/usr/bin/npm", "ci"}}
	h.k.procs[9] = p
	h.k.held[9] = 7
	h.g.Exec(h.now, Exec{PID: 9, Start: 7, UID: 1000, PGID: 9, Comm: "npm", Argv: []string{"/usr/bin/env", "node"}})
	if h.holders() != 1 {
		t.Fatal("npm ci from the full cmdline is heavy")
	}
}

// slots.cont-counted: a waiter that someone else thaws is logged with user
// and command and counted as a holder until it exits.
func TestKillContCountedAsResumedByOther(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	w := h.spawn(201, 1, 201, 1003, "npm ci")
	h.tick(time.Second)
	w.frozen = false // someone wrote 0 to its hold's cgroup.freeze
	h.tick(time.Second)
	st := h.g.Status(h.now)
	if len(st.Holders) != 4 || st.Holders[3].How != HowResumedByOther || st.Holders[3].PID != 201 {
		t.Fatalf("status after kill -CONT: %+v", st.Holders)
	}
	if !h.logged("event=resumed-by-other user=dave pid=201") || !h.logged(`argv="npm ci"`) {
		t.Fatalf("kill -CONT must be logged with user and command: %q", h.logs)
	}
	if _, ok := h.k.held[201]; ok {
		t.Fatal("held entry must be deleted once resumed by other")
	}
	late := h.spawn(202, 1, 202, 1003, "npm ci")
	h.exit(101)
	if running(late) {
		t.Fatal("the resumed-by-other job counts toward the 3: 3 still run, so the next waits")
	}
	h.exit(201)
	if !running(late) {
		t.Fatal("when it exits its place frees")
	}
}

// A waiter the gate cannot freeze runs, and is counted as a holder so the
// box limit still sees it.
func TestHoldFailureRunsAndCounts(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	h.k.holdErr = errors.New("no cgroup")
	w := h.spawn(201, 1, 201, 1003, "npm ci")
	if !running(w) || h.holders() != 4 || h.waiters() != 0 {
		t.Fatalf("hold failure: running=%v holders=%d waiters=%d", running(w), h.holders(), h.waiters())
	}
	if !h.logged("event=hold-failed user=dave pid=201") {
		t.Fatalf("hold failure must be logged: %q", h.logs)
	}
}

// A waiter is frozen, not stopped: its parent shell never sees it stop.
func TestWaiterIsFrozen(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	w := h.spawn(201, 1, 201, 1003, "npm ci")
	if !w.frozen || len(w.signals) != 0 {
		t.Fatalf("a waiter is frozen and gets no signal: frozen=%v signals=%v", w.frozen, w.signals)
	}
	h.tick(5 * time.Second)
	if h.holders() != 3 || h.waiters() != 1 {
		t.Fatalf("a frozen waiter keeps waiting: holders=%d waiters=%d", h.holders(), h.waiters())
	}
	h.exit(101)
	if w.frozen {
		t.Fatal("admission thaws it")
	}
}

// wait.agent-timeout, US2-2: after 2 h of waiting a command ends with a
// message naming the holders and SIGTERM; SIGKILL follows if it lives on.
func TestTimeoutAfterTwoHours(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "docker build .")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	w := h.spawn(201, 1, 201, 1003, "npm ci")
	h.tick(2*time.Hour - time.Second)
	if len(w.signals) != 0 {
		t.Fatal("no timeout before 2 h")
	}
	h.tick(time.Second)
	if len(w.signals) != 1 || w.signals[0] != syscall.SIGTERM {
		t.Fatalf("at 2 h: signals %v, want SIGTERM", w.signals)
	}
	msg := w.notices[len(w.notices)-1]
	for _, want := range []string{"build-gate stopped", "alice", "go test ./...", "bob", "docker build ."} {
		if !strings.Contains(msg, want) {
			t.Errorf("timeout message %q lacks %q", msg, want)
		}
	}
	if _, ok := h.k.held[201]; ok {
		t.Fatal("held entry must be deleted at the timeout")
	}
	if !h.logged("event=timeout user=dave pid=201 wait_s=7200") {
		t.Fatalf("timeout must be logged: %q", h.logs)
	}
	h.exit(102)
	if running(w) {
		t.Fatal("a timed-out waiter is never admitted")
	}
	w.pending = true // the SIGTERM sits pending on the frozen task
	h.tick(time.Second)
	if w.resumed == 0 {
		t.Fatal("the timed-out waiter is resumed so its SIGTERM takes effect")
	}
	h.tick(10 * time.Second)
	if w.signals[len(w.signals)-1] != syscall.SIGKILL {
		t.Fatalf("a waiter that ignores SIGTERM gets SIGKILL: %v", w.signals)
	}
}

// safety.signals-work, US5-4: a frozen task takes no signal but SIGKILL
// (kernel/signal.c get_signal traps it in do_freezer_trap first), so a SIGTERM or SIGINT sent to a waiter
// stays pending; the next tick resumes it and the signal ends it before its
// first instruction. It is not counted as resumed-by-other.
func TestPendingSignalEndsWaiter(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	w := h.spawn(201, 1, 201, 1003, "npm ci")
	h.tick(time.Second)
	w.pending = true // kill -TERM from the agent's harness
	h.tick(time.Second)
	if !running(w) {
		t.Fatal("a waiter with a pending SIGTERM must be resumed so the signal ends it")
	}
	h.tick(time.Second) // not yet reaped: running, but it is ending
	if h.holders() != 3 {
		t.Fatalf("an ending waiter is not resumed-by-other: holders=%d", h.holders())
	}
	h.exit(102)
	if h.holders() != 2 {
		t.Fatalf("an ending waiter is never admitted: holders=%d", h.holders())
	}
	if _, ok := h.k.held[201]; ok {
		t.Fatal("its held entry is deleted")
	}
	if !h.logged("event=signalled user=dave pid=201") {
		t.Fatalf("logged: %q", h.logs)
	}
}

// slots.free-on-exit, US1-6: a holder killed with kill -9 frees its slot as
// soon as its pidfd says so, even if a daemon it started lives on.
func TestFreeOnExit(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "./gradlew build")
	h.shell(150, 1, 150, 1000) // the Gradle daemon, reparented, lives on
	if _, ok := h.k.holders[101]; !ok {
		t.Fatal("admission must record the holder in the pinned map")
	}
	h.exit(101)
	if h.holders() != 0 {
		t.Fatal("the slot frees when the holder exits")
	}
	if _, ok := h.k.holders[101]; ok {
		t.Fatal("release must delete the pinned holder entry")
	}
	if h.k.watched[101] {
		t.Fatal("release must close the pidfd")
	}
	if !h.logged("event=release user=alice pid=101") {
		t.Fatalf("release must be logged: %q", h.logs)
	}
}

// An exit notice for a pid whose current process is still alive (the old
// process's notice raced a reused pid) is ignored.
func TestStaleExitIgnored(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.g.Exit(h.now, 101)
	if h.holders() != 1 {
		t.Fatal("an exit the pidfd does not confirm must not free the slot")
	}
}

// A waiter that exits (Ctrl-C, SIGTERM from its harness) leaves the queue.
func TestWaiterExitLeavesQueue(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	h.spawn(201, 1, 201, 1003, "npm ci")
	h.exit(201)
	if h.waiters() != 0 {
		t.Fatal("an exited waiter must leave the queue")
	}
	if _, ok := h.k.held[201]; ok {
		t.Fatal("held entry of a gone waiter must be deleted")
	}
}

// A process gone before the daemon reads its event is dropped quietly.
func TestGoneBeforeClassify(t *testing.T) {
	h := newHarness(t)
	h.k.held[300] = 5
	h.g.Exec(h.now, Exec{PID: 300, Start: 5, UID: 1000, PGID: 300, Comm: "go", Argv: []string{"go", "test"}})
	if h.holders() != 0 || h.waiters() != 0 {
		t.Fatal("a gone process takes nothing")
	}
	if _, ok := h.k.held[300]; ok {
		t.Fatal("its held entry must be deleted")
	}
}

// A second event for a known pid and start time (a restart replaying the
// ring buffer) changes nothing; a reused pid with a new start time replaces
// the old record.
func TestDuplicateAndReusedPid(t *testing.T) {
	h := newHarness(t)
	p := h.spawn(101, 1, 101, 1000, "go test ./...")
	h.g.Exec(h.now, Exec{PID: 101, Start: p.start, UID: 1000, PGID: 101, Comm: "go", Argv: p.argv})
	if h.holders() != 1 || p.frozen {
		t.Fatal("a replayed event must be ignored")
	}
	p.alive = false
	np := &fakeProc{start: 999999, alive: true, state: 'R', ppid: 1, pgid: 101, uid: 1001, argv: []string{"npm", "ci"}}
	h.k.procs[101] = np
	h.k.held[101] = np.start
	h.g.Exec(h.now, Exec{PID: 101, Start: np.start, UID: 1001, PGID: 101, Comm: "npm", Argv: np.argv})
	st := h.g.Status(h.now)
	if len(st.Holders) != 1 || st.Holders[0].User != "bob" {
		t.Fatalf("the reused pid's new process must replace the old record: %+v", st.Holders)
	}
}

// Restart adoption (plan.md "Start"): live held entries were resumed by the
// old daemon's release-all or are resumed now, and count as holders; live
// pinned holders keep their slots; dead entries of both maps are deleted.
func TestAdoptAfterRestart(t *testing.T) {
	h := newHarness(t)
	k := h.k
	add := func(pid int, state byte, uid uint32, argv string) *fakeProc {
		p := &fakeProc{start: uint64(pid), alive: true, state: state, ppid: 1, pgid: pid, uid: uid, argv: strings.Fields(argv)}
		k.procs[pid] = p
		return p
	}
	held := add(301, 'T', 1001, "npm ci")
	k.held[301] = 301
	k.held[302] = 302 // gone
	add(401, 'S', 1000, "go test ./...")
	k.holders[401] = HolderRecord{Start: 401, UID: 1000, PGID: 401, Slot: 1}
	k.holders[402] = HolderRecord{Start: 402, UID: 1000, PGID: 402, Slot: 0} // gone
	h.g.Adopt(h.now,
		[]HeldEntry{{PID: 301, Start: 301}, {PID: 302, Start: 302}},
		[]HolderEntry{{PID: 401, Rec: k.holders[401]}, {PID: 402, Rec: k.holders[402]}})
	st := h.g.Status(h.now)
	if len(st.Holders) != 2 {
		t.Fatalf("holders after adoption: %+v", st.Holders)
	}
	if !running(held) || held.job == 0 {
		t.Fatal("an adopted held entry is resumed and gets a job mark")
	}
	if len(k.held) != 0 {
		t.Fatalf("every held entry is deleted on adoption: %v", k.held)
	}
	if _, ok := k.holders[402]; ok {
		t.Fatal("a dead pinned holder is deleted")
	}
	if r, ok := k.holders[301]; !ok || r.Slot != NoSlot {
		t.Fatalf("an adopted held entry is pinned as a slotless holder: %+v", r)
	}
	if !h.logged("event=resumed-by-other user=bob pid=301") {
		t.Fatalf("adoption logs resumed-by-other: %q", h.logs)
	}
	// slot 1 stays taken: the next admitted job gets slot 0.
	p := h.spawn(501, 1, 501, 1002, "go test ./...")
	if fmt.Sprint(p.cpus) != fmt.Sprint(h.g.cfg.SlotCPUs(0)) {
		t.Fatalf("adopted holder keeps slot 1; new job gets slot 0, got CPUs %v", p.cpus)
	}
	if h.holders() != 3 {
		t.Fatalf("holders=%d", h.holders())
	}
	if q := h.spawn(502, 1, 502, 1003, "go test ./..."); running(q) {
		t.Fatal("3 holders after adoption: the next waits")
	}
}

// A held entry adopted at restart that is light (caught in the restart
// window) is resumed and takes no place; one in a holder's process group
// joins that holder.
func TestAdoptLightAndNestedHeld(t *testing.T) {
	h := newHarness(t)
	k := h.k
	k.procs[401] = &fakeProc{start: 401, alive: true, state: 'S', ppid: 1, pgid: 400, uid: 1000, argv: []string{"go", "test", "./..."}}
	k.holders[401] = HolderRecord{Start: 401, UID: 1000, PGID: 400, Slot: 0}
	lightP := &fakeProc{start: 301, alive: true, state: 'T', ppid: 1, pgid: 301, uid: 1000, argv: []string{"go", "version"}}
	nested := &fakeProc{start: 302, alive: true, state: 'T', ppid: 1, pgid: 400, uid: 1000, argv: []string{"npm", "test"}}
	k.procs[301], k.procs[302] = lightP, nested
	k.held[301], k.held[302] = 301, 302
	h.g.Adopt(h.now, []HeldEntry{{PID: 301, Start: 301}, {PID: 302, Start: 302}},
		[]HolderEntry{{PID: 401, Rec: k.holders[401]}})
	if !running(lightP) || !running(nested) {
		t.Fatal("both are resumed")
	}
	if h.holders() != 1 {
		t.Fatalf("only the pinned holder counts: holders=%d", h.holders())
	}
	if nested.job != 401 || len(k.held) != 0 {
		t.Fatalf("nested joins holder 401's job: job=%d held=%v", nested.job, k.held)
	}
}

// plan.md: every held entry is deleted when it is resolved, whichever way.
func TestHeldDeletedOnEveryResolution(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go version")    // light
	h.spawn(102, 1, 102, 1000, "go test ./...") // admitted
	h.spawn(103, 102, 102, 1000, "npm test")    // nested
	h.spawn(104, 1, 104, 1001, "go test ./...") // admitted
	h.spawn(105, 1, 105, 1002, "go test ./...") // admitted
	h.spawn(106, 1, 106, 1003, "go test ./...") // gone while waiting
	h.exit(106)
	h.spawn(107, 1, 107, 1003, "go test ./...") // timed out
	h.tick(2 * time.Hour)
	if len(h.k.held) != 0 {
		t.Fatalf("held entries left: %v", h.k.held)
	}
}

// wait.notice, US2-1: a waiting command gets one line naming each holder's
// user and command, once.
func TestNoticeNamesHolders(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "docker build -t x .")
	h.spawn(103, 1, 103, 1002, "./gradlew build")
	w := h.spawn(201, 1, 201, 1003, "npm ci")
	h.tick(time.Second)
	h.tick(time.Second)
	if len(w.notices) != 1 {
		t.Fatalf("one notice, got %d: %q", len(w.notices), w.notices)
	}
	n := w.notices[0]
	for _, want := range []string{"alice", "go test ./...", "bob", "docker build -t x .", "carol", "./gradlew build"} {
		if !strings.Contains(n, want) {
			t.Errorf("notice %q lacks %q", n, want)
		}
	}
	if strings.Count(n, "\n") != 1 || !strings.HasSuffix(n, "\n") {
		t.Errorf("notice must be exactly one line: %q", n)
	}
	if !h.logged("event=wait user=dave pid=201") {
		t.Fatalf("wait must be logged: %q", h.logs)
	}
}

// The notice says why when the reason is pressure or the per-user cap.
func TestNoticeReasons(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.k.psi = 70
	h.tick(time.Second)
	w := h.spawn(102, 1, 102, 1001, "go test ./...")
	if !strings.Contains(w.notices[0], "IO pressure") {
		t.Errorf("pressure notice: %q", w.notices[0])
	}
}

// ops.observable: admit and release lines carry user, pid, wait time, slot
// and the command.
func TestLogLines(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	h.spawn(201, 1, 201, 1003, "npm ci")
	h.now = h.now.Add(42 * time.Second)
	h.exit(101)
	want := `build-gate: event=admit user=dave pid=201 wait_s=42 slot=0 argv="npm ci"`
	if !h.logged(want) {
		t.Fatalf("missing %q in %q", want, h.logs)
	}
	if !h.logged(`event=release user=alice pid=101 wait_s=0 slot=0 argv="go test ./..."`) {
		t.Fatalf("release line: %q", h.logs)
	}
}

// claude.foreground-when-free, claude.background-when-full: would-wait
// answers no for light commands and while a usable slot is free, yes with
// the notice otherwise.
func TestWouldWait(t *testing.T) {
	h := newHarness(t)
	if yes, _ := h.g.WouldWait(h.now, 1000, "git status && go version"); yes {
		t.Fatal("light: no")
	}
	if yes, _ := h.g.WouldWait(h.now, 1000, "go test ./..."); yes {
		t.Fatal("free slot: no")
	}
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "docker build .")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	yes, notice := h.g.WouldWait(h.now, 1003, "cd web && npm ci")
	if !yes {
		t.Fatal("box full: yes")
	}
	for _, want := range []string{"alice", "bob", "docker build .", "carol"} {
		if !strings.Contains(notice, want) {
			t.Errorf("would-wait notice %q lacks %q", notice, want)
		}
	}
	if yes, _ := h.g.WouldWait(h.now, 1003, "docker ps"); yes {
		t.Fatal("light while full: no")
	}
}

// would-wait's 10 s soft reservation: a `no` for a heavy command holds a
// place for that user, so ten hooks asking at once do not all hear no.
func TestWouldWaitReservation(t *testing.T) {
	h := newHarness(t)
	answers := []bool{}
	for i := 0; i < 5; i++ {
		yes, _ := h.g.WouldWait(h.now, uint32(1000+i%4), "go test ./...")
		answers = append(answers, yes)
	}
	if fmt.Sprint(answers) != "[false false false true true]" {
		t.Fatalf("answers %v: 3 nos reserve the 3 slots", answers)
	}
	h.now = h.now.Add(10 * time.Second)
	h.g.Tick(h.now)
	if yes, _ := h.g.WouldWait(h.now, 1003, "go test ./..."); yes {
		t.Fatal("reservations expire after 10 s")
	}
}

// An admission of the user's command uses up that user's reservation, so it
// is not counted twice.
func TestReservationConsumedByAdmission(t *testing.T) {
	h := newHarness(t)
	h.g.WouldWait(h.now, 1000, "go test ./...")
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.g.WouldWait(h.now, 1001, "go test ./...")
	if yes, _ := h.g.WouldWait(h.now, 1002, "go test ./..."); yes {
		t.Fatal("1 holder + 1 reservation: the third asker still has a slot")
	}
}

// Reservations are advice only: they never hold back a real exec.
func TestReservationDoesNotHoldExec(t *testing.T) {
	h := newHarness(t)
	for i := 0; i < 3; i++ {
		h.g.WouldWait(h.now, 1000, "go test ./...")
	}
	if p := h.spawn(201, 1, 201, 1001, "go test ./..."); !running(p) {
		t.Fatal("the BPF hold is the enforcement; a reservation must not block an exec")
	}
}

// slots.pressure-admit-floor in would-wait: with a holder and the stall at
// 40% or more the answer is yes; with no holder it is no at any stall.
func TestWouldWaitPressure(t *testing.T) {
	h := newHarness(t)
	h.k.psi = 90
	h.tick(time.Second)
	if yes, _ := h.g.WouldWait(h.now, 1000, "go test ./..."); yes {
		t.Fatal("no holders: no at any pressure")
	}
	h.spawn(101, 1, 101, 1000, "go test ./...")
	if yes, _ := h.g.WouldWait(h.now, 1001, "go test ./..."); !yes {
		t.Fatal("a holder and 90% pressure: yes")
	}
}

// contracts/protocol.md status reply shape.
func TestStatusJSON(t *testing.T) {
	h := newHarness(t)
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "go test ./...")
	h.spawn(103, 1, 103, 1002, "go test ./...")
	h.spawn(201, 1, 201, 1003, "npm ci")
	b, err := json.Marshal(h.g.Status(h.now))
	if err != nil {
		t.Fatal(err)
	}
	var got map[string]json.RawMessage
	if err := json.Unmarshal(b, &got); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"holders", "waiters", "psi_full_avg10", "slots"} {
		if _, ok := got[k]; !ok {
			t.Errorf("status lacks %q: %s", k, b)
		}
	}
	var holders []map[string]json.RawMessage
	if err := json.Unmarshal(got["holders"], &holders); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"user", "pid", "argv", "since", "how"} {
		if _, ok := holders[0][k]; !ok {
			t.Errorf("holder lacks %q: %s", k, got["holders"])
		}
	}
}

// wait.notice: a waiting user who may use the Precision (cfg.OffloadUsers,
// the owner of ADR-0071's Linked environment) is told how to run the work
// there instead; no other user is, since they cannot use it.
func TestNoticeSuggestsThePrecisionToItsUsers(t *testing.T) {
	h := newHarness(t)
	h.g.cfg.OffloadUsers = []string{"dave"}
	h.spawn(101, 1, 101, 1000, "go test ./...")
	h.spawn(102, 1, 102, 1001, "docker build -t x .")
	h.spawn(103, 1, 103, 1002, "./gradlew build")
	dave := h.spawn(201, 1, 201, 1003, "npm ci")
	alice := h.spawn(202, 1, 202, 1000, "cargo build")
	h.tick(time.Second)
	if len(dave.notices) != 1 || len(alice.notices) != 1 {
		t.Fatalf("one notice each, got dave %q alice %q", dave.notices, alice.notices)
	}
	for _, want := range []string{"homelab precision on", "homelab precision off", "docs/architecture/t3-precision.md"} {
		if !strings.Contains(dave.notices[0], want) {
			t.Errorf("dave's notice %q lacks %q", dave.notices[0], want)
		}
	}
	if strings.Count(dave.notices[0], "\n") != 1 {
		t.Errorf("notice must stay one line: %q", dave.notices[0])
	}
	if strings.Contains(alice.notices[0], "precision") {
		t.Errorf("alice cannot use the Precision, yet her notice suggests it: %q", alice.notices[0])
	}
	if _, msg := h.g.WouldWait(h.now, 1003, "npm ci"); !strings.Contains(msg, "homelab precision on") {
		t.Errorf("the Claude hook's answer for dave lacks the suggestion: %q", msg)
	}
}
