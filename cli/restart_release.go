package main

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"
)

// `homelab restart release`: wait for group 1, then remove the hold from
// groups 2, 3 and 4 in batches that each wait for Ready. The operator
// gives each workload its recorded count back.

type rsReleaseOpts struct {
	Namespaces []string
	Force      bool
	DryRun     bool
}

// rsBatch is namespaces released together.
type rsBatch struct {
	Group      rsGroup
	Namespaces []rsNamespace
}

func (b rsBatch) names() []string {
	var out []string
	for _, n := range b.Namespaces {
		out = append(out, n.Name)
	}
	return out
}

func (b rsBatch) count() int {
	n := 0
	for _, ns := range b.Namespaces {
		n += len(ns.Workloads)
	}
	return n
}

func (b rsBatch) line(i, of int) string {
	return fmt.Sprintf("[%d/%d] %s: %s (%d workloads)", i+1, of, b.Group, strings.Join(b.names(), ", "), b.count())
}

// rsBatches orders namespaces for release (release.order): by group, then
// by name with forgejo first, packed greedily into batches of at most
// rsBatchMax workloads. A namespace over rsBatchMax is a batch alone, and
// uptime-kuma is the last batch. A held namespace in group 1 comes first;
// one with no group comes after group 4.
func rsBatches(nss []rsNamespace) []rsBatch {
	byGroup := map[rsGroup][]rsNamespace{}
	var last []rsNamespace
	for _, n := range nss {
		if n.Name == rsLastRelease {
			last = append(last, n)
			continue
		}
		byGroup[n.Group] = append(byGroup[n.Group], n)
	}
	var out []rsBatch
	for _, g := range []rsGroup{rsCritical, rsMustHave, rsUserFacing, rsNiceToHave, rsNoGroup} {
		list := byGroup[g]
		sort.Slice(list, func(i, j int) bool {
			fi, fj := list[i].Name == rsFirstRelease, list[j].Name == rsFirstRelease
			if fi != fj {
				return fi
			}
			return list[i].Name < list[j].Name
		})
		cur := rsBatch{Group: g}
		flush := func() {
			if len(cur.Namespaces) > 0 {
				out = append(out, cur)
				cur = rsBatch{Group: g}
			}
		}
		for _, n := range list {
			size := len(n.Workloads)
			if size > rsBatchMax {
				flush()
				out = append(out, rsBatch{Group: g, Namespaces: []rsNamespace{n}})
				continue
			}
			if cur.count()+size > rsBatchMax {
				flush()
			}
			cur.Namespaces = append(cur.Namespaces, n)
		}
		flush()
	}
	for _, n := range last {
		out = append(out, rsBatch{Group: n.Group, Namespaces: []rsNamespace{n}})
	}
	return out
}

// rsReleaseTargets picks the held namespaces release acts on: every held
// namespace, or the named ones that are still held (release.resumable).
// A named namespace is refused as hold refuses it (cli.namespace).
func rsReleaseTargets(st rsState, names []string) (held []rsNamespace, refusals []string) {
	if len(names) == 0 {
		for _, n := range st.Namespaces {
			if n.Held {
				held = append(held, n)
			}
		}
		return held, nil
	}
	named, refusals := rsTargets(st, names)
	for _, n := range named {
		if n.Held {
			held = append(held, n)
		}
	}
	return held, refusals
}

// rsNotReady lists the Deployments and StatefulSets of the named
// namespaces that are not Ready (release.wait).
func rsNotReady(st rsState, names map[string]bool) []rsWorkload {
	var out []rsWorkload
	for _, w := range st.workloads(names) {
		if w.waited() && !w.ready() {
			out = append(out, w)
		}
	}
	return out
}

func rsRelease(ctx context.Context, env rsEnv, o rsReleaseOpts) error {
	out := env.Out
	gateStart := env.Now()
	var st rsState
	var err error
	if o.DryRun {
		st, err = rsRead(ctx, env.Kube)
	} else if st, err = rsReadRetrying(ctx, env, rsGateTimeout); err != nil {
		// Started as soon as the devvm is back, the API server may not answer yet.
		err = fmt.Errorf("%w; released nothing", err)
	}
	if err != nil {
		return err
	}
	held, refusals := rsReleaseTargets(st, o.Namespaces)
	if len(refusals) > 0 {
		fmt.Fprintf(out, "Release refused (%d):\n", len(refusals))
		for _, r := range refusals {
			fmt.Fprintf(out, "  %s\n", r)
		}
		return fmt.Errorf("refused: %d problem(s)", len(refusals))
	}
	if len(held) == 0 {
		fmt.Fprintln(out, "Nothing is held.")
		if !o.DryRun {
			return nil
		}
		held, _ = rsTargets(st, o.Namespaces)
		fmt.Fprintln(out, "The plan below is for a release after `homelab restart hold`.")
	}
	if o.DryRun {
		return rsReleaseDryRun(ctx, env, o, held)
	}

	if o.Force {
		fmt.Fprintln(out, "--force: skipping the group 1 checks.")
	} else if err := rsWaitGate(ctx, env, gateStart); err != nil {
		return err
	}
	// The gate can take 30 min, and a hold can end meanwhile.
	if st, err = rsReadRetrying(ctx, env, rsRetryFor); err != nil {
		return fmt.Errorf("%w; released nothing", err)
	}
	if held, _ = rsReleaseTargets(st, o.Namespaces); len(held) == 0 {
		fmt.Fprintln(out, "Nothing is held.")
		return nil
	}

	start := env.Now()
	batches := rsBatches(held)
	released := map[string]bool{}
	var stillHeld []string  // "namespace X: why", a hold release could not remove
	var missed []rsWorkload // not Ready when their batch's wait ended
	for i, b := range batches {
		fmt.Fprint(out, b.line(i, len(batches))+" ")
		var cleared []rsNamespace
		var failed []string
		for _, n := range b.Namespaces {
			if err := rsClearHold(ctx, env, n.Name); err != nil {
				if ctx.Err() != nil {
					fmt.Fprintln(out)
					return ctx.Err()
				}
				failed = append(failed, fmt.Sprintf("namespace %s: %v", n.Name, err))
				continue
			}
			released[n.Name] = true
			cleared = append(cleared, n)
		}
		stillHeld = append(stillHeld, failed...)
		if len(cleared) == 0 {
			fmt.Fprintln(out, "released nothing:")
		} else {
			names := rsNameSet(cleared)
			t0 := env.Now()
			// Until a read answers, each workload is as the last read saw it: held.
			left := rsNotReady(st, names)
			var readErr error
			ok, err := rsWait(ctx, env, rsBatchTimeout, func(ctx context.Context) bool {
				st, err := rsRead(ctx, env.Kube)
				if readErr = err; err != nil {
					return false
				}
				left = rsNotReady(st, names)
				return len(left) == 0
			})
			if err != nil {
				fmt.Fprintln(out)
				return err
			}
			if ok {
				fmt.Fprintf(out, "Ready in %d s\n", rsSeconds(env.Now().Sub(t0)))
			} else {
				fmt.Fprintf(out, "not Ready after %d s:\n", rsSeconds(env.Now().Sub(t0)))
				for _, w := range left {
					fmt.Fprintf(out, "    %s: %s\n", w, w.readiness())
				}
				if readErr != nil {
					fmt.Fprintf(out, "    The last read failed: %v\n", readErr)
				}
				missed = append(missed, left...)
			}
		}
		for _, f := range failed {
			fmt.Fprintf(out, "    Hold not removed from %s\n", f)
		}
	}

	// release.summary: a workload that missed its batch's wait may be Ready
	// now. When the cluster cannot be read, each batch's own wait stands.
	left := missed
	final, err := rsReadRetrying(ctx, env, rsRetryFor)
	if err == nil {
		left = rsNotReady(final, released)
	} else if ctx.Err() != nil {
		return err
	}
	fmt.Fprintf(out, "Released %s in %s in %s.\n", rsPlural(len(released), "namespace", "namespaces"),
		rsPlural(len(batches), "batch", "batches"), rsShortDuration(env.Now().Sub(start)))
	if err != nil {
		fmt.Fprintf(out, "The last check failed: %v. Ready below is as each batch's wait left it.\n", err)
	}
	var problems []string
	switch {
	case len(left) > 0:
		fmt.Fprintf(out, "Not Ready (%d):\n", len(left))
		for _, w := range left {
			fmt.Fprintf(out, "  %s: %s\n", w, w.readiness())
		}
		problems = append(problems, fmt.Sprintf("%d workload(s) not Ready", len(left)))
	case len(released) > 0:
		fmt.Fprintln(out, "Every released workload is Ready.")
	}
	if len(stillHeld) > 0 {
		fmt.Fprintf(out, "Still held (%d). Run release again, or the hold ends by itself at its end time:\n", len(stillHeld))
		for _, h := range stillHeld {
			fmt.Fprintf(out, "  %s\n", h)
		}
		problems = append(problems, fmt.Sprintf("%d namespace(s) still held", len(stillHeld)))
	}
	if len(problems) > 0 {
		return errors.New(strings.Join(problems, "; "))
	}
	return nil
}

// rsReadRetrying reads the cluster. While the read fails it tries again
// every rsPollEvery for up to timeout, and prints the error once a minute.
func rsReadRetrying(ctx context.Context, env rsEnv, timeout time.Duration) (rsState, error) {
	start := env.Now()
	var st rsState
	var readErr error
	var lastAt time.Time
	ok, err := rsWait(ctx, env, timeout, func(ctx context.Context) bool {
		if st, readErr = rsRead(ctx, env.Kube); readErr == nil {
			return true
		}
		if lastAt.IsZero() || env.Now().Sub(lastAt) >= rsReportEvery {
			fmt.Fprintf(env.Out, "  %d s: cannot read the cluster: %v\n", rsSeconds(env.Now().Sub(start)), readErr)
			lastAt = env.Now()
		}
		return false
	})
	switch {
	case err != nil:
		return rsState{}, err
	case !ok:
		return rsState{}, fmt.Errorf("cannot read the cluster after %s: %w", timeout, readErr)
	}
	return st, nil
}

// rsClearHold removes the hold from a namespace. While the write fails it
// tries again every rsPollEvery for up to rsRetryFor.
func rsClearHold(ctx context.Context, env rsEnv, ns string) error {
	var last error
	ok, err := rsWait(ctx, env, rsRetryFor, func(ctx context.Context) bool {
		last = env.Kube.ClearHold(ctx, ns)
		return last == nil
	})
	switch {
	case err != nil:
		return err
	case !ok:
		return fmt.Errorf("tried for %s: %w", rsRetryFor, last)
	}
	return nil
}

// rsReleaseDryRun prints the fstrim finds, the group 1 checks and each
// batch in order, and changes nothing (cli.dry-run).
func rsReleaseDryRun(ctx context.Context, env rsEnv, o rsReleaseOpts, held []rsNamespace) error {
	out := env.Out
	fmt.Fprintln(out, "Dry run: changes nothing.")
	if o.Force {
		fmt.Fprintln(out, "--force: release would skip the stuck fstrim search and the group 1 checks.")
	} else {
		fmt.Fprintln(out, "Release first looks on each node for a stuck fstrim:")
		rsSweepTrims(ctx, env, false, nil)
		fmt.Fprintf(out, "Then it waits up to %s until these group 1 checks pass. Now:\n", rsGateTimeout)
		rsPrintChecks(out, "  ", rsGate(ctx, env.Kube))
	}
	if len(held) == 0 {
		fmt.Fprintln(out, "No namespace is in groups 2 to 4, so there is nothing to release.")
		return nil
	}
	batches := rsBatches(held)
	fmt.Fprintf(out, "Then it removes %s from %s in %s, each waiting up to %s for Ready:\n",
		rsHoldKey, rsPlural(len(held), "namespace", "namespaces"), rsPlural(len(batches), "batch", "batches"), rsBatchTimeout)
	for i, b := range batches {
		fmt.Fprintln(out, b.line(i, len(batches)))
	}
	return nil
}

// rsWaitGate waits until the group 1 checks pass, up to rsGateTimeout
// after start, looking for stuck trims before each try (release.gate,
// release.fstrim). start is when release began to wait for the API server.
func rsWaitGate(ctx context.Context, env rsEnv, start time.Time) error {
	out := env.Out
	timeout := max(rsGateTimeout-env.Now().Sub(start), 0)
	fmt.Fprintf(out, "Waiting up to %s for the group 1 checks.\n", timeout.Truncate(time.Second))
	var failing []rsCheck
	lastReport, lastAt := "", time.Time{}
	skipped := map[string]bool{}
	ok, err := rsWait(ctx, env, timeout, func(ctx context.Context) bool {
		rsSweepTrims(ctx, env, true, skipped)
		failing = rsFailing(rsGate(ctx, env.Kube))
		if len(failing) == 0 {
			return true
		}
		var b strings.Builder
		rsPrintChecks(&b, "    ", failing)
		if b.String() != lastReport || env.Now().Sub(lastAt) >= rsReportEvery {
			fmt.Fprintf(out, "  %d s: %s failing:\n%s", rsSeconds(env.Now().Sub(start)), rsPlural(len(failing), "check", "checks"), b.String())
			lastReport, lastAt = b.String(), env.Now()
		}
		return false
	})
	if err != nil {
		return err
	}
	if !ok {
		fmt.Fprintf(out, "Group 1 is not healthy after %s. Released nothing. Failing:\n", rsGateTimeout)
		rsPrintChecks(out, "  ", failing)
		return fmt.Errorf("group 1 is not healthy after %s (%s); released nothing", rsGateTimeout, rsCheckNames(failing))
	}
	fmt.Fprintf(out, "Group 1 is healthy after %s.\n", rsShortDuration(env.Now().Sub(start)))
	return nil
}

// rsSweepTrims looks on each node for an fstrim that has run over
// rsTrimMaxAge seconds on a path that is not a mount point, and kills it
// with kill -9; with kill false it only prints what it would kill
// (release.fstrim). pgrep -x matches the process name, so the ssh shell
// that runs the search does not match itself. A node it cannot reach is
// printed and skipped, once per run when skipped is not nil.
func rsSweepTrims(ctx context.Context, env rsEnv, kill bool, skipped map[string]bool) {
	out := env.Out
	nodes, err := rsNodes(ctx, env.Kube)
	if err != nil {
		fmt.Fprintf(out, "fstrim: cannot list the nodes: %v\n", err)
		return
	}
	found := 0
	for _, n := range nodes {
		if n.IP == "" {
			fmt.Fprintf(out, "fstrim: node %s has no InternalIP, skipped\n", n.Name)
			continue
		}
		node := env.Node(n.IP)
		pids, err := node.Run(ctx, "pgrep", "-x", "fstrim")
		if err != nil {
			if rsExitCode(err) != 1 { // pgrep exits 1 when nothing matches
				rsNodeSkipped(env, n, err, skipped)
			}
			continue
		}
		for _, pid := range strings.Fields(pids) {
			ps, err := node.Run(ctx, "ps", "-o", "etimes=,args=", "-p", pid)
			if err != nil {
				continue // it ended
			}
			f := strings.Fields(ps)
			if len(f) < 2 {
				continue
			}
			age, err := strconv.Atoi(f[0])
			if err != nil || age <= rsTrimMaxAge {
				continue
			}
			// The stuck trim is `fstrim -v <staging path>`. The weekly
			// fstrim.service ends in an option, so it is never a target.
			path := f[len(f)-1]
			if !strings.HasPrefix(path, "/") {
				continue
			}
			// mountpoint exits 32 for a directory that is not a mount point,
			// and 1 for a missing path or any other failure.
			_, err = node.Run(ctx, "mountpoint", "-q", path)
			if rsUnreachable(err) {
				rsNodeSkipped(env, n, err, skipped)
				break
			}
			if rsExitCode(err) != 32 {
				continue
			}
			found++
			where := fmt.Sprintf("PID %s on node %s (%s), path %s, running %d s", pid, n.Name, n.IP, path, age)
			if !kill {
				fmt.Fprintln(out, "fstrim: would kill "+where)
				continue
			}
			if _, err := node.Run(ctx, "kill", "-9", pid); err != nil {
				fmt.Fprintf(out, "fstrim: could not kill %s: %v\n", where, err)
				continue
			}
			fmt.Fprintln(out, "fstrim: killed "+where)
		}
	}
	if !kill && found == 0 {
		fmt.Fprintf(out, "fstrim: none stuck on %s\n", rsPlural(len(nodes), "node", "nodes"))
	}
}

func rsUnreachable(err error) bool {
	var un *mtNodeUnreachable
	return errors.As(err, &un)
}

func rsNodeSkipped(env rsEnv, n rsNodeAddr, err error, skipped map[string]bool) {
	if skipped != nil {
		if skipped[n.Name] {
			return
		}
		skipped[n.Name] = true
	}
	var un *mtNodeUnreachable
	if errors.As(err, &un) {
		fmt.Fprintf(env.Out, "fstrim: node %s (%s) is unreachable, skipped: %v\n", n.Name, n.IP, un.Unwrap())
		return
	}
	fmt.Fprintf(env.Out, "fstrim: node %s (%s): %v, skipped\n", n.Name, n.IP, err)
}
