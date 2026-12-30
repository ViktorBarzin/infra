# Frequent periodic work runs as Loops, not CronJobs

Work that runs every 6 hours or more often is a **Loop**: supercronic inside a pod of the app it serves, a sidecar where one exists, with a last-success heartbeat and a stale alert for each task. A probe that only reads a value becomes a Prometheus scrape (sql_exporter, blackbox) or rule instead. CronJobs stay for daily and rarer batch work and for the nightly chain. In December 2026 the 41 frequent CronJobs started 577 of 583 Job pods a day. A Loop starts none.

## Considered options

- **One shared periodic runner** for every task: fewest pods, but one pod would hold every task's permissions and images, and one fault would stop all of them.
- **Per-app Deployments only, never sidecars**: a Loop change would never restart its app, but each Deployment costs 20-50 MB of RAM all the time. Viktor chose sidecars wherever possible.
- **while/sleep loops**: no extra binary, but they drift from wall-clock times and each one reimplements the heartbeat.
- **A CI check that rejects new frequent CronJobs**: Viktor declined it. This ADR and review carry the rule.

## Consequences

- A change to a sidecar Loop restarts its app's pod.
- A failed Loop run does not show as a failed Job. The stale alert on its heartbeat is the signal.
