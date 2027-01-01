package main

import (
	"fmt"
	"math"
	"strings"
	"testing"
	"time"

	"k8s.io/apimachinery/pkg/runtime"
)

var fsyncBounds = []string{"0.001", "0.002", "0.004", "0.008", "0.016", "0.032", "0.064", "0.128", "0.256", "0.512", "1.024", "2.048", "4.096", "8.192", "+Inf"}

// etcdText renders etcd's WAL fsync histogram with the given cumulative
// counts, one per bound in fsyncBounds.
func etcdText(counts []float64) string {
	var b strings.Builder
	b.WriteString("# HELP etcd_disk_wal_fsync_duration_seconds The latency distributions of fsync called by WAL.\n")
	b.WriteString("# TYPE etcd_disk_wal_fsync_duration_seconds histogram\n")
	for i, le := range fsyncBounds {
		fmt.Fprintf(&b, "etcd_disk_wal_fsync_duration_seconds_bucket{le=%q} %g\n", le, counts[i])
	}
	fmt.Fprintf(&b, "etcd_disk_wal_fsync_duration_seconds_sum 1\netcd_disk_wal_fsync_duration_seconds_count %g\n", counts[len(counts)-1])
	return b.String()
}

// fsyncAt is cumulative counts after n fast fsyncs (under 1 ms) and s slow
// ones (between 0.512 s and 1.024 s).
func fsyncAt(n, s float64) []float64 {
	out := make([]float64, len(fsyncBounds))
	for i := range out {
		out[i] = n
		if i >= 10 {
			out[i] += s
		}
	}
	return out
}

func hostText(stalled float64) string {
	return fmt.Sprintf("# HELP node_pressure_io_stalled_seconds_total Total time in seconds no process could make progress due to IO congestion\n# TYPE node_pressure_io_stalled_seconds_total counter\nnode_pressure_io_stalled_seconds_total %g\n", stalled)
}

// pace.signal: fsync p99 over the last 30 s comes from the bucket deltas
// between scrapes 30 s apart, and the HDD stall from the PSI counter.
func TestPaceSignals(t *testing.T) {
	var p pacer
	obs := func(at time.Time, n, s, stalled float64) {
		etcd, _ := parseMetrics(etcdText(fsyncAt(n, s)))
		host, _ := parseMetrics(hostText(stalled))
		p.observe(at, etcd, host)
	}
	obs(t0, 1000, 500, 100)
	if _, ok := p.fsyncP99(t0); ok {
		t.Fatal("p99 known from one sample")
	}
	obs(t0.Add(10*time.Second), 1100, 500, 101)
	obs(t0.Add(20*time.Second), 1200, 500, 102)
	now := t0.Add(30 * time.Second)
	obs(now, 1300, 500, 103)
	if f, ok := p.fsyncP99(now); !ok || f > 0.001 {
		t.Fatalf("quiet p99 = %v %v, want under 1 ms (the old slow fsyncs are outside the window)", f, ok)
	}
	if s, ok := p.stallRatio(now); !ok || math.Abs(s-0.1) > 1e-9 {
		t.Fatalf("stall = %v %v, want 0.1", s, ok)
	}

	now = now.Add(10 * time.Second)
	obs(now, 1310, 520, 120) // 20 slow of 30 in the window, 17 s stalled in 30 s
	f, _ := p.fsyncP99(now)
	s, _ := p.stallRatio(now)
	if f < 0.5 || s <= 0.5 {
		t.Fatalf("busy p99 = %v stall = %v", f, s)
	}

	// A failed scrape makes the signal unknown, not stale.
	p.observe(now.Add(10*time.Second), nil, nil)
	if _, ok := p.fsyncP99(now.Add(10 * time.Second)); ok {
		t.Fatal("p99 known without a fresh sample")
	}
}

func TestHistogramQuantile(t *testing.T) {
	bs := []bucket{{0.1, 50}, {0.2, 100}, {math.Inf(1), 100}}
	if got := histogramQuantile(0.99, bs); math.Abs(got-0.198) > 1e-9 {
		t.Fatalf("p99 = %v, want 0.198", got)
	}
	if got := histogramQuantile(0.99, []bucket{{0.1, 0}, {math.Inf(1), 0}}); got != 0 {
		t.Fatalf("p99 with no fsyncs = %v", got)
	}
	if got := histogramQuantile(0.99, []bucket{{0.1, 1}, {math.Inf(1), 100}}); got != 0.1 {
		t.Fatalf("p99 in +Inf = %v, want the highest finite bound", got)
	}
}

// US2.6 and US2.7, pace.signal: the two signals read into a disk state.
func TestDiskVerdict_US2_6(t *testing.T) {
	cases := []struct {
		fsync   float64
		fsyncOK bool
		stall   float64
		stallOK bool
		want    disk
		name    string
	}{
		{0.6, true, 0, true, diskBusy, "fsync p99 600 ms"},
		{0.01, true, 0.7, true, diskBusy, "HDD stalled"},
		{0.6, true, 0, false, diskBusy, "busy etcd, host unknown"},
		{0.3, true, 0.1, true, diskWarm, "fsync p99 300 ms"},
		{0.01, true, 0.3, true, diskWarm, "HDD a third stalled"},
		{0.3, true, 0, false, diskWarm, "warm etcd, host unknown"},
		{0.01, true, 0.1, true, diskCalm, "calm"},
		{0.01, true, 0, false, diskUnknown, "host unknown"},
		{0, false, 0, false, diskUnknown, "both unknown"},
	}
	for _, c := range cases {
		if got := diskVerdict(c.fsync, c.fsyncOK, c.stall, c.stallOK); got != c.want {
			t.Errorf("%s: disk %d, want %d", c.name, got, c.want)
		}
	}
}

// US2.6 and US2.7, pace.budget: halve when busy, keep when warm, otherwise
// grow by 1 at most once per 30 s, only when the cap held a namespace back
// and one became Ready, never past 10.
func TestNextBudget_US2_6_US2_7(t *testing.T) {
	long := time.Hour
	steps := []struct {
		cur       int
		d         disk
		limited   bool
		readied   int
		sinceGrow time.Duration
		want      int
		grew      bool
	}{
		{1, diskCalm, true, 1, long, 2, true},
		{2, diskCalm, true, 5, long, 3, true}, // by 1, however many became Ready
		{0, diskCalm, true, 3, long, 1, true},
		{9, diskCalm, true, 1, long, 10, true},
		{10, diskCalm, true, 9, long, 10, false},           // the cap
		{4, diskCalm, true, 3, 20 * time.Second, 4, false}, // grew under 30 s ago
		{4, diskCalm, true, 3, 30 * time.Second, 5, true},
		{4, diskCalm, true, 0, long, 4, false},   // nothing Ready (r1-13)
		{3, diskUnknown, true, 2, long, 4, true}, // unknown still grows on readiness (r1-3)
		{4, diskWarm, true, 3, long, 4, false},   // warm: keep
		{4, diskBusy, true, 3, long, 2, false},
		{1, diskBusy, true, 0, long, 0, false},
		{0, diskBusy, true, 0, long, 0, false},
		// Grow only when the cap held a releasable namespace back (RFC 7661);
		// halving does not depend on it.
		{4, diskCalm, false, 3, long, 4, false},
		{4, diskBusy, false, 0, long, 2, false},
	}
	for _, s := range steps {
		got, grew, _ := nextBudget(s.cur, s.d, s.limited, s.readied, s.sinceGrow, long)
		if got != s.want || grew != s.grew {
			t.Errorf("nextBudget(%d, %d, %v, %d, %v) = %d, %v; want %d, %v", s.cur, s.d, s.limited, s.readied, s.sinceGrow, got, grew, s.want, s.grew)
		}
	}
}

// pace.budget, replay of 2026-12-31 08:36-08:39: a calm disk, the budget the
// limit, and 1 to 8 small namespaces Ready every 10 s tick. The old rule
// went from 2 to 29 in two minutes and stalled etcd for 11 min; the budget
// now rises by at most 2 a minute.
func TestBudgetBurstReplay(t *testing.T) {
	b, last := 2, time.Time{}
	start := time.Date(2026, 12, 31, 8, 36, 0, 0, time.UTC)
	for i, r := range []int{1, 3, 5, 8, 8, 6, 5, 4, 6, 8, 7, 5} {
		now := start.Add(time.Duration(i) * tickEvery)
		var grew bool
		if b, grew, _ = nextBudget(b, diskCalm, true, r, now.Sub(last), time.Hour); grew {
			last = now
		}
		if i == 5 && b > 4 {
			t.Fatalf("budget %d after 1 min, want at most 4", b)
		}
	}
	if b > 6 {
		t.Fatalf("budget %d after 2 min, want at most 6", b)
	}
}

// pace.budget, replay of 2027-01-01 01:57-01:59: budget 9, then one fsync
// spike that the 30 s window shows on three 10 s ticks in a row. It halved
// the budget on each tick, 9 to 4 to 2 to 1, and the nice-to-have group took
// 20 min to release. One spike halves it once.
func TestOneSpikeHalvesOnce(t *testing.T) {
	b := 9
	var lastHalve time.Time
	start := time.Date(2027, 1, 1, 1, 58, 0, 0, time.UTC)
	for i, d := range []disk{diskBusy, diskBusy, diskBusy, diskWarm, diskCalm} {
		now := start.Add(time.Duration(i) * tickEvery)
		var halved bool
		if b, _, halved = nextBudget(b, d, true, 0, time.Hour, now.Sub(lastHalve)); halved {
			lastHalve = now
		}
	}
	if b != 4 {
		t.Fatalf("budget %d after one spike, want 4", b)
	}
}

// pace.budget: a disk that stays busy past the 30 s window halves again.
func TestLongStallHalvesEachWindow(t *testing.T) {
	b := 8
	var lastHalve time.Time
	start := time.Date(2027, 1, 1, 2, 0, 0, 0, time.UTC)
	for i := 0; i < 7; i++ { // 60 s busy: ticks at 0, 30 and 60 s halve
		now := start.Add(time.Duration(i) * tickEvery)
		var halved bool
		if b, _, halved = nextBudget(b, diskBusy, true, 0, time.Hour, now.Sub(lastHalve)); halved {
			lastHalve = now
		}
	}
	if b != 1 {
		t.Fatalf("budget %d after 60 s busy, want 1", b)
	}
}

// pace.budget: a tick may release budget minus the namespaces in flight;
// with no slot free, one when nothing was released for a minute.
func TestAllowance(t *testing.T) {
	cases := []struct {
		budget, inFlight int
		last             time.Time
		want             int
	}{
		{3, 0, t0, 3},
		{3, 1, t0, 2},
		{3, 3, t0.Add(1 * time.Second), 0},
		{3, 3, t0, 1},
		{3, 5, t0, 1},
		{1, 1, t0.Add(1 * time.Second), 0},
		{1, 1, time.Time{}, 1},
		{0, 0, t0.Add(1 * time.Second), 0},
		{0, 0, t0, 1},
	}
	now := t0.Add(time.Minute)
	for _, c := range cases {
		if got := allowance(c.budget, c.inFlight, c.last, now); got != c.want {
			t.Errorf("allowance(budget %d, in flight %d, last release %v ago) = %d, want %d",
				c.budget, c.inFlight, now.Sub(c.last), got, c.want)
		}
	}
}

// US2.6, pace.budget, end to end: a busy disk drops the budget to its
// floor, and the Release still lets one namespace go every minute.
func TestBusyDiskReleasesOneAMinute_US2_6(t *testing.T) {
	var apps []string
	for i := range 8 {
		apps = append(apps, fmt.Sprintf("app%d", i), groupNiceToHave)
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...))...)
	slow := 0.0
	feed := func() {
		slow += 100
		e.etcd.text = etcdText(fsyncAt(1000, slow))
		e.host.text = hostText(0)
	}
	feed()
	e.coldStart()
	for range 3 {
		feed()
		e.advance(10 * time.Second)
	}
	if e.c.state.Budget != 0 {
		t.Fatalf("budget = %d on a busy disk, want 0", e.c.state.Budget)
	}
	count := func() int {
		n := 0
		for _, st := range e.c.state.Namespaces {
			if !st.ReleasedAt.IsZero() {
				n++
			}
		}
		return n
	}
	before := count()
	for range 18 { // 3 min
		feed()
		e.advance(10 * time.Second)
	}
	if got := count() - before; got != 3 {
		t.Fatalf("released %d in 3 busy minutes, want 3", got)
	}
}

// US2.7, pace.budget, end to end: on a quiet disk the budget doubles once
// per round of starts, each released namespace that becomes Ready adding one.
func TestQuietDiskGrowsBudget_US2_7(t *testing.T) {
	var apps []string
	for i := range 40 {
		apps = append(apps, fmt.Sprintf("app%02d", i), groupNiceToHave)
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...))...)
	n := 0.0
	stalled := 0.0
	feed := func() {
		n += 100
		stalled += 1
		e.etcd.text = etcdText(fsyncAt(n, 0))
		e.host.text = hostText(stalled)
	}
	feed()
	e.coldStart()
	var budgets []int
	for range 6 {
		e.operator(true)
		feed()
		e.advance(10 * time.Second)
		budgets = append(budgets, e.c.state.Budget)
	}
	// Namespaces become Ready every tick, but the budget grows by 1 at most
	// once per 30 s.
	want := []int{2, 2, 2, 3, 3, 3}
	for i := range want {
		if budgets[i] != want[i] {
			t.Fatalf("budgets = %v, want %v", budgets, want)
		}
	}
}

// pace.budget: growth is clocked on readiness, not on the timer. With the
// cap full and nothing Ready, a quiet disk does not grow the budget, so it
// cannot reach 64 before any namespace has started (r1-13).
func TestQuietDiskNothingReadyKeepsBudget(t *testing.T) {
	var apps []string
	for i := range 40 {
		apps = append(apps, fmt.Sprintf("app%02d", i), groupNiceToHave)
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...))...)
	n, stalled := 0.0, 0.0
	feed := func() {
		n += 100
		stalled += 1
		e.etcd.text = etcdText(fsyncAt(n, 0))
		e.host.text = hostText(stalled)
	}
	feed()
	e.coldStart()
	for range 6 {
		feed()
		e.advance(10 * time.Second)
	}
	if e.c.state.Budget > 2 || e.c.state.inFlight(e.clock) > 2 {
		t.Fatalf("budget %d, in flight %d after 6 quiet ticks with nothing Ready, want at most 2",
			e.c.state.Budget, e.c.state.inFlight(e.clock))
	}
}

// pace.budget: with a disk signal unknown, namespaces that become Ready still
// grow the budget, so the Release does not go one namespace at a time (r1-3).
func TestUnknownSignalStillGrowsOnReadiness(t *testing.T) {
	var apps []string
	for i := range 40 {
		apps = append(apps, fmt.Sprintf("app%02d", i), groupNiceToHave)
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...))...)
	n := 0.0
	feed := func() {
		n += 100
		e.etcd.text = etcdText(fsyncAt(n, 0))
		e.host.text = "" // Proxmox stall read failed
	}
	feed()
	e.coldStart()
	for range 18 {
		e.operator(true)
		feed()
		e.advance(10 * time.Second)
	}
	// It keeps growing, by at most 1 per 30 s: from 1 to 5 in 3 min.
	if e.c.state.Budget < 5 {
		t.Fatalf("budget %d after 3 min of starts with the host signal unknown, want at least 5", e.c.state.Budget)
	}
}

// pace.budget, cwnd validation: while every releasable namespace waits on a
// dependency, a quiet disk does not grow the budget; it grows again once
// the cap holds namespaces back.
func TestBudgetGrowsOnlyWhenCapLimits(t *testing.T) {
	apps := []string{"immich", groupUserFacing}
	var pairs []string
	for i := range 20 {
		name := fmt.Sprintf("app%02d", i)
		apps = append(apps, name, groupNiceToHave)
		pairs = append(pairs, name, "immich")
	}
	e := newEnv(t, joinObjs(baseObjects(t0.Add(-time.Minute)), heldApps(apps...),
		[]runtime.Object{graphCopy(pairs...)})...)
	n, stalled := 0.0, 0.0
	feed := func() {
		n += 100
		stalled += 1
		e.etcd.text = etcdText(fsyncAt(n, 0))
		e.host.text = hostText(stalled)
	}
	feed()
	e.coldStart()
	for range 5 {
		feed()
		e.advance(10 * time.Second)
	}
	if e.c.state.Budget != 1 {
		t.Fatalf("budget = %d while every namespace waited on immich, want 1", e.c.state.Budget)
	}
	e.operator(true)
	feed()
	e.advance(10 * time.Second)
	if e.c.state.Budget != 2 {
		t.Fatalf("budget = %d after the cap held namespaces back, want 2", e.c.state.Budget)
	}
}
