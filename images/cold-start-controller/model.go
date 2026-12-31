package main

import (
	"encoding/json"
	"strings"
	"time"
)

// Names shared with stacks/cold-start-controller, the Kyverno priority
// policies, GoKubeDownscaler 1.4.4 and `homelab restart` (spec 014).
const (
	labelGroup          = "restart-group"
	groupCritical       = "1-critical"
	groupUserFacing     = "2-user-facing"
	groupNiceToHave     = "3-nice-to-have"
	annForceDowntime    = "downscaler/force-downtime"
	annOriginalReplicas = "downscaler/original-replicas"
	annHub              = "cold-start.viktorbarzin.me/hub"
	annWaitFor          = "dependency.kyverno.io/wait-for"
	labelIslandTwin     = "island-twin"
	taintOpportunistic  = "node-role.viktorbarzin.me/opportunistic"
	apiServerNamespace  = "kube-system"
	masterNode          = "k8s-master" // the Node and VM that run the API server
	apiServerPod        = "kube-apiserver-" + masterNode

	cmState     = "cold-start-state"
	cmGraph     = "cold-start-graph"
	cmRehearsal = "rehearsal"

	phaseIdle      = "idle"
	phaseHolding   = "holding"
	phaseReleasing = "releasing"

	kindColdStart = "cold-start"
	kindRehearsal = "rehearsal"
)

// Thresholds, each named by the requirement that sets it.
const (
	coldStartWindow   = 20 * time.Minute // detect.cold-start: VM uptime, API server age and how long the check runs
	detectEvery       = 30 * time.Second // detect.cold-start
	holdDuration      = 90 * time.Minute // hold.apply, hold.expiry
	infraGateDeadline = 30 * time.Minute // release.infra-gate
	depsDeadline      = 30 * time.Minute // release.deps, alert.deadline
	readyGrace        = 30 * time.Minute // a released namespace not Ready after this no longer keeps the Release open
	tickEvery         = 10 * time.Second // pace.signal, pace.budget
	paceWindow        = 30 * time.Second // pace.signal
	fsyncLimit        = 0.5              // pace.budget: seconds, etcd WAL fsync p99; at or over it the budget halves
	stallLimit        = 0.5              // pace.signal: seconds of full IO stall per second
	fsyncCalm         = 0.25             // pace.budget: at or over it the budget stops growing
	stallCalm         = 0.25             // pace.budget: over it the budget stops growing
	growEvery         = 30 * time.Second // pace.budget: the budget grows by at most 1 per this
	minReleaseEvery   = time.Minute      // pace.budget
	maxBudget         = 10               // pace.budget: most namespaces starting at once; growth stops here
	hubThreshold      = 20               // priority.hub
	graphEvery        = time.Hour        // graph.cache
	graphRetry        = 5 * time.Minute  // graph.cache: next try after a failed copy
)

// groupOf is a namespace's restart group. A namespace with no known label
// counts as critical (group.implicit) and is never held.
func groupOf(labels map[string]string) string {
	switch g := labels[labelGroup]; g {
	case groupUserFacing, groupNiceToHave, groupCritical:
		return g
	}
	return groupCritical
}

func held(group string) bool { return group == groupUserFacing || group == groupNiceToHave }

// Stamp is a time written as RFC 3339 UTC with whole seconds, or "" when zero.
type Stamp struct{ time.Time }

func stampOf(t time.Time) Stamp { return Stamp{t.UTC().Truncate(time.Second)} }

func (s Stamp) String() string {
	if s.IsZero() {
		return ""
	}
	return s.UTC().Format(time.RFC3339)
}

func parseStamp(v string) Stamp {
	t, err := time.Parse(time.RFC3339, strings.TrimSpace(v))
	if err != nil {
		return Stamp{}
	}
	return stampOf(t)
}

func (s Stamp) MarshalJSON() ([]byte, error) { return json.Marshal(s.String()) }

func (s *Stamp) UnmarshalJSON(b []byte) error {
	var v string
	if err := json.Unmarshal(b, &v); err != nil {
		return err
	}
	*s = parseStamp(v)
	return nil
}
