# CronJob pod churn: per-job list to approve (2026-12-27)

Draft only. Nothing was changed. Terraform read from `forgejo/master` at 65bfae3f0 (the local `master` checkout is 88 commits behind it). Runs/day come from each schedule; the 24 h apiserver audit agrees within a few runs (3,163 Jobs from the cronjob-controller, plus 101 started by `scripts/tg`). Run time is Job start to completion of the Jobs still kept, so it includes scheduling and container start; "n/a" means the Job TTL had already removed them. One run is one pod except where retries are named (netsec, tripit and technitium add 3-10%).

Ranked by pods/day saved. Mark the last column to approve a row.

## Jobs firing every 30 minutes or more often

| # | Job | Now | Runs/day | Run time | What it does | Who reads it, how fresh it must be | Proposal | Saved/day | Terraform | OK? |
|---|---|---|---|---|---|---|---|---|---|---|
| 1 | crowdsec/crowdsec-lapi-reconcile | `*/5` | 288 | 8 s | In a LAPI pod (kubectl exec): deletes list and CAPI decisions on the home IP, keeps the trusted-infra allowlist (with Valchedrym's dynamic IP), registers the OPNsense and journals agents. | CrowdSec LAPI and both bouncers. Minutes: a list ban on the home IP, or a new Valchedrym IP, blocks us until the next run. No stale alert, only CronJobFailingRepeatedly. | **Loop.** New Deployment `crowdsec-reconciler` (same kubectl image, SA and scripts) runs #1 then #2 every 5 min. Exit 0 every ~12 loops, as kured's gate does, to cap the kubectl-fork memory leak. Push a last-success timestamp and add a stale alert. Fallback: both at `*/15` (saves 384 for the pair). | 288 | stacks/crowdsec/modules/crowdsec/main.tf | [ ] |
| 2 | crowdsec/crowdsec-ipv6-ban-widen | `*/5` | 288 | 7 s | Copies each local IPv6 ban to a ban on its /64 for the time the ban has left. | nftables bouncer and Traefik plugin. The run interval is the window to dodge a ban by changing address. The comment at the schedule: 5,038 runs in a week widened 4 bans. | **Loop**, in the same pod as #1. | 288 | stacks/crowdsec/modules/crowdsec/main.tf | [ ] |
| 3 | immich/immich-search-probe | `*/9` | 168 | 10 s | Times an ANN query, reads clip_index and smart_search cache residency, prewarms on :00/:30, pushes to Pushgateway. A curl container pings the CLIP text model so it stays loaded (`MACHINE_LEARNING_MODEL_TTL` 600 s). | ImmichSmartSearchSlow, IndexSlow, ToastColdCache, ClipIndexColdCache (`for: 15m`), ImmichSearchProbeStale (>30 min), cluster-health #46. The ping must come within 600 s or the next search loads the model cold. | **Loop.** New Deployment `immich-probes`: the postgres-image measure step and the curl push and ping run as two looping containers that share an emptyDir. Same cadence, alerts unchanged. It also carries #7, #14 and immich-download-truncation. Fallback: the ping as a sidecar of immich-machine-learning, the probe at `*/30` with `for: 45m` and stale > 1 h (saves 120). | 168 | stacks/immich/main.tf | [ ] |
| 4 | claude-agent/fixer-tick | `*/10` | 144 | 25 s | Drains `broken` issues queued behind the per-repo lock, and follows pushed fixes through CI. | The Forgejo fixer. A 10 min wait is already accepted (comment at the schedule). No heartbeat alert. | **Loop in an existing pod.** Sidecar in `claude-agent-service` (1 replica, Recreate, already runs the vault-token-refresher loop): `while :; do python3 -m app.fixer.tick; sleep 600; done` with the same env and SA. Recreate keeps one tick at a time, as Forbid does now. Add a last-tick timestamp and alert. The image is already on the node. | 144 | stacks/claude-agent-service/main.tf | [ ] |
| 5 | redis/redis-acl-sync | `*/10` | 144 | 26 s | Renders the ACL users from Vault, sends the difference, ACL SAVE, checks AUTH per user. Counts CLIENT LIST by user for the R3 gate. | Redis clients, when a redis apply adds a user or rotates a password. RedisAclSyncStale (>30 min). R3's `redis_default_clients_unexpected` is a CLIENT LIST sample, so the sample rate decides which short-lived default clients it catches. | **Loop.** Small Deployment (python:3.15.3-alpine, same acl_sync.py, every 10 min). Hourly would sample 6x less often during the R2-R3 watch. After R4, an hourly CronJob is enough. | 144 | stacks/redis/modules/redis/acl.tf | [ ] |
| 6 | ecovacs-video-proxy/camera-cap | `*/15` | 96 | 14 s | Scales the robot-camera bridge to 0 when its pod has run for more than 15 min, for when HA's auto-off fails. | The robot's camera and headlights. YikoCameraLeftOn (`for: 25m`). | **Sidecar that exists only while the camera is on**: a container in the ecovacs-video-proxy pod runs `sleep 900; kubectl scale deploy/ecovacs-video-proxy --replicas=0` with the camera-cap SA and Role. No pod at all while the camera is off, and the cap acts at 15 min instead of 15-30. | 96 | stacks/ecovacs-video-proxy/main.tf | [ ] |
| 7 | immich/postgresql-archive-probe | `*/15` | 96 | 7 s | New today, 20:19 UTC (44450caca). Pushes pg_stat_archiver state and pg_wal size; writes a restore-marker row. | ImmichWal* alerts (no archive for 90 min, pg_wal > 6 GB), probe stale (>1 h), markers for the weekly restore test. | **Into the `immich-probes` loop** (#3), same postgres image, every 15 min. Fallback: hourly, probe stale > 2 h (saves 72). | 96 | stacks/immich/main.tf | [ ] |
| 8 | netsec/netsec-alerts | `*/15` | 96 | 12 s | ClickHouse query for Suricata malware and C2 hits on our hosts in the last 20 min; posts them to Alertmanager (lane=security). | Slack #alerts, security lane: an infected home host. 15 min is right for this one. | **Loop in an existing pod**: a curl container in the `netsec-agh` Deployment (already a once-a-minute loop in this namespace) runs alerts.sh every 15 min. Add a heartbeat; there is none today. | 96 | stacks/netsec/main.tf | [ ] |
| 9 | wealthfolio/net-worth-to-ha | `4,19,34,49 * * * *` | 96 | 10 s | Reads the daily totals from the PG mirror and POSTs `sensor.net_worth` to ha-sofia for the watch complication. Also restores the sensor after an HA restart. | The Apple Watch. Its source, the pg-sync sidecar, refreshes every 15 min on weekdays 07-21 UTC and hourly otherwise. | **Merge into the pg-sync sidecar's existing crond** (wealthfolio pod), run straight after each sync. That container needs python3 and curl: switch it to job-runtime (python3, psql, sqlite, curl) or add them to its start-up `apk add`. Check that busybox crond is present in job-runtime. | 96 | stacks/wealthfolio/net_worth_to_ha.tf, main.tf | [ ] |
| 10 | technitium/internal-view-sync-apply (no schedule) | after each apply | 101 | 11 s | `scripts/tg` starts an internal-view-sync Job after every apply of a stack whose .tf mentions ingress_factory, dns_type or a Cloudflare record. | The LAN view of viktorbarzin.me. In 24 h, 5 of 124 internal-view-sync runs changed a record; the other 119 logged "0 changes". | **Start it only when the apply changed DNS**: in scripts/tg, only when the plan touched a `cloudflare_*` record, or at least when tofu reports any change. Keep the hourly run. | ~95 | scripts/tg (lines 336-349) | [ ] |
| 11 | monitoring/gitguardian | `*/15` | 96 | 13 s | Lists open GitGuardian incidents and pushes one series each. | GitGuardianIncidentOpen (`for: 10m`) feeds the alert fixer; PollStale (>1 h). A leaked live secret is the one case where minutes count. | **Hourly at :13**, PollStale > 3 h; 72 fewer API calls a day. Keep `*/15` if GitGuardian's own e-mail on a new incident is off (not checked). | 72 | stacks/monitoring/modules/monitoring/gitguardian.tf, alert_rules/gitguardian.yaml | [ ] |
| 12 | netsec/netsec-technitium | `*/15` | 96 (8 pods for the last 4 Jobs) | 32 s | Copies new rows of Technitium's Postgres query log into ClickHouse `netsec.technitium`. | DNS history: `homelab netsec sql`, the daily dns-digest, `technitium_hourly`. Nothing reads it live. NetsecTechnitiumStale (>30 min). | **Hourly**, NetsecTechnitiumStale > 2 h. One run copies up to 12 h of rows (CHUNK), so hourly keeps up. | 72 | stacks/netsec/main.tf, alert_rules/application-health.yaml | [ ] |
| 13 | kyverno/post-boot-reconcile | `*/20` | 72 | under 1 s of work | Recycles pods that missed Kyverno's priority-class or wait-for injection while Kyverno was down. | Pods after a Kyverno restart or a boot (preemptible, or started before their dependencies). In 7 days, 95 of ~405 runs found a pod without a class (median 0, max 62) and 8 runs recycled 70 pods in all. | **Loop.** Deployment (python:3.15-alpine, same reconcile.py, every 10 min), so a boot is repaired sooner than today. Add a stale alert on `post_boot_reconcile_last_run_timestamp` (none today). Fallback: hourly (saves 48), with up to 1 h of preemptible pods after a boot. | 72 | stacks/kyverno/modules/kyverno/post-boot-reconcile.tf | [ ] |
| 14 | immich/immich-thumbnail-freshness | `*/20` | 72 | about 2 s (log span) | Counts uploads from the last 6 h that are older than 15 min with no thumbnail, and the upload queue depths. | ImmichThumbnailsLagging (`for: 10m`), FreshnessStale (>1 h). The stalls it was built for lasted 3-21 h. | **Into the `immich-probes` loop** (#3). Fallback: hourly, stale > 2 h (saves 48). | 72 | stacks/immich/thumbnail_reconcile.tf | [ ] |
| 15 | mailserver/email-roundtrip-monitor | `*/20` | 72 | n/a | Sends a test mail through Brevo's API and checks that IMAP receives it. | EmailRoundtripFailing (`for: 60m`), EmailRoundtripStale (>1 h, `for: 20m`). The alerts already wait an hour. | **Hourly**, EmailRoundtripStale > 2 h. 48 fewer Brevo sends a day. | 48 | stacks/mailserver/modules/mailserver/main.tf, alert_rules/application-health.yaml | [ ] |
| 16 | tripit/tripit-run-reminders | `*/30` | 48 | 27 s | Pushes every due, unsent reminder. | Travellers. Hourly would make a reminder up to 1 h late. | **Loop.** Deployment `tripit-worker` (tripit image) runs the sweeps on their schedules, with supercronic (aptible/supercronic: a crontab in one process, no overlap by default, success and failure counters on :9746 when enabled) or a shell loop. It also takes the four hourly tripit sweeps (H1). Reminders could then run every 5 min at no pod cost. tripit's `__main__.py` says a CronJob drives the cadence (SPEC §3); this changes that. | 48 | stacks/tripit/main.tf | [ ] |
| 17 | servarr/mam-farming-janitor | `*/30` | 48 | about 0 s | Deletes stuck torrents in category mam-farming. | Nothing. No deletion in 30 days of its metrics; the last run found 0 torrents in every bucket. The MAM account is disabled and the grabber is gone. | **Delete**, with its MAMJanitorStuckBacklog alert. | 48 | stacks/servarr/mam-farming/main.tf, alert_rules/qbittorrent.yaml | [ ] |
| 18 | wealthfolio/wealthfolio-daily-sync | `*/15 7-21 * * 1-5` | 60 per weekday (43 average) | 5 s | Logs in and POSTs market-data/sync, so today's row gets intraday quotes. | pg-sync 2 min later, then the watch (#9). | **Into the same pg-sync crond as #9**, as one chain (quote sync, mirror, POST) instead of three jobs 2 min apart. | 43 | stacks/wealthfolio/main.tf | [ ] |
| 19 | ci-pipeline-health/infra-ci-status | `*/30` | 48 | 13 s | Reads the newest Scheduled infra runs from Woodpecker; pushes the red streak and last success. | InfraCIRed (2 red runs in a row; the runs are hourly at :07), InfraCIStatusStale (>90 min). | **Hourly at :37**, InfraCIStatusStale > 3 h. | 24 | stacks/ci-pipeline-health/main.tf, alert_rules/infra-ci.yaml | [ ] |
| 20 | default/monitor-prometheus | `*/30` | 48 | 16 s | curls prometheus-server; on failure posts "Prometheus is down!" to webhook.viktorbarzin.me/fb/message-viktor. | Viktor's Messenger. The only Prometheus dead-man outside Prometheus that I found. | **Hourly.** Better: an Uptime Kuma monitor on prometheus-server, then delete this, if Kuma notifies outside Alertmanager (not checked). | 24 | stacks/monitoring/modules/monitoring/main.tf | [ ] |
| 21 | monitoring/forgejo-integrity-probe | `*/30` | 48 | 17 s | Walks the Forgejo registry catalog and manifests; counts broken references. | RegistryManifestIntegrityFailure (critical, `for: 30m`), RegistryIntegrityProbeStale (>1 h). Breakage appears when an image is pushed. | **Hourly**, stale > 3 h. | 24 | stacks/monitoring/modules/monitoring/main.tf, alert_rules/cluster.yaml | [ ] |
| 22 | monitoring/helm-unstick | `*/30` | 48 | 26 s | Deletes a Helm release Secret stuck in pending-upgrade so the next upgrade can run. | The next helm upgrade: the hourly infra run at :07. | **Hourly at :55**, just before that run. | 24 | stacks/monitoring/modules/monitoring/helm_unstick.tf | [ ] |
| 23 | phpipam/phpipam-import | `*/30` | 48 | 28 s | Imports addresses into phpIPAM, from where new device names reach Technitium. | Someone waiting for a new device's name. Stale alert > 90 min. Was `*/5` until ADR-0032. | **Hourly**, stale > 3 h. A new name then takes up to 60 min. | 24 | stacks/phpipam/main.tf, alert_rules/infrastructure-health.yaml | [ ] |
| 24 | proxmox-csi/csi-ghost-reconcile | `*/30` | 48 | 70 s (60 s re-check sleep) | Detaches scsi disks that have no VolumeAttachment ("ghosts") on the worker VMs. | Scheduler volume limits; ghosts build up slowly from failed detaches. In 7 days no run detached more than 1. | **Hourly.** | 24 | stacks/proxmox-csi/ghost-reconcile.tf | [ ] |
| 25 | proxy/egress-country-probe | `*/30` | 48 | 13 s | curls two geo services through proxy-egress-uk; pushes whether the exit is GB. | ProxyEgressWrongCountry (`for: 45m`, two reads), stale (>90 min). | **Hourly**, `for: 105m`, stale > 3 h; 48 fewer external geo calls a day. Or a curl loop sidecar in the egress pod, which already runs a wg loop, to keep 30 min. | 24 | stacks/proxy/egress-country-probe.tf, alert_rules/vpn-egress.yaml | [ ] |
| 26 | servarr/qbittorrent-ratio-monitor | `*/30` | 48 | about 0 s (log span) | Pushes per-tracker ratios, re-applies the queue preferences, removes torrents dead for 3 days. | qbittorrent dashboard; QBittorrentDisconnected (`for: 10m`). A preference changed in the UI stays until the next run. | **Hourly.** | 24 | stacks/servarr/qbittorrent/main.tf | [ ] |
| 27 | technitium/dns-anomaly-monitor | `*/30` | 48 | about 1 s (log span) | Sums Technitium's last-hour stats over the three instances; pushes them. | DNSQueryRateDropped (24 h median baseline), DNSHighErrorRate, stale (>2 h). The stat is already a last-hour window. | **Hourly**, stale > 3 h. | 24 | stacks/technitium/modules/technitium/anomaly_monitor.tf, alert_rules/dns-anomaly-detection.yaml | [ ] |
| 28 | technitium/technitium-zone-sync | `*/30` | 48 | 16 s | Makes sure each zone exists on the replicas; keeps NOTIFY targets and SOA timers. | The replicas. NOTIFY moves changes in seconds and the replicas keep zones on PVCs, so this is a backstop. | **Hourly**, or into the merged technitium pod (H2). | 24 | stacks/technitium/modules/technitium/ha.tf | [ ] |
| 29 | tuya-bridge/saksii-poller | `*/30` | 48 | 25 s | Reads the watering controller's timers and run log from Tuya Cloud; posts them to ha-sofia. | The HA watering dashboard. A POSTed state is lost on an HA restart until the next run. | **Hourly**; half the Tuya Cloud calls. | 24 | stacks/tuya-bridge/saksii_poller.tf | [ ] |
| 30 | valia-sites/valia-sites-sync | `*/30` | 48 | 75 s | Mirrors Valia's Drive folders; deploys to Cloudflare Pages only when the content changed. | Valia: an edit goes live within 30 min today, within 60 min after. | **Hourly.** | 24 | stacks/valia-sites/main.tf | [ ] |
| 31 | nextcloud/nextcloud-watchdog | `*/30` | 48 | 25 s | Restarts Nextcloud on an Apache runaway; finishes an interrupted occ upgrade; clears a stuck maintenance mode. | Every Nextcloud user: these states caused 20 h outages. The move from `*/5` to `*/30` already accepted a 60 min worst case (MAINT_GRACE_MIN 30). | **Keep.** Hourly makes the worst case 90 min. | 0 | stacks/nextcloud/main.tf | [ ] |

## Hourly jobs with a cheap merge

| # | Jobs | Runs/day | Proposal | Saved/day | Terraform | OK? |
|---|---|---|---|---|---|---|
| H1 | tripit poll-flights, ingest-plans, watcher-sync, sound-autofill | 96 | Into `tripit-worker` (#16), same schedules. | 96 | stacks/tripit/main.tf | [ ] |
| H2 | technitium static-records, lan-anchor-sync, dynamic-updates | 72 | One hourly pod that runs them in turn as init containers, each with its own image (curl, kubectl, curl). Can also take #27 and #28. One failure stops the steps after it, so each step should report its own metric. | 48 | stacks/technitium/modules/technitium/{static_records,main,dynamic_updates}.tf | [ ] |
| H3 | immich/immich-download-truncation | 24 | Into `immich-probes` (#3). | 24 | stacks/immich/main.tf | [ ] |
| H4 | uptime-kuma external-monitor-sync, internal-monitor-sync | 48 | One job running both scripts in turn. | 24 | stacks/uptime-kuma/modules/uptime-kuma/main.tf | [ ] |

The other 19 hourly jobs stay as they are.

## Totals

| | CronJob-driven pods/day | change |
|---|---|---|
| now | 3,438 (3,337 scheduled, 101 from `scripts/tg`) | |
| after rows 1-31 | 1,164 | -2,274 (-66%) |
| after rows 1-31 and H1-H4 | 972 | -2,466 (-72%) |

| saving | rows 1-31 | with H1-H4 |
|---|---|---|
| pods/day | 2,274 | 2,466 |
| etcd writes/s (40 per pod) | 1.05 | 1.14 |
| etcd writes/day | 91,000 | 98,600 |
| node-disk writes/day (400 per pod, the midpoint of 300-1,000) | 910,000 (10.5/s) | 986,000 (11.4/s) |
| node-disk writes/day at 300 and at 1,000 per pod | 0.68 M to 2.27 M | 0.74 M to 2.47 M |

CronJob pods cost about 1.59 etcd writes/s today (3,438 x 40 / 86,400), so rows 1-31 take two thirds of that. Against etcd's 8.6 raft entries/s it is about 12%. The 1.05/s sits at the top of etcd-cuts.md's 0.75-1.1 estimate because it also counts the 101 `scripts/tg` runs and the archive probe added today.

## What the loops cost

| New resident process | Kind | Memory request (estimate, not measured) | Replaces |
|---|---|---|---|
| crowdsec-reconciler | new Deployment | 64 Mi | #1, #2 |
| immich-probes | new Deployment, 2 containers | 64 Mi | #3, #7, #14, H3 |
| redis-acl-sync | new Deployment | 32 Mi | #5 |
| post-boot-reconcile | new Deployment | 32 Mi | #13 |
| tripit-worker | new Deployment | 256 Mi (one Python sweep at a time) | #16, H1 |
| fixer-tick | sidecar in claude-agent-service | one tick's Python, not measured | #4 |
| netsec-alerts | container in netsec-agh | 16 Mi | #8 |
| wealthfolio chain | existing pg-sync crond | none new | #9, #18 |
| camera-cap | sidecar, only while the camera is on | 16 Mi | #6 |

About 0.5 GiB of new requests, on nodes where memory requests are the tight resource. Each loop also needs:

- **A heartbeat.** CronJobFailingRepeatedly only sees Jobs, so each loop pushes a last-success timestamp and gets a stale alert. #3, #5, #7 and #14 have one already; #1, #2, #4, #8, #13 and #16 do not.
- **A leak guard** where a bash loop forks kubectl (#1, #2): exit 0 every N loops, as kured's gate does since 2026-05-31. A container restart is a few pod-status and event writes, not a new pod.
- **No overlap.** One replica with Recreate, or supercronic's default, does what `concurrency_policy = "Forbid"` does now.

Hourly rows keep CronJobFailingRepeatedly working: its "3 or more failed in 6 h" still has 6 runs to count.

Each change also moves the docs that state the old interval (grep the job name: docs/agents/monitoring.md, docs/runbooks/, the comment at the schedule).

## Not in this list

- **Cloud `p-*` namespaces** (owned by the Cloud app): 3 namespaces, 1 CronJob (`p-fleet-boot/cron-not-seen`, daily), 1 run/day.
- **Suspended frequent CronJobs** that would add 1,056 pods/day if resumed: `tts/chatterbox-demand-gate` (`*/3`, 480), `tts/chatterbox-vram-guard` (`*/5`, 288), `opportunistic-nodes/remove-offline` (`*/5`, 288). If they come back, they should come back as loops.
- **Trivy's 392 scan pods/day** are not CronJobs. Of the vulnerability reports made in the last 24 h, 295 were for ReplicaSets and 45 for CronJobs, so rollouts drive them, not CronJob runs.

## Sources

- Live: `kubectl get cronjobs,jobs -A -o json` (/tmp/node-iops/cj/), Loki apiserver audit 24 h (Job creates per CronJob, `scripts/tg` creates), Pushgateway metrics for activity (csi ghosts, mam janitor, post-boot reconcile), Loki job logs (internal-view-sync "0 changes", servarr, fixer-tick).
- Scripts: /tmp/node-iops/cj-scripts/inv.py (runs/day per schedule, run times), totals.py.
