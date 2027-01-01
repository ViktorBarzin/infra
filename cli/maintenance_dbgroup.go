package main

import (
	"context"
	"slices"
)

// Database groups in the window verbs (spec 005 db.group,
// move.stopped-writer). The walk (mtDBGroups) names each group's owner in
// mtApp.DBOwner and lists the rest of the group in the owner's
// mtApp.Stops. The owner's steps act for the whole group: sablier-off,
// suspend-cronjobs and scale-down before the copy, copy-db and restore-db
// for every database of the group, and cleanup-app, which starts every
// Deployment of the group again. A member runs its own Secret copies,
// volume and bucket copies and Twin only. Start order puts the owner first,
// so end's reverse order brings every member's Twin down before the
// owner's restore-db.

// mtGroupDB is one database of a group with the Moved app whose Twin names
// it. copyDB and restoreDB read that app's Secret and run their job pod in
// its namespace.
type mtGroupDB struct {
	App mtApp
	DB  mtDatabase
}

// groupMembers are the other Moved apps of the group app owns, in start
// order. An app that owns no group has none.
func (s *mtSession) groupMembers(app mtApp) []mtApp {
	var out []mtApp
	for _, m := range s.moved {
		if m.key() != app.key() && slices.Contains(app.Stops, m.key()) {
			out = append(out, m)
		}
	}
	return out
}

// groupDatabases are the databases app copies and restores: for a group's
// owner every database of the group once, its own Twin's first; for any
// other app its own Twin's.
func (s *mtSession) groupDatabases(app mtApp) []mtGroupDB {
	var out []mtGroupDB
	seen := map[string]bool{}
	for _, a := range append([]mtApp{app}, s.groupMembers(app)...) {
		for _, db := range s.twins[a.key()].Databases {
			if !seen[db.Name] {
				seen[db.Name] = true
				out = append(out, mtGroupDB{App: a, DB: db})
			}
		}
	}
	return out
}

func mtGroupDBList(g []mtGroupDB) []mtDatabase {
	out := make([]mtDatabase, 0, len(g))
	for _, x := range g {
		out = append(out, x.DB)
	}
	return out
}

// groupCronJobs are the CronJobs app suspends: its Twin's and, on an
// owner, its members', as references from app's namespace.
func (s *mtSession) groupCronJobs(app mtApp) []string {
	var out []string
	for _, a := range append([]mtApp{app}, s.groupMembers(app)...) {
		for _, cj := range s.twins[a.key()].CronJobs {
			if ref := mtRefFrom(app.Namespace, a.Namespace, cj); !slices.Contains(out, ref) {
				out = append(out, ref)
			}
		}
	}
	return out
}

// mtNamed is one object by namespace and name.
type mtNamed struct{ ns, name string }

// secretCopiesOf are the Secret copies app's cleanup deletes. A member's
// stay until the owner's cleanup: members in one namespace share Secrets,
// and the owner's Twin and restore read the copies after a member is back.
func (s *mtSession) secretCopiesOf(app mtApp) []mtNamed {
	if app.dbMember() {
		return nil
	}
	var out []mtNamed
	for _, a := range append([]mtApp{app}, s.groupMembers(app)...) {
		for _, c := range s.twins[a.key()].SecretCopies {
			if n := (mtNamed{a.Namespace, c.Name}); !slices.Contains(out, n) {
				out = append(out, n)
			}
		}
	}
	return out
}

// jobObjects are the job pods named prefix-<db> and the job Secrets of
// app's databases, each in the namespace its job runs in.
func (s *mtSession) jobObjects(app mtApp, prefix string) (pods, secrets []mtNamed) {
	for _, g := range s.groupDatabases(app) {
		pods = append(pods, mtNamed{g.App.Namespace, mtPodName(prefix, g.DB.Name)})
		secrets = append(secrets, mtNamed{g.App.Namespace, mtDBSecretName(g.DB)})
	}
	return pods, secrets
}

// allAbsent says every object is gone.
func (s *mtSession) allAbsent(ctx context.Context, resource string, objs []mtNamed) (bool, error) {
	for _, o := range objs {
		if gone, err := s.absent(ctx, o.ns, resource, o.name); err != nil || !gone {
			return false, err
		}
	}
	return true, nil
}

// deleteNamed deletes each object, a missing one included.
func (s *mtSession) deleteNamed(ctx context.Context, resource string, objs []mtNamed) error {
	for _, o := range objs {
		if err := s.deleteAll(ctx, o.ns, resource, o.name); err != nil {
			return err
		}
	}
	return nil
}

// stopsAt says every Deployment of app's Stops runs 0 replicas.
func (s *mtSession) stopsAt0(ctx context.Context, app mtApp) (bool, error) {
	for _, ref := range app.Stops {
		ns, name := mtRefIn(app.Namespace, ref)
		if ok, err := s.deploymentAt(ctx, ns, name, 0); err != nil || !ok {
			return false, err
		}
	}
	return true, nil
}

// sablierOffDone says neither app nor any Deployment of its Stops is left
// to Sablier.
func (s *mtSession) sablierOffDone(ctx context.Context, app mtApp) (bool, error) {
	for _, ref := range append([]string{app.key()}, app.Stops...) {
		ns, name := mtRefIn(app.Namespace, ref)
		d, err := s.deployment(ctx, ns, name)
		if err != nil {
			return false, err
		}
		if d.Labels[mtSablierEnable] == "true" {
			return false, nil
		}
	}
	return true, nil
}

// sablierOff records and turns off Sablier on app and its Stops. Each is
// recorded before its patch, so a run that stops between the two records
// it again and patches it.
func (s *mtSession) sablierOff(ctx context.Context, app mtApp) error {
	key := app.key()
	for _, ref := range append([]string{key}, app.Stops...) {
		ns, name := mtRefIn(app.Namespace, ref)
		d, err := s.deployment(ctx, ns, name)
		if err != nil {
			return err
		}
		if d.Labels[mtSablierEnable] != "true" {
			continue
		}
		if err := s.updateApp(ctx, key, func(a *mtAppState) {
			if ref == key {
				a.Sablier = true
			} else if !slices.Contains(a.StoppedSablier, ref) {
				a.StoppedSablier = append(a.StoppedSablier, ref)
			}
		}); err != nil {
			return err
		}
		if err := s.env.Kube.Patch(ctx, ns, "deployments", name, mtLabelPatch(mtSablierEnable, "false")); err != nil {
			return err
		}
	}
	return nil
}

// stopsRecorded reads the replicas of app's Stops once, for the state.
func (s *mtSession) stopsRecorded(ctx context.Context, app mtApp) (map[string]int32, error) {
	out := map[string]int32{}
	for _, ref := range app.Stops {
		ns, name := mtRefIn(app.Namespace, ref)
		d, err := s.deployment(ctx, ns, name)
		if err != nil {
			return nil, err
		}
		out[ref] = mtSpecReplicas(d)
	}
	return out, nil
}
