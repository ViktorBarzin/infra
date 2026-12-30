# Periodic work inventory (2026-12-30)

Read-only, measured 2026-12-30. Plan: `docs/plans/2026-12-30-periodic-work-consolidation.md`. Tables: `cronjobs.tsv` (every CronJob), `other.tsv` (host, devvm, Woodpecker, router and in-app schedulers).

## CronJobs


Scope: 129 CronJobs; 128 audited, 1 Cloud-owned skipped (`p-fleet-boot/cron-not-seen`). Per-job rows: `cronjobs.tsv`.
Sources: CronJob specs; Prometheus KSM (`kube_job_status_start_time`/`active`/`failed`, scraped every 120 s; no `kube_job_created` or completion metrics); kubelet "Observed pod startup duration" lines in Loki (7 days, 31,622 lines).
Caveats: durations have about ±60 s resolution, except where retained Job objects give exact values. KSM misses jobs whose `ttlSecondsAfterFinished` is 10 s (8 CronJobs), and their durations skew long. The kubelet log misses pods that finish before kubelet sees them Running. Measured counts use the larger of the two sources.

## 1. Totals
| cadence bucket | CronJobs | scheduled runs/day | measured last 24h | est. runtime s/day |
|---|---|---|---|---|
| hourly or more | 20 | 480 | 432 | 12,300 |
| every 2-6 h | 21 | 97 | 95 | 13,000 |
| 1-5 a day | 51 | 51 | 55 | 6,100 |
| weekly or rarer | 22 | 2.8 | 1 | 1,700 |
| never (suspended, not in chain) | 14 | 0 | 0 | 0 |
| **total** | 128 | **631** | **583** | ~33,000 (about 9 job-hours) |

Measured with KSM, all non-Cloud Jobs:
- **Last 24 h: 516 Jobs.** 427 came from current CronJobs, 66 were not cron Jobs (47 trivy scans, verify), and 22 were child Jobs (`*-apply`, `pg-wal-timeline-backup`, `renovate`).
- **7-day average: 1,938 Jobs/day.** 1,087/day came from CronJobs removed on 12-27/28, and current jobs also ran at higher rates before their cadence was cut on 12-27. Examples of removed jobs: crowdsec-lapi-reconcile and ipv6-ban-widen at */5 (951 runs each), fixer-tick, redis-acl-sync, net-worth-to-ha, 5 tripit sweeps, technitium-zone-sync. Commits 43310b196, c9f62cc0b, 77772fe85 and d201a7656 removed them. **The 7-day figure overstates today by about 3.7x.**
- By category, active runs/day: probe/monitor 241, reconcile/guard 148, sync-out 73, cleanup 62, sync-in 45, backup 41.

## 2. Top jobs
Top 15 by pod starts per day. Each runs about 24 a day and is **hourly**: whisker-watchdog, redis-r3-counter, stremio-torrent-guard, signup-passkey-sweep, ingestion-freshness-monitor, cleanup-failed-pods, descheduler, immich postgresql-archive-probe, internal-view-sync, email-roundtrip-monitor, dns-anomaly-monitor, agent-pool-auths-backup, gpumem-reconcile, chrome-service-snapshot-harvester, pg-wal-marker. Next come etcd-watch-reaper, vaultwarden-integrity-check, gitguardian, immich-thumbnail-freshness, android-emulator-idle-sleeper (all 24/day), then renovate-cloud-apps (12/day).

Top 10 by runtime per day (runs × median):
| job | runs/day | median duration | s/day |
|---|---|---|---|
| chesscom-streak | 5 | 1,174 s (exact: 8-33 min) | 5,870 |
| whisker-watchdog | 24 | 153 s (exact) | 3,670 |
| vaultwarden-integrity-check | 24 | 111 s (est., TTL 10 s, skews long) | 2,660 |
| renovate-cloud-apps | 12 | 196 s | 2,350 |
| whoop-cycle-to-ha | 1 | ~1,780 s (est.) | 1,780 |
| renovate-apps | 4 | 381 s | 1,520 |
| poison-fountain-fetcher | 4 | 314 s | 1,260 |
| immich-thumbnail-freshness / email-roundtrip / gpumem-reconcile | 24 | 37-42 s (est.) | 890-1,010 each |

Max durations of 4 h (14,000-14,600 s) on many 6-hourly jobs date from 12-26 about 07:44, when Jobs hung cluster-wide. Some technitium Jobs from that time are still listed without a completion time.

## 3. Groups that look mergeable
- **technitium, 4 jobs every 6 h** (password-sync :00, split-horizon :15, blocking-sync :20, dns-optimization :30): all re-assert config through the Technitium API with curl or job-runtime. One sequential job would cut 16 pods/day to 4, or to 1/day plus a run on config change. A hash-triggered `technitium-config` Job already exists. password-sync is also triggered by db-rotation-watcher. The hourly internal-view-sync and dns-anomaly-monitor stay separate.
- **tripit, 5 daily jobs on the app image**: 77772fe85 already moved the frequent sweeps into the tripit pods. These 5 could follow. `fill-tour-audio-retry` runs the same command 2 h 10 min after `fill-tour-audio`.
- **08:00 Europe/London digests**: dns-digest, proxy-visit-digest, goldmane-edges-digest, tripit-transport-nudge, plus alert-digest on Mondays. dns-digest and proxy-visit-digest share the monitoring namespace and pattern (Loki to Slack); share-link-geo (06:45) is the same shape.
- **broker-sync, 7 jobs, one image**: trading212 and ibkr at 02:00, imap at 02:30 and version at 01:00 could be one sequential daily run. `version` only prints a version; its TF comment says "suspended by default", but it runs daily. wealthfolio-sync (monthly) uses the same image.
- **wrongmove, 4 scrape CronJobs**, one image, each queueing one sweep a day: one job with 4 arguments, or the app's own scheduler.
- **immich**: 3 frame-sync jobs (emo, milka, viktor) plus frame-milka-refresh (a daily rollout restart) could be one job. The three hourly SQL probes (thumbnail-freshness, postgresql-archive-probe) and search-probe every 4 h all run the immich-postgres image.
- **actualbudget**: one factory instance per user gives 2 × bank-sync (00:00) and 2 × bank-reconfirm (06:00, 1 GB Playwright image). One job could loop over users.
- **uptime-kuma**: external and internal monitor-sync are daily, 30 min apart, on the same image, and each spawns an `-apply` Job.
- **rybbit**: clickhouse-schema and clickhouse-truncate-logs, both every 6 h, both ClickHouse housekeeping.
- **renovate**: renovate-apps (every 6 h) and renovate-cloud-apps (every 2 h) share the image of the long-lived `renovate` Deployment (25d31116a moved the infra job there).
- **Cluster guards on bitnami/kubectl, hourly**: whisker-watchdog, gpumem-reconcile, cleanup-failed-pods, android-emulator-idle-sleeper. Merging them would also merge their RBAC, so the gain is weaker.
- **SQLite backups**: headscale-backup and vaultwarden-backup (every 6 h) and plotting-book-backup. f5780a82c says daily-backup already exports SQLite from LVM snapshots. Guess: a 6 h recovery point may be the reason they remain. Not a candidate: vermont-access's two archive jobs, which TF keeps apart so one failure does not stop the other.

## 4. Suspended and not in the nightly chain (14)
| job | what TF says |
|---|---|
| job-hunter-refresh, job-hunter-alert | "Retired 2026-12-26: the Jobs app collects Roles and sends the Digest now". `:latest` with pullPolicy Always. **Delete.** |
| myprotein-watch, myprotein-watch-digest | "Paused 2026-12-05: Viktor is stocked up". Resume flag. |
| tuya-bridge/saksii-poller | "Suspended 2026-12-27: controller offline since 2026-08-02". It ran 161 times in the last 7 days before that. |
| opportunistic-nodes/remove-offline (*/5) | "no Opportunistic worker is registered". Waits on a decision about dell-worker. |
| tts chatterbox × 4 (demand-gate */3, vram-guard */5, window-up, window-down) | `suspend = !var.chatterbox_scheduling_enabled`, all-or-nothing. If enabled, about 770 runs/day of polling loops. |
| broker-sync-csv, broker-sync-fx-reconcile | "Suspended until CLI subcommand lands" / Phase-2 deliverable. |
| wrongmove-scrape-openrent-rent | "wm-ingest-first-prod-sweeps unsuspends after cutover". |
| redis-aof-compact | **Not dead**: the host's lvm-pvc-snapshot starts it (PRE_SNAPSHOT_JOBS). |

## 5. Probes that Prometheus, blackbox or Uptime Kuma could do
blackbox-exporter already runs in `monitoring`.
- **SQL value to Pushgateway**: dawarich ingestion-freshness-monitor (hourly), payslip-freshness-export (every 6 h), immich-thumbnail-freshness (hourly), redis-r3-counter (TF calls it temporary). A sql_exporter or postgres-exporter custom query would scrape these with no pod per run.
- **HTTP API to gauge**: technitium dns-anomaly-monitor (hourly; a json_exporter scrape of the stats API), stremio-torrent-guard (hourly, guess).
- **Constant value**: claude-oauth-expiry-monitor pushes expiry timestamps read from mounted files every 6 h. A static gauge from claude-agent-service would do the same (guess).
- **Curl only**: rybbit clickhouse-truncate-logs sends TRUNCATE over HTTP every 6 h. Guess: a ClickHouse TTL on the system log tables removes the job.
- **Symptom guards**: whisker-watchdog greps logs and deletes the whisker pod; gpumem-reconcile re-patches node capacity hourly. A Loki alert or liveness probe, or a fix at the source, would replace them.
- **Need a job or a custom exporter**: email-roundtrip (IMAP), tailscale-subnet-router-probe (joins the tailnet), forgejo-integrity-probe, vaultwarden-integrity-check, immich-search-probe (also prewarms).

## 6. Per-run overhead
- **Image pulls**: 126 of 128 use IfNotPresent. Before 8620e49bf (pinning, 12-29 14:00) 56% of cron pod starts pulled an image (7,275 of 13,013). For job-runtime and kubectl jobs it was 85-99% (gitguardian 421/434, email-roundtrip 345/363). After the pin: 4% (18 of 479). Exception: **chesscom-streak still pulls on every run** (7 of 7 in 24 h, 2-8 s) with IfNotPresent. Cause unknown; guess: kubelet image GC.
- **Startup latency (pod created to Running)**: before the pin, median 5.2 s, p90 32.6 s, 97 pod-hours in 7 days. After: median 3.8 s, p90 16.8 s. Single pulls took 2-5 min (renovate 4m42s, agent-pool 4m57s, postgresql-archive-probe 3m37s).
- **Packages installed on every run**: apk (bank-sync ×2, chrome-service-backup, dawarich, headscale-backup, mailserver-backup, payslip-freshness, plotting-book-backup, vaultwarden-backup) or pip (aiostreams ×2).
- **Large images for small work**: chrome-service-snapshot-harvester runs the 1 GB Playwright image hourly to make one CDP call. signup-passkey-sweep runs the 414 MB authentik server image hourly. Image sizes are often blank because node status lists only the 50 largest images per node.
- **Other**: an ActualBudget http-api key from TF `random_string` is rendered into the bank-sync pod spec, so anyone who can read CronJobs can read it. 37 CronJobs have no `ttlSecondsAfterFinished`, which is why cleanup-failed-pods exists.

## Other periodic work and disk wear


Read-only. Full inventory: `/tmp/cron-audit/other.tsv` (89 rows, some rows group several units).

## Counts per location

| Where | Units | Notes |
|---|---|---|
| PVE host | 23 systemd timers (17 armed) + 4 cron.d files; root crontab empty | 7 backup timers disabled because nightly-chain drives them; mdns-dns-bridge enabled but unarmed since 2026-04-01 |
| devvm | 66 system timers + 4 wizard user timers | 5 run every minute or faster; per-user templates multiply by 3-4 |
| Woodpecker | 4 crons, all on repo 1 (`stacks/woodpecker/main.tf:413`) | ci-scheduled hourly (160 s avg), drift-detection daily (2635 s), renew-tls weekly, t3-membership-sync disabled |
| GitHub Actions `schedule:` | 0 first-party | 5 hits are upstream clones (t3code, SparkyFitness, snmp_exporter); the hildebrandglow fork shows 0 scheduled runs |
| Routers | flint-sofia: 2 cron lines every minute; flint-london: none (drop probe is a service) | |
| In-app (first-party) | 7 notable: tv (about 30 jobs, 2 s to 6 h), cloud reconciler (5 min loops), jobs, crawler alerts, tatkovagradina, wealth, infra-map | pg-boss apps also poll Postgres continuously |

## Nightly chain (last night, 2026-12-30, UTC)

00:00 lock, dumps; lvm-pvc-snapshot 7m15s, daily-backup 9m, t3-state-pull 11s, nfs-mirror 9m13s (overlapping), offsite-sync 4m23s; done at 00:27. The 7-day journal averages (2.9 h chain) are skewed by manual daytime runs on 12-26 and 12-27.

## Disk-wear baseline, 7-day average (node_exporter `increase(...[7d])/7`)

| Device | What it is | GB/day written | Wear |
|---|---|---|---|
| PVE sdc | RAID1 2x Seagate Exos ST12000NM007H (pve VG: k8s-master, devvm, most PVCs) | 882 (FARM per drive: 828) | 207.8 TB lifetime each; 828 GB/day = 302 TB/yr vs 550 TB/yr rating (55%) |
| PVE sdd | sas VG, 2x 600 GB SAS 10K (CSI PVCs + snapshots) | 192 | HDD, no wear metric |
| PVE sdb | Samsung 850 EVO 1TB (ssd VG: nodes 2-5 root disks, nfs-ssd-data, HA) | 47.7 (SMART: 47.9) | Wear_Leveling_Count 96 (4% used), 44.8 TB of 150 TBW; about 6 years left at this rate (estimate) |
| PVE sda | backup VG, 1.2 TB SAS | 42.8 | HDD |
| devvm sda / sdb | root / T3 data (both on sdc) | 159 / 26.5 | guest view |
| k8s-node4/5/2/1/3 (sum of disks) | guest views | 169 / 117 / 132 / 81 / 77 | |
| k8s-master sda | etcd | 12.5 | etcd WAL fsync p99 0.50 s over 1 d |

Guest numbers land on the host disks above and must not be added to them. sdc by hour (UTC, 7-day mean): 10-46 GB every hour, lowest 05-08. The nightly window 00-05 is about 109 of 828 GB (13%), so **sdc wear is daytime steady-state load, not the backup jobs**. Prior per-VM attribution is in `docs/research/2026-12-27-r730-iops-baseline/` and `docs/research/2026-12-27-devvm-disk/` (T3 sqlite checkpoints and ext4 metadata churn on the devvm).

## etcd write rate (1 d)

- `etcd_mvcc_put_total` 4.0/s; WAL fsyncs 4.27/s; apiserver-to-etcd create/update/delete 3.99/s.
- By resource: leases 1.32 (33%), events 0.54 (14%), pods 0.48 (12%), tiers 0.23 (6%, all 409 Conflict, so no commit), Calico IPAM 0.29 (7%), externalsecrets 0.15 (4%), jobs 0.09 (2%).
- **Pods + jobs: 0.56/s = 14% of etcd writes.** With their events and IPAM (attributable in part to pod churn) the upper bound is about 35%. The baseline from 2026-12-27 was 8.6/s, so the IOPS programme already halved it.

## Heaviest periodic writers (evidence-based)

1. Prometheus TSDB (2 m scrape, 5 y retention) and Loki (1 h compaction): continuous, not measured per volume here.
2. nightly-chain steps: daily-backup and nfs-mirror account for most of sda's 42.8 GB/day.
3. CNPG WAL archiving: `archive_timeout 5min` closes at least 288 segments/day (up to 4.6 GB uncompressed) even when the cluster is idle (inference from config).
4. Woodpecker ci-scheduled: 24 pod-backed runs/day (pod and tf-state churn).

## Redundancy and cleanup candidates (each labelled)

- **devvm prometheus-node-exporter-smartmon / -nvme** every 15 min: SMART on virtual disks gives no wear data; the host's `disk-smart-status` covers the real drives. Package defaults, not in devvm.yml. Candidate to disable (verified that they run; their output was not inspected).
- **fwupd-refresh hourly on the devvm**: firmware metadata refresh inside a VM. Candidate.
- **host-patch-status hourly, 81 s each** (apt solver simulation) for a value that apt-daily refreshes twice a day. Could run after apt-daily instead (guess at the value of hourly).
- **k8s-node-drift-check hourly, 437 s** (7 min of every hour). Daily drift checks already exist for the devvm and VM 300. Candidate to move to every 4-6 h if hourly detection is not needed (decision for Viktor).
- **mdns-dns-bridge on the PVE host**: enabled, unarmed, last run 2026-04-01, not in `playbooks/pve-host.yml`. Out-of-band unit; either declare it or remove it.
- **Stale repo files**: `scripts/t3-autoupdate.timer` (retired, devvm.yml:3813 removes it); `scripts/devvm-home-backup.*` and `scripts/vzdump-vms.*` ship disabled; the `vzdump-vms.timer` header still names devvm-home-backup as the day-to-day protection.
- **sysstat sa1 every 10 min** on host and devvm overlaps node_exporter (tiny writes).
- **Calico tiers POST loop** every 4.4 s, all 409: wasted apiserver work, no etcd commit. Source component not identified.
- **Two weekly fstrims** (host + guest) were already flagged in `docs/research/2026-12-27-devvm-disk/stack-and-schedule.md`.
- No host timer duplicates a CronJob: nightly-chain triggers the annotated backup CronJobs as Jobs and keeps the CronJobs suspended, by design.

## Not covered

Windows VM 300 Task Scheduler, Home Assistant automations, OPNsense cron, other users' systemd user timers, and per-tick write cost of in-app schedulers.
