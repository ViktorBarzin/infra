package main

import (
	"context"
	"sort"
	"time"
)

// unit is one release step: the held members of one dependency cycle
// (release.cycles), released together with the group of its wave.
type unit struct {
	members    []string
	wave       string // groupUserFacing or groupNiceToHave
	dependents int
}

// planRelease orders the held namespaces (name -> restart group) into
// release units (release.groups, release.order, release.pull-forward,
// release.cycles). Every nice-to-have namespace a user-facing one depends
// on, directly or through others, releases with the user-facing wave.
// Within a wave, units with more transitive dependents go first, then by
// name. Since a namespace has more dependents than anything that depends
// on it outside its cycle, this order is also a dependency order.
func planRelease(targets map[string]string, d depGraph) []unit {
	names := make([]string, 0, len(targets))
	var userFacing []string
	for ns, g := range targets {
		names = append(names, ns)
		if g == groupUserFacing {
			userFacing = append(userFacing, ns)
		}
	}
	sort.Strings(names)
	pulled := d.reach(userFacing)
	wave := func(ns string) string {
		if targets[ns] == groupUserFacing || pulled[ns] {
			return groupUserFacing
		}
		return groupNiceToHave
	}
	var units []unit
	for _, comp := range d.sccs(names) {
		u := unit{wave: groupNiceToHave}
		for _, ns := range comp {
			if _, ok := targets[ns]; !ok {
				continue
			}
			u.members = append(u.members, ns)
			if wave(ns) == groupUserFacing {
				u.wave = groupUserFacing
			}
			u.dependents = max(u.dependents, d.dependents(ns))
		}
		if len(u.members) > 0 {
			units = append(units, u)
		}
	}
	sort.SliceStable(units, func(i, j int) bool {
		a, b := units[i], units[j]
		if a.wave != b.wave {
			return a.wave < b.wave
		}
		if a.dependents != b.dependents {
			return a.dependents > b.dependents
		}
		return a.members[0] < b.members[0]
	})
	return units
}

func (c *Controller) targets() map[string]string {
	out := make(map[string]string, len(c.state.Namespaces))
	for ns, st := range c.state.Namespaces {
		out[ns] = st.Group
	}
	return out
}

func (c *Controller) unitReleased(u unit) bool {
	for _, m := range u.members {
		if c.state.Namespaces[m].ReleasedAt.IsZero() {
			return false
		}
	}
	return true
}

// depsReady says whether every namespace the unit depends on outside
// itself is Ready (release.deps).
func depsReady(u unit, d depGraph, r readiness) bool {
	in := map[string]bool{}
	for _, m := range u.members {
		in[m] = true
	}
	for _, m := range u.members {
		for _, dep := range d.deps[m] {
			if !in[dep] && !r.ready(dep) {
				return false
			}
		}
	}
	return true
}

func (c *Controller) lastRelease() time.Time {
	var last time.Time
	for _, st := range c.state.Namespaces {
		if st.ReleasedAt.After(last) {
			last = st.ReleasedAt.Time
		}
	}
	return last
}

// infraGate starts the Release once every Deployment and StatefulSet in the
// critical group is Ready, or 30 min after the Hold (release.infra-gate), or
// at the Hold's end, when the operator has restored everything.
func (c *Controller) infraGate(now time.Time, nss map[string]nsInfo, r readiness) {
	s := &c.state
	ready := true
	for name, ns := range nss {
		if ns.Group == groupCritical && !r.ready(name) {
			ready = false
			break
		}
	}
	if ready && s.InfraReadyAt.IsZero() {
		s.InfraReadyAt = stampOf(now)
	}
	if ready || now.Sub(s.HoldAt.Time) >= infraGateDeadline || s.expired(now) {
		s.Phase = phaseReleasing
		s.ReleaseStartedAt = stampOf(now)
		s.GroupReleaseStartedAt[groupUserFacing] = stampOf(now)
		s.Budget = 1
		c.log.Info("release started", "infraReady", ready)
	}
}

// expired says whether the Hold's end has passed.
func (s *State) expired(now time.Time) bool {
	return !s.HoldUntil.IsZero() && !now.Before(s.HoldUntil.Time)
}

// releaseTick records readiness, then releases into the slots the budget
// leaves free (pace.budget). It returns done when the Release is over: every
// target is released and each is Ready or was released over 30 min ago;
// limited when the cap held back a namespace that was free to go, the only
// tick on which the budget may grow; and readied, how many released
// namespaces became Ready this tick, which sets how much it grows. Past the Hold's end the operator has
// already restored everything, so the rest is released at once to clear the
// expired annotations, each counted as a deadline release (alert.deadline).
func (c *Controller) releaseTick(ctx context.Context, now time.Time, r readiness) (done, limited bool, readied int) {
	s := &c.state
	// Stamp readiness first, so a namespace that became Ready frees its slot
	// in this tick.
	for ns, st := range s.Namespaces {
		if !st.ReleasedAt.IsZero() && st.ReadyAt.IsZero() && r.ready(ns) {
			st.ReadyAt = stampOf(now)
			readied++
		}
	}
	d := indexGraph(c.graph)
	plan := planRelease(c.targets(), d)
	expired := s.expired(now)
	allow := allowance(s.Budget, s.inFlight(now), c.lastRelease(), now)
	released := 0
	userFacingDone := true
	for _, u := range plan {
		if c.unitReleased(u) {
			continue
		}
		if u.wave == groupNiceToHave {
			if !userFacingDone {
				break
			}
			if _, ok := s.GroupReleaseStartedAt[groupNiceToHave]; !ok {
				s.GroupReleaseStartedAt[groupNiceToHave] = stampOf(now)
				c.log.Info("nice-to-have group started")
			}
		}
		deadline := expired
		if !expired && !depsReady(u, d, r) {
			if now.Sub(s.GroupReleaseStartedAt[u.wave].Time) < depsDeadline {
				if u.wave == groupUserFacing {
					userFacingDone = false
				}
				continue
			}
			deadline = true
		}
		if !expired && (allow == 0 || (released > 0 && released+len(u.members) > allow)) {
			limited = true
			if u.wave == groupUserFacing {
				userFacingDone = false
			}
			break
		}
		ok := true
		for _, m := range u.members {
			if err := releaseNamespace(ctx, c.kube, m); err != nil {
				c.log.Warn("release namespace", "namespace", m, "err", err)
				ok = false
			}
		}
		if !ok {
			if u.wave == groupUserFacing {
				userFacingDone = false
			}
			continue
		}
		for _, m := range u.members {
			st := s.Namespaces[m]
			st.ReleasedAt = stampOf(now)
			st.Deadline = deadline
			switch {
			case expired:
				c.metrics.deadlineRelease.WithLabelValues(m).Set(float64(now.Unix()))
				c.log.Warn("released at Hold expiry", "namespace", m)
			case deadline:
				c.metrics.deadlineRelease.WithLabelValues(m).Set(float64(now.Unix()))
				c.log.Warn("released on the 30 min deadline", "namespace", m)
			default:
				c.log.Info("released", "namespace", m)
			}
		}
		released += len(u.members)
	}

	s.Queue = [][]string{}
	done = true
	for _, u := range plan {
		if !c.unitReleased(u) {
			s.Queue = append(s.Queue, u.members)
			done = false
		}
	}
	for _, st := range s.Namespaces {
		if st.ReadyAt.IsZero() && (st.ReleasedAt.IsZero() || now.Sub(st.ReleasedAt.Time) < readyGrace) {
			done = false
		}
	}
	return done, limited, readied
}
