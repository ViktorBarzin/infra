package main

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"slices"
	"sort"
	"strings"
	"text/tabwriter"
	"time"

	corev1 "k8s.io/api/core/v1"
)

// The Cold-start controller's state, ConfigMap cold-start-state in
// namespace cold-start-controller (spec 014, status.state). The controller
// writes every key as a string; the JSON keys are parsed here. A key that
// does not parse is named in Problems and the rest still shows.

type rsColdNamespace struct {
	Group      string `json:"group"`
	ReleasedAt string `json:"releasedAt"`
	ReadyAt    string `json:"readyAt"`
	Deadline   bool   `json:"deadline"`
}

type rsColdRehearsal struct {
	Namespaces  []string `json:"namespaces"`
	RequestedAt string   `json:"requestedAt"`
	EndedAt     string   `json:"endedAt"`
	Result      string   `json:"result"`
}

type rsColdState struct {
	Phase            string // idle, holding or releasing
	Kind             string // cold-start or rehearsal
	ColdStartKey     string
	ColdStartAt      string
	HoldAt           string
	HoldUntil        string
	InfraReadyAt     string
	ReleaseStartedAt string
	Budget           string
	UpdatedAt        string
	Namespaces       map[string]rsColdNamespace
	Queue            [][]string
	Rehearsal        *rsColdRehearsal
	Problems         []string
}

func rsParseColdState(data map[string]string) rsColdState {
	st := rsColdState{
		Phase: data["phase"], Kind: data["kind"], ColdStartKey: data["coldStartKey"], ColdStartAt: data["coldStartAt"],
		HoldAt: data["holdAt"], HoldUntil: data["holdUntil"], InfraReadyAt: data["infraReadyAt"],
		ReleaseStartedAt: data["releaseStartedAt"], Budget: data["budget"], UpdatedAt: data["updatedAt"],
	}
	parse := func(key string, into any) {
		v := strings.TrimSpace(data[key])
		if v == "" {
			return
		}
		if err := json.Unmarshal([]byte(v), into); err != nil {
			st.Problems = append(st.Problems, fmt.Sprintf("key %s does not parse: %v", key, err))
		}
	}
	parse("namespaces", &st.Namespaces)
	parse("queue", &st.Queue)
	parse("rehearsal", &st.Rehearsal)
	return st
}

// rsReadColdState reads the state. found is false while the controller has
// written none.
func rsReadColdState(ctx context.Context, kube mtKubeReader) (st rsColdState, found bool, err error) {
	cm, err := mtGetInto[corev1.ConfigMap](ctx, kube, rsControllerNamespace, "configmaps", rsStateConfigMap)
	if mtIsNotFound(err) {
		return st, false, nil
	}
	if err != nil {
		return st, false, err
	}
	return rsParseColdState(cm.Data), true, nil
}

// rsColdGroupCount is one group's progress in the state.
type rsColdGroupCount struct {
	Group                                   string
	Namespaces, Released, Ready, OnDeadline int
}

// groupCounts counts each group's namespaces, released, Ready and released
// on the 30 min deadline, groups in restart-group order.
func (st rsColdState) groupCounts() []rsColdGroupCount {
	by := map[string]*rsColdGroupCount{}
	for _, n := range st.Namespaces {
		c := by[n.Group]
		if c == nil {
			c = &rsColdGroupCount{Group: n.Group}
			by[n.Group] = c
		}
		c.Namespaces++
		if n.ReleasedAt != "" {
			c.Released++
		}
		if n.ReadyAt != "" {
			c.Ready++
		}
		if n.Deadline {
			c.OnDeadline++
		}
	}
	out := make([]rsColdGroupCount, 0, len(by))
	for _, c := range by {
		out = append(out, *c)
	}
	rank := func(g string) int {
		if i := slices.Index(rsGroupValues, g); i > 0 {
			return i
		}
		return len(rsGroupValues)
	}
	sort.Slice(out, func(i, j int) bool {
		if ri, rj := rank(out[i].Group), rank(out[j].Group); ri != rj {
			return ri < rj
		}
		return out[i].Group < out[j].Group
	})
	return out
}

// progress is one line of counts over every namespace in the state.
func (st rsColdState) progress() string {
	var released, ready, deadline int
	for _, n := range st.Namespaces {
		if n.ReleasedAt != "" {
			released++
		}
		if n.ReadyAt != "" {
			ready++
		}
		if n.Deadline {
			deadline++
		}
	}
	total := len(st.Namespaces)
	s := fmt.Sprintf("%s, released %d/%d, Ready %d/%d", rsOr(st.Phase, "no phase"), released, total, ready, total)
	if st.Budget != "" {
		s += ", budget " + st.Budget
	}
	if deadline > 0 {
		s += fmt.Sprintf(", %d on the deadline", deadline)
	}
	return s
}

// rsReadyGrace is the controller's readyGrace (images/cold-start-controller
// model.go): a released namespace not Ready after it no longer counts as in
// flight.
const rsReadyGrace = 30 * time.Minute

// inFlight counts the namespaces released and not yet Ready, each for at most
// rsReadyGrace after its release, as the controller's State.inFlight does.
// The budget caps this count (pace.budget).
func (st rsColdState) inFlight(now time.Time) int {
	n := 0
	for _, ns := range st.Namespaces {
		if ns.ReleasedAt == "" || ns.ReadyAt != "" {
			continue
		}
		if t, err := time.Parse(time.RFC3339, ns.ReleasedAt); err == nil && now.Sub(t) < rsReadyGrace {
			n++
		}
	}
	return n
}

// queueHead names the next release units, a unit's namespaces joined by
// "+" (release.cycles).
func (st rsColdState) queueHead(max int) string {
	if len(st.Queue) == 0 {
		return ""
	}
	var units []string
	for i, u := range st.Queue {
		if i == max {
			break
		}
		units = append(units, strings.Join(u, "+"))
	}
	s := strings.Join(units, ", ")
	if more := len(st.Queue) - len(units); more > 0 {
		s += fmt.Sprintf(" and %s", rsPlural(more, "more unit", "more units"))
	}
	return s
}

func rsOr(s, alt string) string {
	if s == "" {
		return alt
	}
	return s
}

// rsAt shows an RFC 3339 time with how long ago or how far off it is.
func rsAt(v string, now time.Time) string {
	t, err := time.Parse(time.RFC3339, v)
	if err != nil {
		return v
	}
	if t.After(now) {
		return fmt.Sprintf("%s (in %s)", t.UTC().Format(time.RFC3339), rsShortDuration(t.Sub(now)))
	}
	return fmt.Sprintf("%s (%s ago)", t.UTC().Format(time.RFC3339), rsShortDuration(now.Sub(t)))
}

// rsRenderColdState prints the controller's state (status.state).
func rsRenderColdState(w io.Writer, st rsColdState, now time.Time) error {
	var b strings.Builder
	fmt.Fprintf(&b, "Cold-start controller: %s\n", rsOr(st.Phase, "no phase recorded"))
	line := func(label, v string) {
		if v != "" {
			fmt.Fprintf(&b, "  %-22s %s\n", label+":", v)
		}
	}
	// Idle, the times are the last run's, and the Hold's end gets no
	// countdown: nothing is held.
	idle := st.Phase == "idle"
	run := "Cold start"
	if st.Kind == "rehearsal" {
		run = "Rehearsal"
	}
	switch {
	case st.ColdStartAt == "":
		line("Cold start", "none recorded")
	case idle:
		line("Last "+run, rsAt(st.ColdStartAt, now))
	default:
		line(run, rsAt(st.ColdStartAt, now))
	}
	line("Hold applied", rsAtOrEmpty(st.HoldAt, now))
	if idle {
		line("Hold ends", st.HoldUntil)
	} else {
		line("Hold ends", rsAtOrEmpty(st.HoldUntil, now))
	}
	line("Critical group Ready", rsAtOrEmpty(st.InfraReadyAt, now))
	line("Release began", rsAtOrEmpty(st.ReleaseStartedAt, now))
	if st.Budget != "" {
		line("Budget", st.Budget+" namespaces starting at once")
	}
	if st.Phase == "releasing" {
		line("In flight", fmt.Sprintf("%d released, not Ready, under 30 min", st.inFlight(now)))
	}
	if counts := st.groupCounts(); len(counts) > 0 {
		tab := tabwriter.NewWriter(&b, 0, 0, 2, ' ', 0)
		fmt.Fprintln(tab, "  GROUP\tNAMESPACES\tRELEASED\tREADY\tON DEADLINE")
		for _, c := range counts {
			fmt.Fprintf(tab, "  %s\t%d\t%d\t%d\t%d\n", rsOr(c.Group, "no group"), c.Namespaces, c.Released, c.Ready, c.OnDeadline)
		}
		if err := tab.Flush(); err != nil {
			return err
		}
	}
	line("Next", st.queueHead(5))
	if r := st.Rehearsal; r != nil {
		scope := "every namespace in groups 2 and 3"
		if len(r.Namespaces) > 0 {
			scope = strings.Join(r.Namespaces, ", ")
		}
		s := fmt.Sprintf("%s, asked %s", scope, rsAt(r.RequestedAt, now))
		if r.EndedAt != "" {
			s += fmt.Sprintf(", ended %s: %s", rsAt(r.EndedAt, now), rsOr(r.Result, "no result"))
		} else {
			s += ", running"
		}
		line("Rehearsal request", s)
	}
	line("Updated", rsAtOrEmpty(st.UpdatedAt, now))
	for _, p := range st.Problems {
		fmt.Fprintf(&b, "  WARNING: %s\n", p)
	}
	_, err := io.WriteString(w, b.String())
	return err
}

func rsAtOrEmpty(v string, now time.Time) string {
	if v == "" {
		return ""
	}
	return rsAt(v, now)
}
