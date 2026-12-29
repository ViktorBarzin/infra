package main

import (
	"sync/atomic"

	"github.com/prometheus/client_golang/prometheus"
)

// Metrics are the controller's Prometheus series (status.state, alert.*).
// The alert rules in stacks/monitoring and `homelab restart status` depend
// on these names.
type Metrics struct {
	reg             *prometheus.Registry
	phase           *prometheus.GaugeVec
	budget          prometheus.Gauge
	proxmoxUp       *prometheus.GaugeVec // no labels: absent until setProxmoxUp
	fsyncP99        prometheus.Gauge
	stallRatio      prometheus.Gauge
	released        *prometheus.GaugeVec
	ready           *prometheus.GaugeVec
	deadlineRelease *prometheus.GaugeVec
	graphAt         atomic.Int64 // Unix seconds of the graph copy, 0 when there is none
	now             func() int64
}

// graphAge exports cold_start_graph_age_seconds only while a copy exists,
// so the series is absent without one (graph.missing, alert.graph).
type graphAge struct{ m *Metrics }

var graphAgeDesc = prometheus.NewDesc("cold_start_graph_age_seconds",
	"Seconds since the controller copied the service graph; absent while there is no copy.", nil, nil)

func (g graphAge) Describe(ch chan<- *prometheus.Desc) { ch <- graphAgeDesc }

func (g graphAge) Collect(ch chan<- prometheus.Metric) {
	at := g.m.graphAt.Load()
	if at == 0 {
		return
	}
	ch <- prometheus.MustNewConstMetric(graphAgeDesc, prometheus.GaugeValue, float64(g.m.now()-at))
}

func newMetrics(now func() int64) *Metrics {
	m := &Metrics{
		reg: prometheus.NewRegistry(),
		phase: prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "cold_start_phase",
			Help: "1 for the controller's current phase, 0 for the others."}, []string{"phase"}),
		budget: prometheus.NewGauge(prometheus.GaugeOpts{Name: "cold_start_budget",
			Help: "Namespaces the Release may release per 10 s tick; 0 means one a minute."}),
		proxmoxUp: prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "cold_start_proxmox_up",
			Help: "1 after the last Proxmox read succeeded, 0 after it failed; absent before the first read."}, nil),
		fsyncP99: prometheus.NewGauge(prometheus.GaugeOpts{Name: "cold_start_etcd_wal_fsync_p99_seconds",
			Help: "etcd WAL fsync p99 over the last 30 s, NaN when unknown."}),
		stallRatio: prometheus.NewGauge(prometheus.GaugeOpts{Name: "cold_start_host_io_stalled_ratio",
			Help: "Proxmox host seconds of full IO stall per second over the last 30 s, NaN when unknown."}),
		released: prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "cold_start_released",
			Help: "Namespaces of the last Hold released, per restart group."}, []string{"group"}),
		ready: prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "cold_start_ready",
			Help: "Namespaces of the last Hold Ready after their release, per restart group."}, []string{"group"}),
		deadlineRelease: prometheus.NewGaugeVec(prometheus.GaugeOpts{Name: "cold_start_deadline_release_timestamp_seconds",
			Help: "Unix time of the last release of the namespace on the 30 min deadline."}, []string{"namespace"}),
		now: now,
	}
	m.reg.MustRegister(m.phase, m.budget, m.proxmoxUp, m.fsyncP99, m.stallRatio,
		m.released, m.ready, m.deadlineRelease, graphAge{m})
	return m
}

func (m *Metrics) setProxmoxUp(up bool) {
	v := 0.0
	if up {
		v = 1
	}
	m.proxmoxUp.WithLabelValues().Set(v)
}

// publish sets the state gauges from the state.
func (m *Metrics) publish(s State) {
	for _, p := range []string{phaseIdle, phaseHolding, phaseReleasing} {
		v := 0.0
		if s.Phase == p {
			v = 1
		}
		m.phase.WithLabelValues(p).Set(v)
	}
	m.budget.Set(float64(s.Budget))
	for _, g := range []string{groupUserFacing, groupNiceToHave} {
		var rel, rdy float64
		for _, st := range s.Namespaces {
			if st.Group != g {
				continue
			}
			if !st.ReleasedAt.IsZero() {
				rel++
			}
			if !st.ReadyAt.IsZero() {
				rdy++
			}
		}
		m.released.WithLabelValues(g).Set(rel)
		m.ready.WithLabelValues(g).Set(rdy)
	}
}
