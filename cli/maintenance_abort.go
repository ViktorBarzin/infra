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
	if err := s.loadTwins(ctx); err != nil {
		return err
	}
	if d := s.win.Drill; d != nil {
		s.armDrill(ctx)
		// Noted first, so the closing note carries it to a rerun.
		s.drillFail(mtDrillAborted)
		if d.Batch == mtDrillTrial {
			fmt.Fprintf(env.Out, "Aborting the Twin trial opened at %s.\n", s.windowID())
			return s.closeTrial(ctx)
		}
		fmt.Fprintf(env.Out, "Aborting Drill batch %s opened at %s.\n", d.Batch, s.windowID())
	} else {
		fmt.Fprintf(env.Out, "Aborting the maintenance window opened at %s.\n", s.windowID())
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
	if s.win.Drill != nil {
		return s.drillVerdict()
	}
	return nil
}

// undoAppStep reverses the steps before copy-db: Secret copies, the
// suspended CronJobs, Sablier and the scale-down. Sofia still holds the
// app's data. A group member records no Sofia state, so it leaves its
// Deployment at 0 and its shared Secret copies in place; its owner, which
// comes after it, brings the whole group back (db.group).
func (s *mtSession) undoAppStep(app mtApp) mtStep {
	pods, jobSecrets := s.jobObjects(app, "mt-job-copy-db")
	secrets := append(jobSecrets, s.secretCopiesOf(app)...)
	return mtStep{
		Name: "undo-app", App: app.key(),
		Done: func(ctx context.Context) (bool, error) {
			if ok, err := s.allAbsent(ctx, "pods", pods); err != nil || !ok {
				return false, err
			}
			if ok, err := s.allAbsent(ctx, "secrets", secrets); err != nil || !ok {
				return false, err
			}
			return s.sofiaBack(ctx, app)
		},
		Run: func(ctx context.Context) error {
			if err := s.deleteNamed(ctx, "pods", pods); err != nil {
				return err
			}
			if err := s.deleteNamed(ctx, "secrets", secrets); err != nil {
				return err
			}
			return s.bringSofiaBack(ctx, app)
		},
	}
}
