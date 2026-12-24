package main

import (
	"context"
	"fmt"
	"io"
	"strings"
	"text/tabwriter"
	"time"
)

// The read verbs: `homelab restart check` and `homelab restart status`.
// Both take an mtKubeReader, which has no write method (check.read-only).

// rsCheckReport is what check found. Problems are what would stop a hold.
type rsCheckReport struct {
	State    rsState
	Operator rsCheck
	Problems []string
}

// rsRunCheck reads the groups and the operator (check.labels, check.operator).
func rsRunCheck(ctx context.Context, kube mtKubeReader) (rsCheckReport, error) {
	st, err := rsRead(ctx, kube)
	if err != nil {
		return rsCheckReport{}, err
	}
	rep := rsCheckReport{State: st, Operator: rsOperatorCheck(ctx, kube)}
	rep.Problems = rsLabelProblems(st)
	if !rep.Operator.OK {
		rep.Problems = append(rep.Problems, "the operator is not Ready: "+rep.Operator.Detail)
	}
	if p := st.windowProblem(); p != "" {
		rep.Problems = append(rep.Problems, p)
	}
	return rep, nil
}

// rsLabelProblems names each namespace with no group (check.labels).
func rsLabelProblems(st rsState) []string {
	var out []string
	for _, n := range st.Namespaces {
		if n.Problem != "" {
			out = append(out, fmt.Sprintf("namespace %s: %s", n.Name, n.Problem))
		}
	}
	return out
}

func restartCheckExit(rep rsCheckReport) error {
	if n := len(rep.Problems); n > 0 {
		return fmt.Errorf("restart check: %d problem(s) would stop a hold", n)
	}
	return nil
}

func rsPlural(n int, one, many string) string {
	if n == 1 {
		return fmt.Sprintf("%d %s", n, one)
	}
	return fmt.Sprintf("%d %s", n, many)
}

// rsRenderCheck prints each group with its namespaces and workload counts,
// then the operator and the problems.
func rsRenderCheck(w io.Writer, rep rsCheckReport) error {
	var b strings.Builder
	implicit := false
	for g := rsCritical; g <= rsNiceToHave; g++ {
		var items []string
		workloads := 0
		for _, n := range rep.State.Namespaces {
			if n.Group != g {
				continue
			}
			mark := ""
			if n.Implicit {
				mark, implicit = "*", true
			}
			items = append(items, fmt.Sprintf("%s%s %d", n.Name, mark, len(n.Workloads)))
			workloads += len(n.Workloads)
		}
		fmt.Fprintf(&b, "%s: %s, %s\n", g, rsPlural(len(items), "namespace", "namespaces"), rsPlural(workloads, "workload", "workloads"))
		b.WriteString(rsWrap(items, "  ", 100))
	}
	if implicit {
		b.WriteString("* group 1 with no label (group.implicit)\n")
	}
	b.WriteString("Workloads are Deployments, StatefulSets and CronJobs.\n\n")
	fmt.Fprintf(&b, "Operator: %s\n", rep.Operator.Detail)
	var held []string
	for _, n := range rep.State.Namespaces {
		if n.Held {
			held = append(held, n.Name)
		}
	}
	if len(held) > 0 {
		fmt.Fprintf(&b, "Held now: %s; see `homelab restart status`.\n", strings.Join(held, ", "))
	}
	if len(rep.Problems) == 0 {
		b.WriteString("No problems: hold may run.\n")
	} else {
		fmt.Fprintf(&b, "Problems (%d):\n", len(rep.Problems))
		for _, p := range rep.Problems {
			fmt.Fprintf(&b, "  %s\n", p)
		}
	}
	_, err := io.WriteString(w, b.String())
	return err
}

// rsStatus prints each held namespace with its end time, and each group's
// Ready and total Deployments and StatefulSets (status.show).
func rsStatus(ctx context.Context, kube mtKubeReader, now time.Time, w io.Writer) error {
	st, err := rsRead(ctx, kube)
	if err != nil {
		return err
	}
	var b strings.Builder
	tab := tabwriter.NewWriter(&b, 0, 0, 2, ' ', 0)
	var held []rsNamespace
	for _, n := range st.Namespaces {
		if n.Held {
			held = append(held, n)
		}
	}
	if len(held) == 0 {
		b.WriteString("Nothing is held.\n")
	} else {
		fmt.Fprintf(&b, "Held namespaces (%d):\n", len(held))
		for _, n := range held {
			fmt.Fprintf(tab, "  %s\t%s\t%s\n", n.Name, n.Group, rsHoldEnd(n.Hold, now))
		}
		if err := tab.Flush(); err != nil {
			return err
		}
	}
	b.WriteString("\n")
	fmt.Fprintln(tab, "GROUP\tNAMESPACES\tHELD\tREADY")
	for g := rsNoGroup; g <= rsNiceToHave; g++ {
		namespaces, nHeld, ready, total := 0, 0, 0, 0
		for _, n := range st.Namespaces {
			if n.Group != g {
				continue
			}
			namespaces++
			if n.Held {
				nHeld++
			}
			for _, wl := range n.Workloads {
				if !wl.waited() {
					continue
				}
				total++
				if wl.ready() {
					ready++
				}
			}
		}
		if g == rsNoGroup && namespaces == 0 {
			continue
		}
		fmt.Fprintf(tab, "%s\t%d\t%d\t%d/%d\n", g, namespaces, nHeld, ready, total)
	}
	if err := tab.Flush(); err != nil {
		return err
	}
	b.WriteString("READY counts Deployments and StatefulSets. One the operator still holds at 0 is not Ready.\n")
	_, err = io.WriteString(w, b.String())
	return err
}
