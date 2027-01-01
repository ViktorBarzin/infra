package main

import (
	"context"
	"fmt"
	"log/slog"
	"math"
	"sort"
	"strings"
	"time"

	dto "github.com/prometheus/client_model/go"
	"k8s.io/client-go/kubernetes"
)

// Controller detects a Cold start, holds groups 2 and 3, and releases them
// along the dependency graph at the disk's pace (spec 014). One goroutine
// calls Tick every 10 s; every step reads the state ConfigMap's copy in
// memory and is idempotent, so a restart resumes where it stopped.
type Controller struct {
	kube      kubernetes.Interface
	pve       VMReader
	etcd      MetricsReader
	host      MetricsReader
	graphSrc  GraphSource
	namespace string
	now       func() time.Time
	log       *slog.Logger
	metrics   *Metrics

	store       *stateStore
	state       State
	graph       *Graph
	pacer       pacer
	lastGrow    time.Time // pace.budget: when the budget last grew; in memory only
	lastHalve   time.Time // pace.budget: when the budget last halved; in memory only
	started     time.Time
	lastDetect  time.Time
	failClosed  string // the last fail-closed detection reason logged
	etcdFailing bool   // the last etcd metrics read failed
	hostFailing bool   // the last host metrics read failed
	nextGraphAt time.Time
}

// Init loads the state and the graph copy. The 20 min detection window
// starts here (detect.cold-start).
func (c *Controller) Init(ctx context.Context) error {
	c.started = c.now()
	c.store = &stateStore{kube: c.kube, namespace: c.namespace}
	s, err := c.store.load(ctx)
	if err != nil {
		return err
	}
	c.state = s
	g, err := loadGraph(ctx, c.kube, c.namespace)
	if err != nil {
		c.log.Warn("graph copy unreadable, ordering by group and name", "err", err)
	}
	c.setGraph(g)
	c.metrics.publish(c.state)
	return nil
}

func (c *Controller) setGraph(g *Graph) {
	c.graph = g
	if g == nil {
		c.metrics.graphAt.Store(0)
		return
	}
	c.metrics.graphAt.Store(g.GeneratedAt.Unix())
}

func (c *Controller) logf(msg string, args ...any) { c.log.Warn(msg, args...) }

func (c *Controller) saveState(ctx context.Context, now time.Time) {
	if err := c.store.save(ctx, &c.state, now); err != nil {
		c.log.Warn("save state", "err", err)
	}
}

// Tick runs one 10 s step.
func (c *Controller) Tick(ctx context.Context) {
	now := c.now()
	c.paceObserve(ctx, now)

	if c.lastDetect.IsZero() || now.Sub(c.lastDetect) >= detectEvery {
		c.lastDetect = now
		if key, at, ok := c.detect(ctx, now); ok && key != c.state.ColdStartKey {
			c.beginColdStart(ctx, now, key, at)
		}
	}

	c.rehearsalStep(ctx, now)
	if c.state.Phase == phaseIdle {
		c.graphStep(ctx, now)
	}

	if c.state.Phase == phaseHolding && c.state.HoldAt.IsZero() {
		if !now.Before(c.state.HoldUntil.Time) {
			// The operator has restored everything by now: scale nothing more,
			// and let the Release clear the annotations that did go on.
			c.state.HoldAt = stampOf(now)
			c.log.Warn("hold never completed before its end, releasing", "until", c.state.HoldUntil.String())
		} else if err := applyHold(ctx, c.kube, c.heldNames(), c.state.HoldUntil.Time, c.logf); err != nil {
			c.log.Warn("hold incomplete, trying again next tick", "err", err)
		} else {
			c.state.HoldAt = stampOf(now)
			c.log.Info("hold applied", "namespaces", len(c.state.Namespaces), "until", c.state.HoldUntil.String())
		}
		c.saveState(ctx, now)
	}

	if c.state.Phase != phaseIdle && !c.state.HoldAt.IsZero() {
		c.progress(ctx, now)
	}

	c.saveState(ctx, now)
	c.metrics.publish(c.state)
}

func (c *Controller) heldNames() []string {
	out := make([]string, 0, len(c.state.Namespaces))
	for ns := range c.state.Namespaces {
		out = append(out, ns)
	}
	return out
}

// progress runs the infra gate and the Release once the Hold is applied.
func (c *Controller) progress(ctx context.Context, now time.Time) {
	nss, err := listNamespaces(ctx, c.kube)
	if err != nil {
		c.log.Warn("read cluster", "err", err)
		return
	}
	r, err := readReadiness(ctx, c.kube)
	if err != nil {
		c.log.Warn("read cluster", "err", err)
		return
	}
	if c.state.Phase == phaseHolding {
		c.infraGate(now, nss, r)
	}
	if c.state.Phase != phaseReleasing {
		return
	}
	done, limited, readied := c.releaseTick(ctx, now, r)
	b, grew, halved := nextBudget(c.state.Budget, c.diskVerdict(now), limited, readied, now.Sub(c.lastGrow), now.Sub(c.lastHalve))
	c.state.Budget = b
	if grew {
		c.lastGrow = now
	}
	if halved {
		c.lastHalve = now
	}
	if done {
		c.finish(ctx, now)
	}
}

func (c *Controller) finish(ctx context.Context, now time.Time) {
	c.state.Phase = phaseIdle
	c.state.Queue = [][]string{}
	c.log.Info("release finished", "kind", c.state.Kind)
	if c.state.Kind == kindRehearsal && c.state.Rehearsal != nil && c.state.Rehearsal.EndedAt.IsZero() {
		c.endRehearsal(ctx, now, c.state.Rehearsal, c.releaseResult())
	}
}

// releaseResult is "released", or names the namespaces released on a
// deadline, so `homelab restart rehearse` exits non-zero on them.
func (c *Controller) releaseResult() string {
	var late []string
	for ns, st := range c.state.Namespaces {
		if st.Deadline {
			late = append(late, ns)
		}
	}
	if len(late) == 0 {
		return resultReleased
	}
	sort.Strings(late)
	return fmt.Sprintf("released, %d on a deadline: %s", len(late), strings.Join(late, ", "))
}

// beginColdStart records a Cold start and holds every target.
func (c *Controller) beginColdStart(ctx context.Context, now time.Time, key string, at time.Time) {
	nss, err := listNamespaces(ctx, c.kube)
	if err != nil {
		c.log.Warn("cold start seen but namespaces unreadable, trying again", "err", err)
		return
	}
	if c.state.Phase != phaseIdle && c.state.Kind == kindRehearsal && c.state.Rehearsal != nil {
		c.endRehearsal(ctx, now, c.state.Rehearsal, "refused: superseded by a Cold start")
	}
	c.log.Info("cold start", "key", key)
	c.beginHold(ctx, now, kindColdStart, key, at, heldTargets(nss), c.state.Rehearsal)
}

// beginHold records a new Hold in the state and saves it before the
// annotations go on, so a restart does not record it twice (detect.once);
// Tick then applies it, again after a restart until it is complete.
func (c *Controller) beginHold(ctx context.Context, now time.Time, kind, key string, at time.Time, targets map[string]string, reh *Rehearsal) {
	s := newState()
	s.Phase = phaseHolding
	s.Kind = kind
	s.ColdStartKey = key
	s.ColdStartAt = stampOf(at)
	s.HoldUntil = stampOf(at.Add(holdDuration))
	s.Rehearsal = reh
	for ns, g := range targets {
		s.Namespaces[ns] = &NSState{Group: g}
	}
	s.Queue = [][]string{}
	for _, u := range planRelease(targets, indexGraph(c.graph)) {
		s.Queue = append(s.Queue, u.members)
	}
	c.state = s
	c.saveState(ctx, now)
}

// graphStep copies the service graph and the Wait-for edges every hour
// while idle (graph.cache), then reports where the hub annotations that
// Terraform declares differ from the graph (priority.hub, alert.hub-drift).
// During a Hold the service graph is itself held, so the Release orders
// from the copy it started with.
func (c *Controller) graphStep(ctx context.Context, now time.Time) {
	if now.Before(c.nextGraphAt) {
		return
	}
	c.nextGraphAt = now.Add(graphRetry)
	nss, err := listNamespaces(ctx, c.kube)
	if err != nil {
		c.log.Warn("list namespaces", "err", err)
		return
	}
	if err := c.refreshGraph(ctx, now, nss); err != nil {
		c.log.Warn("graph copy not refreshed", "err", err)
	} else {
		c.nextGraphAt = now.Add(graphEvery)
	}
	// With no copy there is nothing to compare; ColdStartGraphStale fires.
	var drift map[string]bool
	if c.graph != nil {
		drift = hubDrift(nss, indexGraph(c.graph))
	}
	c.metrics.setHubDrift(drift)
}

func (c *Controller) refreshGraph(ctx context.Context, now time.Time, nss map[string]nsInfo) error {
	src, err := c.graphSrc.Fetch(ctx)
	if err != nil {
		return err
	}
	wf, err := waitForEdges(ctx, c.kube)
	if err != nil {
		return err
	}
	live := make(map[string]bool, len(nss))
	for n := range nss {
		live[n] = true
	}
	g := buildGraph(src, wf, live, now)
	if err := saveGraph(ctx, c.kube, c.namespace, g); err != nil {
		return err
	}
	c.setGraph(&g)
	c.log.Info("graph copied", "edges", len(g.Edges))
	return nil
}

// paceObserve reads the two pace signals every tick (pace.signal).
func (c *Controller) paceObserve(ctx context.Context, now time.Time) {
	etcd := c.readSignal(ctx, "etcd", c.etcd, &c.etcdFailing)
	host := c.readSignal(ctx, "host", c.host, &c.hostFailing)
	c.pacer.observe(now, etcd, host)
	f, fok := c.pacer.fsyncP99(now)
	s, sok := c.pacer.stallRatio(now)
	c.metrics.fsyncP99.Set(orNaN(f, fok))
	c.metrics.stallRatio.Set(orNaN(s, sok))
}

// readSignal reads one pace source. It logs a warning when the source starts
// failing and when it recovers, not on every 10 s tick in between.
func (c *Controller) readSignal(ctx context.Context, name string, r MetricsReader, failing *bool) map[string]*dto.MetricFamily {
	fams, err := r.Read(ctx)
	switch {
	case err != nil && !*failing:
		c.log.Warn(name+" metrics unreadable, signal unknown until they read", "err", err)
	case err == nil && *failing:
		c.log.Info(name + " metrics readable again")
	}
	*failing = err != nil
	return fams
}

func (c *Controller) diskVerdict(now time.Time) disk {
	f, fok := c.pacer.fsyncP99(now)
	s, sok := c.pacer.stallRatio(now)
	return diskVerdict(f, fok, s, sok)
}

func orNaN(v float64, ok bool) float64 {
	if !ok {
		return math.NaN()
	}
	return v
}
