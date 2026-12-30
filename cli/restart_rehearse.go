package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
)

// `homelab restart rehearse` (spec 014, cli.rehearse, rehearsal.trigger):
// create the Rehearsal trigger, ConfigMap rehearsal in cold-start-controller,
// and follow cold-start-state until the controller records the end. The
// controller does the Hold and the Release, refuses a Rehearsal during a
// maintenance window (rehearsal.window) and deletes the trigger.

const (
	// rsRehearseTimeout is how long rehearse follows. The Hold ends by
	// itself 90 min after the Rehearsal starts (hold.expiry).
	rsRehearseTimeout = 2 * time.Hour
	// rsTakeWarn is when rehearse says the controller has not taken the
	// trigger yet.
	rsTakeWarn = 2 * time.Minute
	// rsGoneReads is how many reads in a row find the trigger gone with no
	// result before rehearse gives up. The controller writes the result
	// and deletes the trigger in two calls.
	rsGoneReads = 2
)

// rsKube is kubectl for the restart verbs: the reads, and the one write
// they make, the Rehearsal trigger.
type rsKube interface {
	mtKubeReader
	// CreateRehearsal creates the trigger with the namespaces, none for
	// every target, and returns its creationTimestamp.
	CreateRehearsal(ctx context.Context, namespaces []string) (time.Time, error)
}

type rsKubectl struct{ mtKubectl }

func newRsKubectl() rsKubectl { return rsKubectl{mtKubectl{run: mtRunKubectl, api: kubeLive}} }

func rsCreateRehearsalArgv(namespaces []string) []string {
	argv := []string{"create", "configmap", rsTriggerConfigMap, "-n", rsControllerNamespace, "-o", "json"}
	if len(namespaces) > 0 {
		argv = append(argv, "--from-literal=namespaces="+strings.Join(namespaces, ","))
	}
	return argv
}

func (k rsKubectl) CreateRehearsal(ctx context.Context, namespaces []string) (time.Time, error) {
	raw, err := k.capture(ctx, rsCreateRehearsalArgv(namespaces), nil)
	if err != nil {
		return time.Time{}, err
	}
	var cm corev1.ConfigMap
	if err := json.Unmarshal(raw, &cm); err != nil {
		return time.Time{}, fmt.Errorf("read the created ConfigMap: %w", err)
	}
	return cm.CreationTimestamp.UTC(), nil
}

// rsEnv is everything rehearse touches outside its own logic. Main builds
// it from the real adapters; tests build it from fakes.
type rsEnv struct {
	Kube  rsKube
	Now   func() time.Time
	Sleep func(ctx context.Context, d time.Duration) error
	Out   io.Writer
	// Claim takes the presence claim for ttl. Reclaim takes it again
	// quietly while the verb runs, so it holds after Dolt, which a full
	// Rehearsal holds, comes back.
	Claim   func(label, purpose string, ttl time.Duration) error
	Unclaim func(label string) error
	Reclaim func(label, purpose string, ttl time.Duration)
}

func rsRealEnv(out io.Writer) rsEnv {
	p := newRsPresenceCLI(os.Getenv)
	return rsEnv{
		Kube:    newRsKubectl(),
		Now:     time.Now,
		Sleep:   rsSleep,
		Out:     out,
		Claim:   p.Claim,
		Unclaim: p.Release,
		Reclaim: p.Reclaim,
	}
}

// rsRehearsalTargets checks the namespaces named with --namespace. It
// returns them without repeats, or why each is refused: one that does not
// exist, or that the controller never holds.
func rsRehearsalTargets(st rsState, names []string) (targets, refusals []string) {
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
			targets = append(targets, name)
		}
	}
	return targets, refusals
}

// ours says whether the state's Rehearsal is the one this run asked for:
// the controller records it at or after the trigger's creation.
func (st rsColdState) ours(created time.Time) bool {
	if st.Rehearsal == nil {
		return false
	}
	at, err := time.Parse(time.RFC3339, st.Rehearsal.RequestedAt)
	return err == nil && !at.Before(created)
}

// rsRehearseVerb is `homelab restart rehearse`: the read-only checks, then
// the trigger and the following under the presence claim, so a refused
// Rehearsal takes no claim.
func rsRehearseVerb(env rsEnv, names []string) error {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	targets, err := rsRehearseCheck(ctx, env, names)
	cancel()
	if err != nil {
		return fmt.Errorf("restart rehearse: %w", err)
	}
	return rsRunWrite("rehearse", env, func(ctx context.Context, env rsEnv) error {
		return rsRehearse(ctx, env, targets)
	})
}

// rsRehearseCheck runs every refusal check, writes nothing, and says what
// the Rehearsal holds. It returns the namespaces named, none for every
// target.
func rsRehearseCheck(ctx context.Context, env rsEnv, names []string) ([]string, error) {
	out := env.Out
	st, err := rsRead(ctx, env.Kube)
	if err != nil {
		return nil, err
	}
	targets, refusals := rsRehearsalTargets(st, names)
	cold, _, err := rsReadColdState(ctx, env.Kube)
	if err != nil {
		return nil, fmt.Errorf("read %s/%s: %w", rsControllerNamespace, rsStateConfigMap, err)
	}
	if cold.Phase != "" && cold.Phase != "idle" {
		what := "a Cold start"
		if cold.Kind == "rehearsal" {
			what = "a Rehearsal"
		}
		refusals = append(refusals, fmt.Sprintf("the Cold-start controller is %s %s; `homelab restart status` follows it", cold.Phase, what))
	}
	if c := rsControllerCheck(ctx, env.Kube); !c.OK {
		refusals = append(refusals, "the Cold-start controller is not Ready: "+c.Detail)
	}
	if _, err := env.Kube.Get(ctx, rsControllerNamespace, "configmaps", rsTriggerConfigMap); err == nil {
		refusals = append(refusals, fmt.Sprintf("ConfigMap %s/%s exists: a Rehearsal is already asked for; `homelab restart status` follows it", rsControllerNamespace, rsTriggerConfigMap))
	} else if !mtIsNotFound(err) {
		return nil, err
	}
	if len(refusals) > 0 {
		fmt.Fprintf(out, "Rehearsal refused (%d):\n", len(refusals))
		for _, r := range refusals {
			fmt.Fprintf(out, "  %s\n", r)
		}
		return nil, fmt.Errorf("%s", rsPlural(len(refusals), "problem", "problems"))
	}

	if len(targets) > 0 {
		fmt.Fprintf(out, "Rehearsal of %s: %s.\n", rsPlural(len(targets), "namespace", "namespaces"), strings.Join(targets, ", "))
	} else {
		n := 0
		for _, ns := range st.Namespaces {
			if ns.Group >= rsUserFacing && !rsCloudNamespace(ns.Name) {
				n++
			}
		}
		fmt.Fprintf(out, "Rehearsal of every namespace in groups 2 and 3, %s now.\n", rsPlural(n, "namespace", "namespaces"))
	}
	return targets, nil
}

// rsRehearse creates the trigger for the checked targets and follows the
// state to the end.
func rsRehearse(ctx context.Context, env rsEnv, targets []string) error {
	out := env.Out
	created, err := env.Kube.CreateRehearsal(ctx, targets)
	if err != nil {
		return fmt.Errorf("create ConfigMap %s/%s: %w", rsControllerNamespace, rsTriggerConfigMap, err)
	}
	fmt.Fprintf(out, "Created ConfigMap %s/%s at %s. The controller holds, then releases at the disk's pace; the Hold ends by itself 90 min after it starts.\n",
		rsControllerNamespace, rsTriggerConfigMap, created.Format(time.RFC3339))
	fmt.Fprintln(out, "Following cold-start-state. Stopping this stops only the following, not the Rehearsal.")

	err = rsFollowRehearsal(ctx, env, created)
	if errors.Is(err, context.Canceled) {
		fmt.Fprintln(out, "Stopped following. The Rehearsal goes on in the controller: `homelab restart status` shows it.")
	}
	return err
}

// rsFollowRehearsal reads the state every rsPollEvery and prints each
// change, until the controller records the end of this Rehearsal.
func rsFollowRehearsal(ctx context.Context, env rsEnv, created time.Time) error {
	out := env.Out
	start := env.Now()
	last, warned, gone := "", false, 0
	for {
		cold, _, stErr := rsReadColdState(ctx, env.Kube)
		_, trErr := env.Kube.Get(ctx, rsControllerNamespace, "configmaps", rsTriggerConfigMap)
		elapsed := rsShortDuration(env.Now().Sub(start))
		switch {
		case stErr != nil:
			if line := "cannot read the state: " + stErr.Error(); line != last {
				fmt.Fprintf(out, "  %s: %s\n", elapsed, line)
				last = line
			}
		case cold.ours(created) && cold.Rehearsal.EndedAt != "":
			r := cold.Rehearsal
			fmt.Fprintf(out, "  %s: %s\n", elapsed, cold.progress())
			fmt.Fprintf(out, "Rehearsal ended at %s: %s.\n", r.EndedAt, rsOr(r.Result, "no result recorded"))
			if r.Result != "released" {
				return fmt.Errorf("the controller ended the Rehearsal with %q", rsOr(r.Result, "no result"))
			}
			return nil
		case cold.ours(created):
			if line := cold.progress(); line != last {
				fmt.Fprintf(out, "  %s: %s\n", elapsed, line)
				last = line
			}
		case !warned && env.Now().Sub(start) >= rsTakeWarn && trErr == nil:
			fmt.Fprintf(out, "  %s: the controller has not taken the trigger yet; `kubectl -n %s logs deploy/%s` says why.\n",
				elapsed, rsControllerNamespace, rsControllerDeployment)
			warned = true
		}
		if mtIsNotFound(trErr) {
			gone++
			if gone >= rsGoneReads {
				return fmt.Errorf("ConfigMap %s/%s is gone and %s records no end for this Rehearsal", rsControllerNamespace, rsTriggerConfigMap, rsStateConfigMap)
			}
		} else {
			gone = 0
		}
		if env.Now().Sub(start) >= rsRehearseTimeout {
			return fmt.Errorf("no end recorded after %s; the Rehearsal may still run: `homelab restart status`", rsRehearseTimeout)
		}
		if err := env.Sleep(ctx, rsPollEvery); err != nil {
			return err
		}
	}
}
