# Loops

A **Loop** (GLOSSARY.md, "Periodic work"; ADR-0069) runs periodic tasks on supercronic inside a long-running pod of the app they serve, instead of a CronJob that starts a pod for each run. Work that runs every 6 hours or more often is a Loop; daily and rarer batch work stays a CronJob.

## How a Loop works

```
pod start:  init loop-install (ghcr.io/viktorbarzin/loop)
              copies supercronic + crontab -> emptyDir /loop, checks the crontab
running:    container "loop" (the job's own image)
              /loop/supercronic /loop/crontab   -> runs each task on its schedule
              :9746 loop-metrics                <- Prometheus job "loops"
```

- The Loop container uses the job's existing image, env, mounts and script. supercronic is a static binary, so any image with `/bin/sh` works.
- Each crontab line is `<schedule> LOOP_TASK=<task> <command>`. The `loops` scrape job copies `<task>` from supercronic's `command` label into a `task` label.
- supercronic does not start a run while the previous run of the same task is still going (the CronJob `Forbid` behaviour). Schedules are in UTC, like the CronJobs.
- A script mounted from a ConfigMap (no `subPath`) is read again at each run, so a script change needs no restart. A crontab change changes the init container's args and rolls the pod.
- One Loop per pod: the container name `loop` and the port name `loop-metrics` are fixed.

## Add a Loop

1. In the stack, call `modules/kubernetes/loop` with the tasks (task name => schedule and command). Copy the schedule and command from the CronJob. A command is one shell line; for shell syntax beyond a simple command, call `sh -c '...'` or a script.
2. In the app's pod spec, add the blocks in `modules/kubernetes/loop/README.md`. Move the CronJob container's env, volume mounts and resources into the `loop` container, plus about 16Mi of memory for supercronic. Add the CronJob's volumes to the pod. If a NetworkPolicy selects the pod and limits ingress, admit namespace `monitoring` on port 9746, or Prometheus cannot scrape the Loop (`up{job="loops"}` is 0).
3. Add the namespace to `ghcr_private_namespaces` in `stacks/kyverno/modules/kyverno/ghcr-credentials.tf` (the loop image is a private package). Apply kyverno before the stack: land that line first, or check that `kubectl -n <ns> get secret ghcr-credentials` exists before the stack applies.
4. Delete the CronJob resource. Move any alert or doc that names the CronJob, its Jobs or `job/<name>` logs to the Loop.
5. Plan, land, apply. Check: the pod is Running with the `loop` container, `kubectl -n <ns> logs <pod> -c loop` shows `job succeeded` after the first scheduled run, and `homelab metrics query 'supercronic_executions{namespace="<ns>"}'` shows the task.

A Loop does not move in a Maintenance window: the Twin leaves out the `loop` and `loop-install` containers and the volumes only they mount, and the move rules ignore them, so a backup Loop with an NFS volume keeps its app movable (spec 005 **twin.no-loop**). The Loop stops with the Sofia pod at window start.

A sidecar change restarts the app's pod. Where that is not acceptable, put the Loop in one small Deployment for the app instead (same module, same blocks).

## Alerts

`stacks/monitoring/modules/monitoring/alert_rules/loops.yaml`, tested by `tests/loop-alerts.test.sh`. They replace `CronJobFailingRepeatedly` and `JobFailed` for work in a Loop.

| alert | fires when |
|---|---|
| `LoopTaskFailing` | a task's newest run failed (its last failure is newer than its last success over all pods of the namespace in the last day) for 2h |
| `LoopDown` | a pod's `loop` container (kube-state-metrics) has not been scraped for 15m; Trivy's `scan-vulnerabilityreport-*` pods, which copy a scanned pod's container names, are excluded |

### When a Loop alert fires

- **LoopTaskFailing**: read the task's output, `kubectl -n <ns> logs <pod> -c loop | grep 'LOOP_TASK=<task> '`, or Loki `{namespace="<ns>", container="loop"} |= "LOOP_TASK=<task> "`. supercronic logs `job succeeded` or `error running command: exit status N` after each run. Fix the task; the next successful run clears the alert. To run it now: `kubectl -n <ns> exec <pod> -c loop -- sh -c '<command>'`.
- **LoopDown**: `kubectl -n <ns> describe pod <pod>`. An `ImagePullBackOff` on `loop-install` means the namespace is missing from the ghcr allowlist or the pod spec lacks the `ghcr-credentials` pull secret. A failed `loop-install` with `bad crontab line` means a schedule supercronic cannot parse (its log names the line). A crash-looping `loop` container: `kubectl -n <ns> logs <pod> -c loop --previous`.

Gap: a task that hangs keeps `supercronic_currently_running` at 1 and blocks its later runs, and neither alert sees it.

## The image

`images/loop` (busybox plus supercronic, version and sha256 pinned in the Dockerfile), built by `.github/workflows/build-loop.yml` to the private `ghcr.io/viktorbarzin/loop`. The module pins it once as `:latest@sha256:<digest>`; Renovate moves that pin after a build, which restarts every pod with a Loop. To upgrade supercronic, follow the comment in the Dockerfile.
