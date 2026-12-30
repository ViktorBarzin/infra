# Frequent periodic work runs as Loops, not CronJobs

Work that runs every 6 hours or more often is a **Loop**: supercronic inside a pod of the app it serves, a sidecar where one exists, watched through supercronic's own Prometheus counters for each task (`docs/agents/loops.md`). A probe that only reads a value becomes a Prometheus scrape (an existing exporter's custom query, blackbox) or rule instead. CronJobs stay for daily and rarer batch work and for the nightly chain. In December 2026 the 41 frequent CronJobs started 577 of 583 Job pods a day. A Loop starts none.

## Considered options

- **One shared periodic runner** for every task: fewest pods, but one pod would hold every task's permissions and images, and one fault would stop all of them.
- **Per-app Deployments only, never sidecars**: a Loop change would never restart its app, but each Deployment costs 20-50 MB of RAM all the time. Viktor chose sidecars wherever possible.
- **while/sleep loops**: no extra binary, but they drift from wall-clock times and each one reimplements its own monitoring.
- **A wrapper that pushes a last-success heartbeat per task**: first in the plan; supercronic's built-in metrics give the same signal with nothing pushed, so the wrapper was dropped when the first Loop was built (2026-12-30).
- **A CI check that rejects new frequent CronJobs**: Viktor declined it. This ADR and review carry the rule.

## Consequences

- A change to a sidecar Loop restarts its app's pod.
- A failed Loop run does not show as a failed Job. `LoopTaskFailing` and `LoopDown`, on supercronic's metrics, are the signal.
