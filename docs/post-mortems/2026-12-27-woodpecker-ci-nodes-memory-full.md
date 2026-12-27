# Infra CI stalled: Woodpecker step pods had no CI node with free memory

- Date: 2026-12-27
- Status: fixed 2026-12-27 15:45 UTC (`0bf2a77cc`, applied with `homelab tf apply woodpecker`)
- Severity: SEV2
- Issue: infra#351
- Affected: every Woodpecker pipeline on the cluster, infra applies above all, from about 12:30 to 15:46 UTC

## Summary

Woodpecker step pods may run only on nodes labelled
`woodpecker.viktorbarzin.me/ci-node=true`. Since 2026-12-10 (`bff75293d`)
those were k8s-node2 and k8s-node4. On 2026-12-27 both sat at 98-99% of
their memory requests, so the scheduler could not place a step pod: the
infra clone step requests 3Gi and the lightest step 1.5Gi. Pipelines queued
for more than three hours and pushes to master were not applied. k8s-node5
had about 16Gi of request headroom the whole time but was not a CI node.

No alert fired. A pace-check session found it and filed infra#351.

## Timeline (UTC)

| time | event |
|---|---|
| ~12:30 | first step pods unschedulable in `woodpecker` (`kube_pod_status_unschedulable`) |
| 12:46 | infra#351 filed: pipeline 6360's clone step Pending, 26 `FailedScheduling` events in 8 min |
| ~14:15 | k8s-node5 reboots (another session's node tuning); back schedulable with ~16Gi free |
| 14:51 | the issue fixer confirms node2 at 98% and node4 at 99% memory requests, node5 at 50% |
| 14:54 | the fixer commits the change on `fixer/351-ci-node5`; its service account cannot patch nodes, so it escalates |
| 14:59 | pipeline 6369 is killed; `vermont-access` and `monitoring` are applied by hand from master |
| 15:10 | queue at 6 Pending step pods, oldest 57 min |
| ~15:36 | k8s-node4 cordoned by another session for a boot test, leaving node2 as the only CI node |
| 15:45 | Viktor's session applies `woodpecker` (plan: 1 to add); node5 gets the label |
| 15:46 | Pending step pods start Running on k8s-node5 |
| 15:49 | check: 4 step pods Running on node5; the remaining 3Gi clone pods schedule as builds finish |

## Root cause

The CI node pool was sized by image locality, not by memory. The 2026-12-10
change cut CI from five nodes to two so each step image is unpacked on fewer
root disks (`docs/architecture/ci-cd.md`). Its reasoning was "two nodes, so
a drain of one leaves the other". That covers a node going away. It does not
cover both nodes filling up with other workloads' memory requests: the CNPG
primary and replica, Prometheus, immich-postgresql, paperless, authentik and
immich-api all run on node2 and node4, and the claude-agent-service pods are
pinned to the same two nodes. Once their requests reached 98-99%, no step pod
fit. Preemption does not help because step pods have no priority over those
services.

## Why detection failed

`PodStuckPending` leaves out pods the scheduler marks unschedulable
(`unless on(namespace, pod) kube_pod_status_unschedulable == 1`). That
exclusion stops the alert from firing during a node drain, which is expected
churn. Here it also hid three hours of CI step pods that could not schedule.
Woodpecker exports no queue metrics that Prometheus scrapes, so nothing else
watched the queue.

## Fix

- `stacks/woodpecker/main.tf`: `local.ci_nodes` now holds k8s-node2,
  k8s-node4 and k8s-node5. The plan added only
  `kubernetes_labels.ci_nodes["k8s-node5"]`; the agents' node selector string
  is unchanged, so the Helm release did not roll.
- `docs/architecture/ci-cd.md` states the three nodes and why.

## Prevention Plan

| Priority | Action | Type | Details | Status |
|----------|--------|------|---------|--------|
| P0 | Add k8s-node5 to the CI nodes | Config | `stacks/woodpecker/main.tf` `local.ci_nodes`, `0bf2a77cc`, applied 15:45 UTC | Done |
| P1 | Alert when a CI step pod cannot schedule | Alert | In `stacks/monitoring/modules/monitoring/alert_rules/upgrade-gates.yaml`, next to `PodStuckPending`, add `WoodpeckerStepUnschedulable`: `sum(kube_pod_status_unschedulable{namespace="woodpecker", pod=~"wp-.+"}) > 0` for 20m, severity warning, with a comment naming infra#351 and the `ci_nodes` list as the first thing to check. `PodStuckPending` keeps its unschedulable exclusion for drains. | TODO |

## Lessons

- A node pool sized for locality also needs a memory check: before
  narrowing where a workload may run, compare its largest request with the
  free requests on the remaining nodes, and count the other pinned workloads.
- An alert exclusion for expected churn (drains) can hide a steady state
  that is not churn. Give queues that matter their own alert.
