# Plan: consolidate periodic work

Status: done 2026-12-30, except redis-r3-counter, which waits for Redis R4. Approved by Viktor 2026-12-30 (grilling session). Terms: GLOSSARY.md, "Periodic work" (**Loop**, **Symptom guard**). Decision: ADR-0069. Inventory: `docs/research/2026-12-30-periodic-work-inventory/`.

The 41 CronJobs that run every 6 h or more often start 577 of the cluster's 583 Job pods a day. Each start costs a schedule, an etcd write chain and a container start. Moving that work into pods that already run removes most of this churn and leaves fewer objects to manage.

Expected result: about 35 Job pods a day instead of 583. Disk wear falls by a few percent only. Periodic work is under 4% of the R730's disk operations, and the main writers are Postgres, the node disks and Prometheus/Loki.

## Before and after

```
before: CronJob --schedule--> new pod --run--> exit      (x577 a day)
after:  app pod [app | loop: supercronic -> task]  -scrape-> Prometheus   (0 new pods)
        Prometheus <-scrape- Postgres exporter queries             (read-only probes)
```

## Changes per job

| Becomes | Jobs |
|---|---|
| Scrape by the shared Postgres cluster's own exporter (custom queries in `stacks/dbaas`, its read-only role; no sql_exporter needed) | dawarich ingestion-freshness-monitor, payslip-freshness-export |
| Prometheus rule | claude-oauth-expiry-monitor (constant recording rules of each token's expiry) |
| Config | rybbit clickhouse-truncate-logs (the logs it truncated were already off; `asynchronous_insert_log` switched off too), clickhouse-schema (the one-shot Job reruns when the script or either image changes, after Rybbit's backend rolls out), descheduler (chart Deployment mode, 1 h) |
| **Loop**: technitium | internal-view-sync, split-horizon-sync, password-sync, dns-optimization, blocking-sync, dns-anomaly-monitor |
| **Loop**: immich | postgresql-archive-probe (without its marker), immich-search-probe, immich-thumbnail-freshness (it reads Redis queue depths, which no exporter here can) |
| **Loop** in an app pod | netsec-technitium (netsec-agh); email-roundtrip-monitor and spam-retention (mailserver); vaultwarden-backup with integrity check on the backup copy every 6 h; headscale-backup; chrome-service-snapshot-harvester; signup-passkey-sweep (authentik worker); android-emulator-idle-sleeper; stremio-torrent-guard; agent-pool-auths-backup; poison-fountain-fetcher; gitguardian and image-flipflop-detect (Pushgateway) |
| **Loop** in its own small Deployment | tailscale-subnet-router-probe (stays joined to the tailnet; it must not restart with the coordination server) |
| Restore test writes its own marker | immich: restores to that marker. dbaas pg-wal-marker: the test proves live archiving with its own marker, then restores to last night's off-host copy and checks the newest earlier marker (Viktor's option A: the off-host copy refreshes only nightly) |
| **Symptom guard**: root-cause fix, then delete | whisker-watchdog (done 2026-12-30: Calico 3.33's own node-local-dns policy fixed the DNS fault; the guard had timed out on every run since), gpumem-reconcile (done 2026-12-30: an NFD NodeFeatureRule owns the capacity, ADR-0016), cleanup-failed-pods (done 2026-12-30: kube-controller-manager --terminated-pod-gc-threshold=50; the Kyverno DeletingPolicy and descheduler RemoveFailedPods went too), etcd-watch-reaper (done 2026-12-30: `homelab etcd watch` and the `etcd-exec-guard` hook) |
| Delete at Redis R4 | redis-r3-counter |
| Fewer runs | chesscom-streak: 1 run with retries in its window |
| Delete or merge | job-hunter-refresh, job-hunter-alert, broker-sync-version; tripit-fill-tour-audio-retry into fill-tour-audio |
| Keep | renovate-apps, renovate-cloud-apps, vault-woodpecker-sync, csi-ghost-reconcile |
| Security | actualbudget bank-sync: API key to a Secret reference |
| Host timers (playbooks) | devvm smartmon, nvme and fwupd-refresh off; host-patch-status after each apt refresh; k8s-node-drift-check every 6 h; mdns-dns-bridge and stale unit files removed |

## Rules for a Loop

- A sidecar in the app's pod where one exists; otherwise one small Deployment for the app.
- supercronic runs the job's existing schedule and script.
- Prometheus scrapes supercronic's own counters (no pushed heartbeat). The generic `LoopTaskFailing` and `LoopDown` alerts replace CronJobFailingRepeatedly for each task. Module, image and steps: `docs/agents/loops.md`.

## Order and check

1. Land one app at a time. For each: the Loop ran, its Loop alerts are quiet, the CronJob is gone. The pilot, stremio-torrent-guard in the aiostreams pod, landed first with the module and alerts.
2. Then each **Symptom guard**: find the root cause, fix it, delete the guard.
3. Last: Job pods a day and host disk bytes a day, against 583 pods and 882 GB/day on sdc.

## Result (2026-12-30, schedules; the measured day comes after one full day)

| | Before | After |
|---|---|---|
| CronJobs outside Cloud | 128 | 89 |
| Scheduled Job runs a day | 631 (583 measured) | about 93, plus about 20 Loop-free runs left only by redis-r3-counter until R4 |
| Frequent CronJobs (every 6 h or more often) | 41 | 5: redis-r3-counter, renovate-cloud-apps, renovate-apps, vault-woodpecker-sync, csi-ghost-reconcile |
| Loops | 0 | 15 pods, 30 tasks |

Disk bytes are not re-measured here; the plan expected a change of a few percent, which one day of noise on sdc (882 GB/day) hides.
