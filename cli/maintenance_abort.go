package main

import (
	"context"
	"errors"
	"fmt"
)

// mtAbort undoes a started window (spec 005 abort.undo). In reverse start
// order, an app that has not reached copy-db is undone; an app at or past it
// runs end's per-app steps. Then end's window-wide steps run. The Sofia
// connectors come back first, as in end, so no moved host waits on a twin
// that is going away.
func mtAbort(ctx context.Context, env mtWindowEnv) error {
	s, err := mtOpenSession(ctx, env)
	var noRecord *mtNoRecordError
	if errors.As(err, &noRecord) {
		if err := env.Marker.Clear(ctx); err != nil {
			return err
		}
		fmt.Fprintln(env.Out, "The marker was set with no window record; cleared it.")
		return nil
	}
	if err != nil {
		return err
	}
	if s == nil {
		return mtFinishTail(ctx, env)
	}
	fmt.Fprintf(env.Out, "Aborting the maintenance window opened at %s.\n", s.windowID())
	if err := s.loadTwins(ctx); err != nil {
		return err
	}
	steps := []mtStep{s.connectorsBackStep()}
	for i := len(s.moved) - 1; i >= 0; i-- {
		app := s.moved[i]
		switch {
		case s.reached(app.key(), "cleanup-app"):
			// already back in Sofia
		case !s.reached(app.key(), "copy-db"):
			steps = append(steps, s.undoAppStep(app))
		default:
			steps = append(steps, s.endAppSteps(app)...)
		}
	}
	steps = append(steps, s.closeSteps()...)
	if err := mtRunSteps(ctx, steps, s.record(ctx), env.Out); err != nil {
		return err
	}
	fmt.Fprintln(env.Out, "Maintenance window aborted. The Precision is off.")
	return nil
}

// undoAppStep reverses the steps before copy-db: Secret copies, the
// suspended CronJobs, Sablier and the scale-down. Sofia still holds the
// app's data.
func (s *mtSession) undoAppStep(app mtApp) mtStep {
	tw := s.twins[app.key()]
	ns := app.Namespace
	jobPods := func() []string {
		var names []string
		for _, db := range tw.Databases {
			names = append(names, mtPodName("mt-job-copy-db", db.Name))
		}
		return names
	}
	return mtStep{
		Name: "undo-app", App: app.key(),
		Done: func(ctx context.Context) (bool, error) {
			for _, c := range tw.SecretCopies {
				if gone, err := s.absent(ctx, ns, "secrets", c.Name); err != nil || !gone {
					return false, err
				}
			}
			for _, p := range jobPods() {
				if gone, err := s.absent(ctx, ns, "pods", p); err != nil || !gone {
					return false, err
				}
			}
			for _, n := range mtDBSecretNames(tw) {
				if gone, err := s.absent(ctx, ns, "secrets", n); err != nil || !gone {
					return false, err
				}
			}
			return s.sofiaBack(ctx, app)
		},
		Run: func(ctx context.Context) error {
			if err := s.deleteAll(ctx, ns, "pods", jobPods()...); err != nil {
				return err
			}
			if err := s.deleteAll(ctx, ns, "secrets", mtDBSecretNames(tw)...); err != nil {
				return err
			}
			for _, c := range tw.SecretCopies {
				if err := s.deleteAll(ctx, ns, "secrets", c.Name); err != nil {
					return err
				}
			}
			return s.bringSofiaBack(ctx, app)
		},
	}
}
