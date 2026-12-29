package main

import (
	"context"
	"fmt"
	"sort"
	"strings"
	"time"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
)

const resultReleased = "released"

// parseNamespaces reads the trigger's namespaces key: names separated by
// newlines or commas. Empty means every target (rehearsal.trigger).
func parseNamespaces(v string) []string {
	seen := map[string]bool{}
	var out []string
	for _, f := range strings.FieldsFunc(v, func(r rune) bool { return r == ',' || r == '\n' || r == '\r' }) {
		if n := strings.TrimSpace(f); n != "" && !seen[n] {
			seen[n] = true
			out = append(out, n)
		}
	}
	sort.Strings(out)
	return out
}

// rehearsalStep reads the trigger ConfigMap. While idle it starts a
// Rehearsal, or refuses one during a maintenance window
// (rehearsal.window) or for a namespace that is not held. A trigger that
// arrives during a Cold start's Hold is refused; the trigger of a running
// Rehearsal is its own and stays until the Rehearsal ends.
func (c *Controller) rehearsalStep(ctx context.Context, now time.Time) {
	cm, err := c.kube.CoreV1().ConfigMaps(c.namespace).Get(ctx, cmRehearsal, metav1.GetOptions{})
	if apierrors.IsNotFound(err) {
		return
	}
	if err != nil {
		c.log.Warn("read rehearsal trigger", "err", err)
		return
	}
	if r := c.state.Rehearsal; r != nil && !r.EndedAt.IsZero() && r.TriggerUID == string(cm.UID) {
		// This Rehearsal already ended and its trigger delete failed: delete
		// it again instead of starting a second Rehearsal from it.
		c.deleteTrigger(ctx, cm.UID)
		return
	}
	requested := parseNamespaces(cm.Data["namespaces"])
	if c.state.Phase != phaseIdle {
		if c.state.Kind != kindRehearsal {
			c.refuseRehearsal(ctx, now, cm, requested, "refused: a Cold start's Hold is running")
		}
		return
	}
	deps, err := c.kube.AppsV1().Deployments("").List(ctx, metav1.ListOptions{})
	if err != nil {
		c.log.Warn("list deployments", "err", err)
		return
	}
	if tw := twins(deps.Items); len(tw) > 0 {
		c.refuseRehearsal(ctx, now, cm, requested, fmt.Sprintf("refused: a maintenance window is open (%d Twins labelled island-twin=true, first %s)", len(tw), tw[0]))
		return
	}
	nss, err := listNamespaces(ctx, c.kube)
	if err != nil {
		c.log.Warn("list namespaces", "err", err)
		return
	}
	all := heldTargets(nss)
	targets := all
	if len(requested) > 0 {
		targets = map[string]string{}
		for _, ns := range requested {
			g, ok := all[ns]
			if !ok {
				c.refuseRehearsal(ctx, now, cm, requested, fmt.Sprintf("refused: %s is not a namespace the controller holds (group 2 or 3, not p-*)", ns))
				return
			}
			targets[ns] = g
		}
	}
	if len(targets) == 0 {
		c.refuseRehearsal(ctx, now, cm, requested, "refused: no namespace to hold")
		return
	}
	names := make([]string, 0, len(targets))
	for ns := range targets {
		names = append(names, ns)
	}
	sort.Strings(names)
	c.log.Info("rehearsal started", "namespaces", len(names))
	c.beginHold(ctx, now, kindRehearsal, "rehearsal-"+stampOf(now).String(), now, targets,
		&Rehearsal{Namespaces: names, RequestedAt: stampOf(now), TriggerUID: string(cm.UID)})
}

// refuseRehearsal records a Rehearsal that never ran and deletes its trigger.
func (c *Controller) refuseRehearsal(ctx context.Context, now time.Time, trigger *corev1.ConfigMap, namespaces []string, reason string) {
	c.endRehearsal(ctx, now, &Rehearsal{Namespaces: namespaces, RequestedAt: stampOf(now), TriggerUID: string(trigger.UID)}, reason)
}

// endRehearsal records the result, deletes the trigger, then saves, so a
// crash in between finishes the Rehearsal again rather than starting a new
// one from a trigger left behind. A delete that fails is retried by
// rehearsalStep, which knows the trigger by the UID saved in the record.
func (c *Controller) endRehearsal(ctx context.Context, now time.Time, rec *Rehearsal, result string) {
	if rec.Namespaces == nil {
		rec.Namespaces = []string{}
	}
	rec.EndedAt = stampOf(now)
	rec.Result = result
	c.state.Rehearsal = rec
	c.log.Info("rehearsal ended", "result", result)
	c.deleteTrigger(ctx, types.UID(rec.TriggerUID))
	c.saveState(ctx, now)
}

// deleteTrigger deletes the trigger with this UID; a UID precondition keeps
// it from deleting a newer trigger.
func (c *Controller) deleteTrigger(ctx context.Context, uid types.UID) {
	opts := metav1.DeleteOptions{Preconditions: &metav1.Preconditions{UID: &uid}}
	err := c.kube.CoreV1().ConfigMaps(c.namespace).Delete(ctx, cmRehearsal, opts)
	if err != nil && !apierrors.IsNotFound(err) && !apierrors.IsConflict(err) {
		c.log.Warn("delete rehearsal trigger", "err", err)
	}
}
