package main

import (
	"fmt"
	"math"
	"strings"
	"testing"
	"time"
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

// US2.6 and US2.7, pace.budget: halve after a busy tick, double after a
// quiet one, keep it when a signal is unknown; 0 is the one-a-minute floor.
func TestBudgetHalvesAndDoubles_US2_6_US2_7(t *testing.T) {
	if got := diskVerdict(0.6, true, 0, true); got != -1 {
		t.Errorf("fsync p99 600 ms: verdict %d", got)
	}
	if got := diskVerdict(0.01, true, 0.7, true); got != -1 {
		t.Errorf("HDD stalled: verdict %d", got)
	}
	if got := diskVerdict(0.6, true, 0, false); got != -1 {
		t.Errorf("busy etcd with host unknown: verdict %d", got)
	}
	if got := diskVerdict(0.01, true, 0.1, true); got != 1 {
		t.Errorf("quiet: verdict %d", got)
	}
	if got := diskVerdict(0.01, true, 0, false); got != 0 {
		t.Errorf("host unknown: verdict %d", got)
	}
	steps := []struct{ cur, verdict, want int }{
		{1, 1, 2}, {2, 1, 4}, {64, 1, 64}, {0, 1, 1},
		{4, -1, 2}, {1, -1, 0}, {0, -1, 0},
		{3, 0, 3},
	}
	for _, s := range steps {
		if got := nextBudget(s.cur, s.verdict); got != s.want {
			t.Errorf("nextBudget(%d, %d) = %d, want %d", s.cur, s.verdict, got, s.want)
		}
	}
	if allowance(0, t0, t0.Add(59*time.Second)) != 0 || allowance(0, t0, t0.Add(time.Minute)) != 1 || allowance(3, t0, t0) != 3 {
		t.Error("allowance floor wrong")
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

// US2.7, pace.budget, end to end: a quiet disk doubles the budget each tick.
func TestQuietDiskDoublesBudget_US2_7(t *testing.T) {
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
		feed()
		e.advance(10 * time.Second)
		budgets = append(budgets, e.c.state.Budget)
	}
	// Signals need 30 s of samples: the budget holds at 1, then doubles.
	want := []int{1, 1, 2, 4, 8, 16}
	for i := range want {
		if budgets[i] != want[i] {
			t.Fatalf("budgets = %v, want %v", budgets, want)
		}
	}
}
