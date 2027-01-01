package main

import (
	"context"
	"math"
	"sort"
	"time"

	dto "github.com/prometheus/client_model/go"
)

const (
	metricFsync = "etcd_disk_wal_fsync_duration_seconds"
	// node_exporter 1.10 exports IO PSI "full" under this name.
	metricStall = "node_pressure_io_stalled_seconds_total"
)

// MetricsReader reads one Prometheus text endpoint (pace.signal).
type MetricsReader interface {
	Read(ctx context.Context) (map[string]*dto.MetricFamily, error)
}

type bucket struct{ le, count float64 }

type histSample struct {
	at      time.Time
	buckets []bucket
}

type counterSample struct {
	at time.Time
	v  float64
}

// pacer keeps the last minute of etcd and host samples, one per tick.
type pacer struct {
	etcd []histSample
	host []counterSample
}

func histogramBuckets(fams map[string]*dto.MetricFamily, name string) ([]bucket, bool) {
	fam := fams[name]
	if fam == nil || len(fam.Metric) == 0 || fam.Metric[0].Histogram == nil {
		return nil, false
	}
	h := fam.Metric[0].Histogram
	var out []bucket
	hasInf := false
	for _, b := range h.Bucket {
		c := float64(b.GetCumulativeCount())
		if b.CumulativeCountFloat != nil {
			c = b.GetCumulativeCountFloat()
		}
		out = append(out, bucket{b.GetUpperBound(), c})
		hasInf = hasInf || math.IsInf(b.GetUpperBound(), 1)
	}
	if !hasInf {
		total := float64(h.GetSampleCount())
		if h.SampleCountFloat != nil {
			total = h.GetSampleCountFloat()
		}
		out = append(out, bucket{math.Inf(1), total})
	}
	sort.Slice(out, func(i, j int) bool { return out[i].le < out[j].le })
	return out, true
}

func counterValue(fams map[string]*dto.MetricFamily, name string) (float64, bool) {
	fam := fams[name]
	if fam == nil || len(fam.Metric) == 0 {
		return 0, false
	}
	m := fam.Metric[0]
	switch {
	case m.Counter != nil:
		return m.Counter.GetValue(), true
	case m.Untyped != nil:
		return m.Untyped.GetValue(), true
	case m.Gauge != nil:
		return m.Gauge.GetValue(), true
	}
	return 0, false
}

func (p *pacer) observe(now time.Time, etcd, host map[string]*dto.MetricFamily) {
	if b, ok := histogramBuckets(etcd, metricFsync); ok {
		p.etcd = append(p.etcd, histSample{now, b})
	}
	if v, ok := counterValue(host, metricStall); ok {
		p.host = append(p.host, counterSample{now, v})
	}
	keep := now.Add(-2 * paceWindow)
	for len(p.etcd) > 0 && p.etcd[0].at.Before(keep) {
		p.etcd = p.etcd[1:]
	}
	for len(p.host) > 0 && p.host[0].at.Before(keep) {
		p.host = p.host[1:]
	}
}

// base picks the newest sample about 30 s older than the latest one, given
// the ages of samples oldest first; -1 when there is none or the latest
// sample is not from this tick.
func base(now time.Time, ats []time.Time) int {
	n := len(ats)
	if n < 2 || now.Sub(ats[n-1]) >= tickEvery {
		return -1
	}
	latest := ats[n-1]
	for i := n - 2; i >= 0; i-- {
		if latest.Sub(ats[i]) >= paceWindow-tickEvery/2 {
			return i
		}
	}
	return -1
}

// histogramQuantile is Prometheus's histogram_quantile over cumulative
// buckets sorted by le, the last one +Inf. No observations read as 0.
func histogramQuantile(q float64, bs []bucket) float64 {
	if len(bs) == 0 {
		return 0
	}
	total := bs[len(bs)-1].count
	if total <= 0 {
		return 0
	}
	rank := q * total
	for i, b := range bs {
		if b.count < rank {
			continue
		}
		if math.IsInf(b.le, 1) {
			if i == 0 {
				return 0
			}
			return bs[i-1].le
		}
		lowerLe, lowerCount := 0.0, 0.0
		if i > 0 {
			lowerLe, lowerCount = bs[i-1].le, bs[i-1].count
		}
		if b.count == lowerCount {
			return b.le
		}
		return lowerLe + (b.le-lowerLe)*(rank-lowerCount)/(b.count-lowerCount)
	}
	return bs[len(bs)-1].le
}

// fsyncP99 is the etcd WAL fsync p99 over the last 30 s (pace.signal).
func (p *pacer) fsyncP99(now time.Time) (float64, bool) {
	ats := make([]time.Time, len(p.etcd))
	for i, s := range p.etcd {
		ats[i] = s.at
	}
	i := base(now, ats)
	if i < 0 {
		return 0, false
	}
	cur, old := p.etcd[len(p.etcd)-1].buckets, p.etcd[i].buckets
	if len(cur) != len(old) {
		return 0, false
	}
	delta := make([]bucket, len(cur))
	for j := range cur {
		if cur[j].le != old[j].le || cur[j].count < old[j].count {
			return 0, false // bucket layout changed or etcd restarted
		}
		delta[j] = bucket{cur[j].le, cur[j].count - old[j].count}
	}
	return histogramQuantile(0.99, delta), true
}

// stallRatio is the host's seconds of full IO stall per second over the
// last 30 s (pace.signal).
func (p *pacer) stallRatio(now time.Time) (float64, bool) {
	ats := make([]time.Time, len(p.host))
	for i, s := range p.host {
		ats[i] = s.at
	}
	i := base(now, ats)
	if i < 0 {
		return 0, false
	}
	cur, old := p.host[len(p.host)-1], p.host[i]
	if cur.v < old.v {
		return 0, false
	}
	return (cur.v - old.v) / cur.at.Sub(old.at).Seconds(), true
}

// disk is the etcd and HDD state one tick of pace.signal reads.
type disk int

const (
	diskBusy    disk = iota // fsync p99 at or over 500 ms, or an HDD stall: halve
	diskWarm                // fsync p99 at or over 250 ms, or half an HDD stall: keep
	diskUnknown             // a signal unread and the other not warm: grow on readiness
	diskCalm                // both signals read and under the warm limits: grow
)

// diskVerdict reads the two pace.signal values into a disk state.
func diskVerdict(fsync float64, fsyncOK bool, stall float64, stallOK bool) disk {
	switch {
	case (fsyncOK && fsync >= fsyncLimit) || (stallOK && stall > stallLimit):
		return diskBusy
	case (fsyncOK && fsync >= fsyncCalm) || (stallOK && stall > stallCalm):
		return diskWarm
	case fsyncOK && stallOK:
		return diskCalm
	}
	return diskUnknown
}

// nextBudget sets the next tick's budget (pace.budget) and says whether it
// grew or halved. A busy disk halves it at most once per paceWindow, because
// pace.signal reads fsync over the last 30 s and one spike stays in that
// window for three 10 s ticks: on 2027-01-01 halving on each of them took the
// budget from 9 to 1 per spike, and 120 nice-to-have namespaces took 20 min
// to release. A busy tick inside the window keeps the budget, as does a warm
// one. Otherwise it grows
// by 1, at most once per growEvery and never past maxBudget, on a tick when
// the cap held a releasable namespace back (cwnd validation, RFC 7661) and
// a namespace became Ready. Growth is additive and slow because the disk
// load of a start arrives 1 to 3 min after its release: on 2026-12-31 a
// budget that doubled per tick of Ready namespaces went from 2 to 29 in two
// minutes, released 53 namespaces, and stalled etcd for 11 min. An unknown
// signal does not stop growth: readiness is itself the feedback.
func nextBudget(cur int, d disk, limited bool, readied int, sinceGrow, sinceHalve time.Duration) (int, bool, bool) {
	switch {
	case d == diskBusy && sinceHalve >= paceWindow:
		return cur / 2, false, true
	case d == diskBusy, d == diskWarm, !limited, readied == 0, sinceGrow < growEvery, cur >= maxBudget:
		return cur, false, false
	}
	return cur + 1, true, false
}

// allowance is how many namespaces this tick may release: the slots the
// namespaces in flight leave free under the budget, or, with no slot free,
// one when nothing was released for a minute (the floor).
func allowance(budget, inFlight int, lastRelease, now time.Time) int {
	if free := budget - inFlight; free > 0 {
		return free
	}
	if lastRelease.IsZero() || now.Sub(lastRelease) >= minReleaseEvery {
		return 1
	}
	return 0
}
