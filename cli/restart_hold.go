package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"
)

// `homelab restart hold`: annotate the namespaces of groups 2 and 3 so
// GoKubeDownscaler holds their workloads at 0 until a time, and wait until
// it has.

// rsKube is kubectl for the restart verbs: the reads, and the one write
// they make, the hold annotation on a namespace. The operator does all
// scaling.
type rsKube interface {
	mtKubeReader
	SetHold(ctx context.Context, namespace, value string) error
	ClearHold(ctx context.Context, namespace string) error
}

type rsKubectl struct{ mtKubectl }

func newRsKubectl() rsKubectl { return rsKubectl{mtKubectl{run: mtRunKubectl}} }

func rsSetHoldArgv(ns, value string) []string {
	return []string{"annotate", "namespace", ns, rsHoldKey + "=" + value, "--overwrite"}
}

func rsClearHoldArgv(ns string) []string {
	return []string{"annotate", "namespace", ns, rsHoldKey + "-"}
}

func (k rsKubectl) SetHold(ctx context.Context, ns, value string) error {
	_, err := k.capture(ctx, rsSetHoldArgv(ns, value), nil)
	return err
}

func (k rsKubectl) ClearHold(ctx context.Context, ns string) error {
	_, err := k.capture(ctx, rsClearHoldArgv(ns), nil)
	return err
}

// rsEnv is everything hold and release touch outside their own logic.
// Main builds it from the real adapters; tests build it from fakes.
type rsEnv struct {
	Kube rsKube
	// Node runs a command as root on the node at an IP, over ssh with sudo -n.
	Node  func(ip string) mtNode
	Now   func() time.Time
	Sleep func(ctx context.Context, d time.Duration) error
	Out   io.Writer
	// Claim takes the presence claim for ttl. Reclaim takes it again
	// quietly while the verb runs, so it holds after Dolt comes back
	// (cli.presence).
	Claim   func(label, purpose string, ttl time.Duration) error
	Unclaim func(label string) error
	Reclaim func(label, purpose string, ttl time.Duration)
}

func rsRealEnv(out io.Writer) rsEnv {
	p := newRsPresenceCLI(os.Getenv)
	return rsEnv{
		Kube:    newRsKubectl(),
		Node:    func(ip string) mtNode { return mtSSHNode{Target: rsNodeUser + "@" + ip} },
		Now:     time.Now,
		Sleep:   rsSleep,
		Out:     out,
		Claim:   p.Claim,
		Unclaim: p.Release,
		Reclaim: p.Reclaim,
	}
}

func rsSleep(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-t.C:
		return nil
	}
}

// rsWait calls cond now and every rsPollEvery after, until it is true or
// timeout has passed. cond handles its own read errors. The error is the
// context's, when the run is stopped.
func rsWait(ctx context.Context, env rsEnv, timeout time.Duration, cond func(context.Context) bool) (bool, error) {
	deadline := env.Now().Add(timeout)
	for {
		if cond(ctx) {
			return true, nil
		}
		if !env.Now().Before(deadline) {
			return false, nil
		}
		if err := env.Sleep(ctx, rsPollEvery); err != nil {
			return false, err
		}
	}
}

// rsTargets picks the namespaces hold acts on. With no names, every
// namespace in groups 2 and 3, refused while any namespace has no group
// (check.labels). With names, those only, each refused when it is group
// 1, Cloud, missing or has no group (cli.namespace).
func rsTargets(st rsState, names []string) (targets []rsNamespace, refusals []string) {
	if len(names) == 0 {
		for _, n := range st.Namespaces {
			if n.holdable() {
				targets = append(targets, n)
			}
		}
		return targets, rsLabelProblems(st)
	}
	seen := map[string]bool{}
	for _, name := range names {
		if seen[name] {
			continue
		}
		seen[name] = true
		n, ok := st.find(name)
		switch {
		case !ok:
			refusals = append(refusals, fmt.Sprintf("namespace %s does not exist", name))
		case n.refusal() != "":
			refusals = append(refusals, n.refusal())
		default:
			targets = append(targets, n)
		}
	}
	return targets, refusals
}

func rsNameSet(nss []rsNamespace) map[string]bool {
	out := map[string]bool{}
	for _, n := range nss {
		out[n.Name] = true
	}
	return out
}

// rsPrintByGroup prints the namespaces in group order, one entry per group.
func rsPrintByGroup(w io.Writer, nss []rsNamespace) {
	for g := rsNoGroup; g <= rsNiceToHave; g++ {
		words := []string{g.String() + ":"}
		for _, n := range nss {
			if n.Group == g {
				words = append(words, n.Name+",")
			}
		}
		if len(words) > 1 {
			words[len(words)-1] = strings.TrimSuffix(words[len(words)-1], ",")
			fmt.Fprint(w, rsWrapWords(words, "  ", 100))
		}
	}
}

// errRsRefused is a hold that annotated nothing (hold.window, a missing
// group, or a missing operator with nothing held), so auto-release is not
// armed (hold.auto).
var errRsRefused = errors.New("refused")

type rsHoldOpts struct {
	For        time.Duration
	Namespaces []string
	DryRun     bool
	// BeforeAnnotate runs once the refusal checks pass, before the first
	// annotation, with the hold's end time. hold --auto-release starts
	// quiet mode here, while Alertmanager, in group 2, still runs
	// (quiet.on).
	BeforeAnnotate func(ctx context.Context, until time.Time)
}

// rsHold sets the hold on each target namespace and waits until the
// operator has stopped their workloads (hold.annotate, hold.wait). While
// the operator is not Ready it only moves the end time of the targets
// already held, does not wait, and returns extended (hold.operator-down).
func rsHold(ctx context.Context, env rsEnv, o rsHoldOpts) (extended bool, err error) {
	out := env.Out
	st, err := rsRead(ctx, env.Kube)
	if err != nil {
		return false, err
	}
	targets, refusals := rsTargets(st, o.Namespaces)
	window := st.windowProblem()
	op := rsOperatorCheck(ctx, env.Kube)
	var unheld []rsNamespace
	if !op.OK {
		var held []rsNamespace
		for _, n := range targets {
			if n.Held {
				held = append(held, n)
			} else {
				unheld = append(unheld, n)
			}
		}
		if len(refusals) > 0 || window != "" || len(held) == 0 {
			refusals = append(refusals, "the operator is not Ready: "+op.Detail)
		} else {
			extended, targets = true, held
		}
	}
	if window != "" {
		refusals = append(refusals, window)
	}
	until := env.Now().UTC().Add(o.For).Truncate(time.Second)
	value := rsHoldPrefix + until.Format(time.RFC3339)

	if o.DryRun {
		fmt.Fprintln(out, "Dry run: changes nothing.")
	}
	if extended {
		fmt.Fprintf(out, "The operator is not Ready (%s), so hold only moves the end time of namespaces already held and does not wait for workloads to stop.\n", op.Detail)
	}
	fmt.Fprintf(out, "Hold %s until %s, %s from now: %s=%q\n",
		rsPlural(len(targets), "namespace", "namespaces"), until.Format(time.RFC3339), o.For, rsHoldKey, value)
	rsPrintByGroup(out, targets)
	var toStop, held, atZero int
	for _, w := range st.workloads(rsNameSet(targets)) {
		switch {
		case !w.stopped():
			toStop++
		case w.HasRecord:
			held++
		default:
			atZero++
		}
	}
	fmt.Fprintf(out, "Workloads: %d to stop, %d already held, %d already at 0 or suspended with no record, which stay so.\n", toStop, held, atZero)

	if len(refusals) > 0 {
		fmt.Fprintf(out, "Hold refused (%d):\n", len(refusals))
		for _, r := range refusals {
			fmt.Fprintf(out, "  %s\n", r)
		}
		if len(o.Namespaces) > 0 {
			return false, fmt.Errorf("%w: %d problem(s)", errRsRefused, len(refusals))
		}
		return false, fmt.Errorf("%w: %d problem(s); `homelab restart check` lists them", errRsRefused, len(refusals))
	}
	if len(targets) == 0 {
		fmt.Fprintln(out, "No namespace is in groups 2 and 3, so there is nothing to hold.")
		return false, nil
	}
	var unheldErr error
	if len(unheld) > 0 {
		fmt.Fprintf(out, "Refused while the operator is not Ready, because they carry no hold (%d):\n", len(unheld))
		rsPrintByGroup(out, unheld)
		unheldErr = fmt.Errorf("%s not held: the operator is not Ready", rsPlural(len(unheld), "namespace", "namespaces"))
	}
	if o.DryRun {
		if !extended {
			fmt.Fprintf(out, "Then hold would wait up to %s until each Deployment and StatefulSet is at 0 and each CronJob is suspended.\n", rsHoldTimeout)
		}
		return extended, unheldErr
	}

	if o.BeforeAnnotate != nil {
		o.BeforeAnnotate(ctx, until)
	}
	for _, n := range targets {
		if err := env.Kube.SetHold(ctx, n.Name, value); err != nil {
			return extended, fmt.Errorf("annotate namespace %s: %w", n.Name, err)
		}
	}
	if extended {
		fmt.Fprintf(out, "Moved the end time of %s to %s.\n", rsPlural(len(targets), "namespace", "namespaces"), until.Format(time.RFC3339))
		return true, unheldErr
	}
	fmt.Fprintf(out, "Annotated %s. Waiting up to %s for the operator, which acts every 30 s.\n",
		rsPlural(len(targets), "namespace", "namespaces"), rsHoldTimeout)
	names := rsNameSet(targets)
	start := env.Now()
	var left []rsWorkload
	var readErr error
	lastLeft := -1
	ok, err := rsWait(ctx, env, rsHoldTimeout, func(ctx context.Context) bool {
		st, err := rsRead(ctx, env.Kube)
		if readErr = err; err != nil {
			return false
		}
		left = left[:0]
		for _, w := range st.workloads(names) {
			if !w.stopped() {
				left = append(left, w)
			}
		}
		if len(left) > 0 && len(left) != lastLeft {
			fmt.Fprintf(out, "  %d s: %d not stopped yet\n", rsSeconds(env.Now().Sub(start)), len(left))
			lastLeft = len(left)
		}
		return len(left) == 0
	})
	if err != nil {
		return false, err
	}
	if !ok {
		fmt.Fprintf(out, "Not stopped after %s (%d):\n", rsHoldTimeout, len(left))
		for _, w := range left {
			fmt.Fprintf(out, "  %s: %s\n", w, w.stopState())
		}
		if readErr != nil {
			fmt.Fprintf(out, "The last read failed: %v\n", readErr)
		}
		return false, fmt.Errorf("%d workload(s) not stopped after %s", len(left), rsHoldTimeout)
	}
	fmt.Fprintf(out, "Held after %d s: every Deployment and StatefulSet is at 0 and every CronJob is suspended, until %s.\n",
		rsSeconds(env.Now().Sub(start)), until.Format(time.RFC3339))
	return false, nil
}

// rsExitCode is the exit status of a command that failed on a node, or -1.
func rsExitCode(err error) int {
	var e interface{ ExitCode() int }
	if errors.As(err, &e) {
		return e.ExitCode()
	}
	return -1
}
