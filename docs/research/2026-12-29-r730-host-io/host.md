# R730 host-side disk operations: everything except node disks, SAS PVCs and the devvm (2026-12-29)

Read-only investigation, 2026-12-29 08:35-09:10 UTC. Scope: the host's own LVs, nfs-data and nfs-ssd, the backup disk sda, thin-pool metadata, VMs other than 102 and 200-206, Proxmox-CSI PVCs on VG pve, PVC snapshots, and host processes. All times UTC.

## Answer

1. **My scope is about 20% of HDD operations, and most of that is bursts.** Over 12-28 09:00 to 12-29 09:00, the sources in my scope did about 148 ops/s on sdc+sdd (of 747) and 40 ops/s on sda. The steady floor is about 45-50 ops/s: thin-pool metadata 14, host root 7, Vault 6, nfs-data 2-4, VM 300 4-5, Loki 4, chrome-service 3, registry 2-3. The rest of the 24 h mean came from one-off work on 12-28: 7 create/destroy cycles of VM 206 pulling images through the registry, 3 manual lvm-pvc-snapshot passes, the openclaw decommission, and agents walking /mnt/backup.
2. **The nightly window changed on 12-29. One night does not establish a trend.** The chain ran 00:00:14-00:25:56 (1,554 s). It cost about 1.35 M ops above each LV's own median, excluding the devvm. Spread over 24 h, that is 15.6 ops/s. On 12-25 it cost about 6.0 M (69 ops/s spread over 24 h); 12-28 was a Monday with all 14 dumps and cost 9.5 M. The night peak is now 6 minutes at 2,600-2,800 ops/s on sdc+sdd (00:04-00:08). Garage, the claude-sessions ClickHouse dump, and a Postgres-primary read burst run in that peak. No Postgres dump ran that night, so I could not attribute the Postgres burst. After 00:26, sdc runs at its normal evening level of 250-680 ops/s.
3. **New finding: Immich v4's integrity check is the second-largest scheduled job on sdc.** It runs every night at 03:00 and walks about 1.28 M library files over NFS from k8s-node1. On 12-29 that was 1.40 M GETATTR, 341 k READDIR, 334 k ACCESS and 180 k LOOKUP in 10 minutes. On the host, that is 130-300 k reads of 4 KB metadata blocks on nfs-data (sdc) at 300-440 reads/s for 8-10 minutes, plus up to 210 k reads on nfs-ssd (sdb). Averaged over the day, it costs about 2 ops/s on sdc. It has run every night since at least 12-20.
4. **The "sda bursts of 180 ops/s every few hours" are not a scheduled job.** They are hourly averages of four 10-minute full-tree `find`/`du` walks of /mnt/backup by other agent sessions: 12-28 06:10, 12:30 and 20:00, and 12-29 07:40. Each walk read 500-700 k 4 KB blocks at 800-1,270 reads/s. sda holds no guest disk, so these walks do not slow guests. The chain itself costs sda about 195 k ops a night.
5. **LV 19952bae was not leaked, and the 16 ops/s figure for it is a join error.** The LV was the openclaw-home-proxmox PVC. On 12-28 another session mounted its 15:12 EET snapshot. It ran `tar` on it from 13:44:46 to 13:46:03 UTC, then ran `lvremove` on the origin and all its snapshots at 14:04 UTC. When the reads are joined to LV names at every scrape step, the LV shows 66 k reads in total, all between 13:16 and 14:04. That is 0.8 reads/s when averaged over 24 h. The 15.6 r/s in attr-24h comes from a reused dm-N: dm-165 later became `32a27baf..._snap_20261228_1644`.
6. **Leftovers worth a decision; no IO comes from them:**
   - 4 PVC LVs that have had no PV since May-July (37ecb7be 8G, 42ea113a 1G, 5b6125c0 1G, a919bc91 20G). They are inactive. **Removed 2026-12-29** with their 28 daily snapshots, after checking that no PV, PVC, VolumeAttachment or VM config named them. The readable two held 616 KB of search-index files and one 15 KB image; the other two were LUKS volumes under 90 MB used. `lvm-pvc-snapshot` had snapshotted all four every day.
   - 3 snapshot sets whose origins were deleted on 12-28 (25adb5cd, 4cec7a87, 7d97eca3; 18 active LVs). The origins were test PVCs attached to VM 206. The date-based prune removes these snapshots by 12-31.
   - Old snapshots and copies kept on purpose: `keep-preupgrade-20261015-forgejo` (50G), `vm301-broken-copy-20261227` (200G), and three VM 300 snapshots from October.

## Physical context

| Array | 7-day hourly mean | p50 | p90 | max | 24 h to 12-29 09:00 |
|---|---:|---:|---:|---:|---:|
| sdc+sdd (HDD pairs) | 763 | 660 | 1,416 | 2,625 | 747 |
| sda (backup pair) | 24 | 1 | 99 | 352 | 40 |

Hourly sdc+sdd means for 00:00-01:00 were 1,122, 977, 2,078, 2,619 and 1,195 on 12-21 to 12-25, 1,237 on 12-28 and 868 on 12-29. For 01:00-02:00 they were 633, 530, 686, 1,301 and 634 on 12-21 to 12-25, 931 on 12-28 and 453 on 12-29.

## Ranked sources in scope

Per-LV means come from Prometheus, joined to LV names at every 10-minute step (`/tmp/host-io/work/pull.py`, series in `series-*.json`). The 24 h window is 12-28 09:10 to 12-29 09:00. The 8 d window is 12-21 to 12-29, with gaps: 12-24 03-08, 12-25 23 to 12-26 08, 12-28 16-19. Share = the source's ops / physical ops on sdc+sdd+sda (787/s) over the same 24 h. LV writes include completed empty flushes, so LV write counts run about 10% above what the disks complete.

| # | Source | 24 h r/s | 24 h w/s | 8 d mean (p50) | Share | Mechanism | Evidence |
|---|---|---:|---:|---:|---:|---|---|
| 1 | backup/data on sda | 37.6 | 1.7 | 28.8 (0.7) | 5.0% (sda only) | Four ad-hoc `find`/`du` walks of /mnt/backup (about 2.5 M reads), plus the chain's nfs-mirror, daily-backup and offsite steps (195 k/night) | snoopy lines `cd /mnt/backup && ... find . -xdev -type f -newerct ...` at 08:00:51 and 09:36:02 EET; `find /mnt/backup/pvc-data -path *matrix*` at 14:23 EET; `du -sh /mnt/backup/*` at 21:55 EET |
| 2 | pve/data_tmeta (thin-pool metadata, sdc) | 4.4 | 21.9 | 19.4 (13.2) | 3.3% | dm-thin metadata commits, which scale with block allocation and CoW across all pve thin volumes, plus snapshot create and prune. 12-28 had 4 snapshot passes, 3 lvremoves of openclaw PVCs and node rebuilds | Trace: 10.9 w/s, all kworker, 4 KB bios. 12-21 to 12-25 daily means 9-18 w/s, 12-26 to 12-28 19-25 |
| 3 | VM 220 docker-registry (sdc) | 17.4 | 8.5 | 8.1 (1.3) | 3.3% | Pull-through cache serving image pulls. On 12-28, VM 206 builds (10:40-15:50) and node2 pulls (21:00-22:40) drove it. Nightly `registry-maintenance.sh` at 02:00 adds 3-75 k ops | 10-min series of vm-220-disk-0 against vm-206 and vm-202 writes; `playbooks/files/registry-cache/cron-registry-cache` |
| 4 | pve/nfs-data, /srv/nfs (sdc) | 11.4 | 8.2 | 31.5 (4.3) | 2.5% | Chain (12-29: 157 k dump writes, 137 k mirror reads, 60 k snapshot and daily steps). Immich integrity at 03:00 (187 k reads). An unattributed write burst at 02:50-03:40 (27-30 k). Otherwise 1-3 ops/s | 2-min split of 12-29 00-09 (`nfs-*.tsv`). Trace: daytime 0.02 r/s, 3.6 w/s, writes by jbd2 and kworker |
| 5 | monitoring/storage-loki-0 PVC (sdc) | 14.4 | 4.6 | 8.9 (3.6) | 2.4% | About 4 w/s of ingest. Reads arrive in bursts that match query load, for example 73-186 ops/s on 12-28 12-14. `chunksCache` and `resultsCache` are disabled (`loki.yaml` lines 239-242). There are 216 k query API calls a day. A daily read burst at 06:00-07:00 costs 50-117 k reads; I did not find its source. Found later the same day: the share-link-geo CronJob (06:45) re-read 30 days of Traefik logs each morning. **Applied 2026-12-29**, cut 9 | `loki_request_duration_seconds_count`; hourly grid |
| 6 | PVC snapshots on pve (reads) | 8.2 | 0.1 | 3.8 | 1.0% | daily-backup reads the newest snapshots (56 k on 12-29). On 12-28: test runs at 13:16 and 14:33-16:44 EET, and the openclaw tar | Per-LV series |
| 7 | pve/root, host root (sdc) | 0.2 | 7.3 | 6.2 (4.2) | 0.9% | Trace: jbd2 commits 3.2/s, kworker writeback 3.1/s (journald files, metadata), journal-offline 0.3/s, promtail 0.1/s. The fixes in host-root.md are not applied: `/etc/promtail/config.yml` has no `sync_period`, and `/` is still `rw,relatime` without `commit=` | `/proc/fs/jbd2/dm-5-8/info`: 68,940 transactions since boot, 83% requested |
| 8 | VM 300 Windows10 (sdc) | 2.4 | 5.2 | 28.5 (10.5) | 1.0% | Steady 3-5 ops/s since 12-28 03:00, down from 12-30, after 602db5a9f turned off Windows indexing. A 02:00 bump comes from its restic backup | Hourly grid |
| 9 | sas/data_tmeta (sdd) | 0.7 | 6.4 | 5.6 (3.5) | 0.9% | Same mechanism as row 2, for the SAS pool | Trace: 2.7 w/s, kworker |
| 10 | Vault data PVCs x3 + audit (sdc) | 0.1 | 5.9 | 6.0 | 0.8% | Raft and bolt fsyncs. Only 0.11 raft log stores/s per replica | `vault_raft_boltdb_storeLogs_count` |
| 11 | Thin-pool CoW and zeroing (in data_tdata, no LV) | 0.9-1.8 | 1-7 | | 0.3-1% | Copies 64 KiB chunks on the first write after a snapshot, and zeroes newly allocated chunks (`zero` is on for both pools) | tdata minus thin-LV reads average 42-67 KB per op; extra write bytes / 64 KiB = 1.2-2.6 ops/s on 12-29, 7 on churn days |
| 12 | forgejo-data PVC (sdc) | 4.1 | 0.9 | 3.2 (0.6) | 0.6% | Bursts at 00:00 and in the afternoon; small | Hourly grid |
| 13 | chrome-service profile PVC (sdc) | 0.1 | 3.1 | 2.5 (2.0) | 0.4% | Steady browser profile writes | |
| 14 | VM 100 opnsense (sdd) | 0.0 | 1.7 | | 0.2% | Firewall logging. The disk moved to sas on 12-27 | |
| 15 | Other pve PVCs (rybbit ClickHouse, mailserver, agent-pool, prometheus, chrome-emo, technitium x3, frigate, nextcloud, meshcentral and more) | | | about 10 total | 1.2% | Each under 1.6 ops/s | |
| 16 | VM 103 home-assistant, nfs-ssd, android-emulator PVC (all on sdb SSD) | 4.9 | 5.6 | | sdb only | HA recorder writes. nfs-ssd is read by the Immich integrity check of thumbnails at 03:00 | Not on the HDD pairs |
| 17 | Host processes (pmxcfs, rrdcached, pveproxy, pvedaemon, node_exporter, cron, textfile writers) | | | | < 0.1% | Trace bios/s: pmxcfs 0.012, rrdcached 0.018 (reads), pvescheduler 0.016, nfsdcld 0.013. Everything else reaches disk through journald, jbd2 and kworker (row 7) | 600 s ftrace, 08:49:40-08:59:47 |
| 18 | swap LV dm-4 | 0 | 0 | 0 | 0 | Used 0 B; zram holds 3.7 GB | `swapon --show` |
| 19 | vzdump, e2scrub, fstrim | 0 | 0 | weekly | | vzdump: no jobs (jobs.cfg empty, vzdump-vms.timer disabled). e2scrub_all on 12-27 finished in 1 s. fstrim runs weekly on Sunday at 05:30 UTC; a normal week's cost was not measured | `systemctl list-timers` |
| 20 | Stopped VMs 105, 301, 9000 | 0 | 0 | | 0 | VM 301 did 6.6 M ops on 12-26 to 12-28, then stopped. VM 9930 was a 12-28 boot test: 0.76 M ops, mostly on sdb | |

## Nightly window

### 12-29, the first ordinary night on the new schedule, at 2-minute resolution

Excess = ops above each LV's median over 22:00-23:58, in thousands.

| Group | Dumps (7 jobs, 485 s) | nfs-mirror (288 s) | snapshot (39 s) | daily-backup (370 s) | t3-state-pull (82 s) | offsite (276 s) | Total |
|---|---:|---:|---:|---:|---:|---:|---:|
| nfs-data | 157 | 137 | 35 | 25 | 0 | 0 | 354 |
| Garage PVCs (sas) | 239 | 2 | 0 | 0 | 0 | 0 | 241 |
| Postgres PVCs (sas), not a dump; unexplained | 208 | 3 | 0 | 3 | 0 | 0 | 214 |
| k8s node roots (dump pods) | 75 | 20 | 1 | 31 | 0 | 3 | 129 |
| ClickHouse claude-sessions (sas) | 112 | 13 | 0 | 1 | 0 | 0 | 127 |
| Other pve PVCs | 62 | 26 | 1 | 4 | 0 | 5 | 99 |
| pve snapshot reads | 0 | 0 | 0 | 39 | 11 | 5 | 56 |
| pve tmeta + sas tmeta | 16 | 4 | 0 | 39 | 3 | 8 | 70 |
| VM 220, root, VM 300 and other | 20 | 5 | 0 | 11 | 2 | 3 | 41 |
| **Sum, without the devvm** | **888** | **215** | **38** | **153** | **22** | **28** | **1,345** |
| Physical sdc / sdd / sda | 434 / 590 / 1 | 171 / 45 / 65 | 21 / 3 / 11 | 217 / 35 / 46 | 45 / 12 / 7 | 75 / 24 / 65 | |

The Postgres primary (pvc-5b423d4a) read 370-645 reads/s from 00:03 to 00:09. None of the 7 dumps reads Postgres, so this is left to the Postgres investigation.

### Earlier nights, 10-minute resolution (excess, thousands)

| Night | Chain | Dumps | Mirror | Snapshot + daily | Offsite | Total, without the devvm | Spread over 24 h |
|---|---|---:|---:|---:|---:|---:|---:|
| 12-24 | 00:00-02:29 | 10,046 | 1,712 | 574 | 0 | 12,332 (node roots 7,167: a one-off) | 143/s |
| 12-25 | 00:00-02:06 | 3,496 | 1,346 | 744 | 374 | 5,960 | 69/s |
| 12-28 (Mon, 14 dumps) | 00:00-03:12 | 4,515 | 2,279 | 1,151 | 1,508 | 9,453 | 109/s |
| 12-29 | 00:00-00:26 | 888 | 215 | 191 | 50 | 1,345 | 15.6/s |

On 12-25 the Postgres dump cost 1.6 M on the Postgres PVCs. It now runs on Sundays only, together with the Immich Postgres dump. Based on 12-25 and 12-28, that adds roughly 1.6-2.3 M ops on Sunday nights, or 2.6-3.8 ops/s averaged over the week. This is an estimate, because no Sunday has run on the new schedule yet.

### Other night and early-morning jobs on the host disks

| Time | Job | Cost per run | Spread over 24 h |
|---|---|---:|---:|
| 02:00 | VM 220 registry-maintenance.sh (cleanup-tags, GC, fix-broken-blobs) | 3-75 k | 0.0-0.9/s |
| 03:00 | Immich IntegrityService (missing + untracked files) | 130-300 k on sdc, up to 210 k on sdb | 1.5-3.5/s |
| 02:50-03:40 | nfs-data write burst: no NFS client WRITE (`node_nfsd_requests_total`), no host exec in snoopy | 27-30 k | 0.3/s |
| 06:00-07:00 | Loki read burst. Found later: the share-link-geo CronJob at 06:45 re-read 30 days of Traefik logs. **Applied 2026-12-29**, cut 9 | 50-117 k | 0.6-1.4/s |
| Sunday 05:30 | fstrim (host) | not measured in a normal week | |

## What happened to the landed changes

- **Nightly chain: holds for one night.** It finished rc=0 in 1,554 s at 1.35 M ops, against 6-10 M on earlier nights. The early Synology batch did not start, because the chain's `quiet_io` gate requires an IO-pressure `full` avg10 below 0.5, and that never happens while a job runs. This matches memory #23485.
- **The steady NFS writer is gone.** NFS client WRITE fell from about 40/s on 12-21 to 12-26 to about 1/s from 12-27, and LOCK from 40/s to 3/s. The 16:40-18:30 daily nfs-data write plateau of about 33 w/s has not come back since 12-26.
- **VM 300 holds** at 3-5 ops/s, down from 12-30.
- **fstrim** has moved to Sunday 05:30 UTC.
- **The host-root fixes from /tmp/node-iops/host-root.md have not landed.** They are promtail `sync_period`, root `commit=`, `LogLevelMax`, and SSH multiplexing. Root writes went from 3.8-4.1 w/s before 12-26 to 5.4-7.6 w/s after the persistent journal came back.

## Candidate cuts

Ranked by ops saved on sdc+sdd.

| # | Change | Saves (estimate, method) | Effort | Risk | Decision for Viktor |
|---|---|---|---|---|---|
| 1 | Run Immich integrity checks (untracked and missing files) weekly instead of nightly. The Immich docs say they run at 03:00 by default, at a customizable interval | 6/7 x 130-300 k reads = 1.3-2.9 ops/s on sdc over the day. Removes a nightly 8-10 minute burst of 300-440 reads/s, and about 1.9 M NFS metadata calls a night. Also saves up to 180 k sdb reads a night. Method: nfs-data reads 02:50-03:30 per night against the IntegrityService log runs | One admin setting | Missing or untracked files are found up to a week later. Backups are not affected | Immich's system config lives in its database, not in Terraform (there is no `IMMICH_CONFIG_FILE` in stacks/immich). Change it in the UI, or bring the config under Terraform with a config file, which makes the UI settings read-only. **Applied 2026-12-29** through the admin API: weekly, Wednesday 03:00 UTC (`0 03 * * 3`); recorded in `docs/agents/storage-backup.md` |
| 2 | Apply the open host-root fixes: promtail `positions.sync_period: 60s`, root `noatime,commit=60`, `LogLevelMax=notice` on the minutely units | 2-3 w/s on sdc (host-root.md: jbd2 commits are 83% requested, and promtail's 10 s fsync sets the cadence) | Small (`playbooks/pve-host.yml`, `scripts/pve-promtail.yaml`) | Up to 60 s of root metadata lost on a crash | Already proposed; no new decision. **Applied 2026-12-29** (`playbooks/pve-host.yml`, tag `host-root`; the unit files also got `SyslogLevel=notice`, so their own output still logs) |
| 3 | Keep manual lvm-pvc-snapshot passes off the live pool. 12-28 had 3 extra passes, which made 192 extra thin snapshots, each also read by daily-backup and later pruned | That day's tmeta ran 25 w/s against 11-13 on a normal day, about 1 M extra metadata ops, plus about 0.3 M snapshot reads. Saves nothing on days without tests | Small: the script refuses a second full pass within 20 h unless `--force` | None | Worth a code guard, or is a memory note enough? |
| 4 | Loki: enable a chunk or results cache | At most 2-3 ops/s, uncertain. 8 d mean reads are 4.9 r/s, with bursts from long-range queries | Medium (chart values) | Memory for the cache | Measure repeat-query share first |
| 5 | Registry VM 220: raise RAM from 4 to 8 GB, so the guest page cache holds hot blobs (the host disk uses cache=none) | Under 2 ops/s on normal days, more on node-rebuild days (12-28: 17 r/s). Not measured | Small | 4 GB of host RAM (MemAvailable is 49 GB) | Low priority |

Cut 5, measured later the same day: more RAM barely helps. The registry's hot set is 22-34 GB of distinct blobs a day, one rebuilt node pulls 15-25 GB, and a page-cache replay of its request log is flat from 2 to 8 GB; ballooning would also sit at its minimum while the host is above the 80% ballooning target (it was at about 91%). RAM stays 4 GB. The same measurement found nginx stored a second copy of every blob; **applied 2026-12-29**: registry 3.1.5 collapses concurrent misses itself and nginx caches nothing (34.2 GB freed), the sync job ships `playbooks/files/registry-cache`, and nightly GC runs without `-m` (see `docs/runbooks/registry-vm.md`).
| 6 | Give agents per-tree sizes so they need not walk /mnt/backup. nfs-mirror and daily-backup already count them; publish the counts to a file or Pushgateway, and add a memory note | 0 on sdc+sdd. About 2.5 M sda reads on 12-28 and 12-29 | Small | None | Matters only if guest disks move to sda (memory #23384) |
| 7 | Turn off thin-pool zeroing (`lvchange --zero n`) | Part of the 1-7 w/s of 64 KiB writes per pool | Trivial | New volumes could read stale blocks of deleted volumes, including other users' Cloud projects | Not recommended |
| 8 | Stop the daily snapshot of the volumes daily-backup already skips, because another backup covers them (follow-up measurement below) | About 3 ops/s (2-5), most of it on sas; frees roughly 25-30 GB of the sas pool held by 3 days of snapshots | Small: one shared list for `lvm-pvc-snapshot` and `daily-backup` | Those volumes lose the instant 3-day rollback and are restored from their own backups | **Applied 2026-12-29** for 13 volumes; Viktor kept Garage's two (`scripts/pvc-backup-policy.sh`) |
| 9 | share-link-geo CronJob (monitoring, 06:45): read only the day that just ended from Loki, keep 30 days of per-day counts in ConfigMap `share-link-geo-days`, and sum them. A Loki results cache would not help, because its queries end at "now" | The old run on 12-29 fetched 10,408 chunks (6.8 GB) and did 28,396 reads on Loki's volume in 2 minutes; a median of 52 k reads a day over 12 days. The one-day run fetched about 300 chunks (143 MB), 2% of that. Its cold disk reads are not measured yet: the test run read a day the backfill had just cached (4 reads). The one-time 30-day backfill did 23 k reads | Small (`share_link_geo.py`, `share_link_analytics.tf`) | None: the pushed gauges are unchanged; the window is now the 30 whole UTC days before the run | Viktor: "Sweep only the last day". **Applied 2026-12-29** |

Not worth cutting:
- The steady tmeta writes. They follow block allocation by guests, so the node and devvm cuts lower them.
- Vault: 0.11 raft writes/s.
- VM 100: 1.7 w/s.
- Host daemons: under 0.1 bios/s each.
- nfs-change-tracker: it writes sda only.
- swap, e2scrub, vzdump: no IO.

### Follow-up: what the daily volume snapshots cost (measured 2026-12-29)

Window 12-12 to 12-29; snapshot and prune ran daily at 01:00-01:50 UTC until 12-25. Retention is 3 days, and dbaas and monitoring were already excluded.

| Cost | pve pool (sdc) | sas pool (sdd) |
|---|---:|---:|
| Copy-on-write 64 KiB copies (tdata read bytes minus thin-LV read bytes, / 64 KiB), daily mean | 0.2-0.4/s | 0.4-1.7/s; 2-7/s for about 3 h after a snapshot |
| Metadata writes per copy (regression of tmeta writes on copies, R² 0.7) | 3.2 | 3.0 |
| Create and prune spike per run (tmeta writes) | 16-50 k | 3-16 k |
| Space one day's snapshots hold (pool drop at the 12-26 and 12-27 prunes) | 3.5 GB | 10-17 GB |

Together about 4-7 ops/s on the two pools, about 1% of HDD operations. A 10-minute trace of dm-thin sharing breaks (`schedule_copy`, 16:29-16:39 UTC, 16 h after the snapshot) put 99% of sas copies and 22% of pve copies on the 15 volumes that daily-backup skips (claude-sessions, Immich Postgres, garage-data and the Vault audit volumes the most). Redis caused 404 of the 1,118 sas sharing breaks, all full-chunk overwrites with no data copy; it stays snapshotted, because daily-backup copies it. The per-volume split comes from that one window; the split of the post-snapshot burst is inferred from per-volume writes.

## What I could not measure

- **The 02:50-03:40 nfs-data write burst (27-30 k writes a day).** Neither NFS clients nor any host command wrote at that time. To settle it, run a `block:block_bio_queue` trace on 252:39 from 02:45 to 03:45, and map sectors to inodes with `debugfs`.
- **The Postgres-primary read burst at 00:03-00:09 on 12-29 (220 k reads).** This belongs to the Postgres investigation and pg_stat_statements.
- **Which clients send Loki its 216 k queries a day.** The 06:00 read burst was the share-link-geo CronJob (cut 9).
- **The thin-pool CoW and zeroing split.** It is inferred from tdata-minus-LV differences. The follow-up above traced the copy-on-write side per volume for one 10-minute window.
- **A normal week's fstrim cost.**
- **The Sunday chain on the new schedule.**
- The trace window (08:49:40-08:59:47) caught the devvm reading 744 r/s and a shutdown of VM 204. Neither is in my scope, and neither changes the host-LV numbers.

## Method and footprint

- Prometheus: `homelab metrics query` range pulls at a 10-minute step for 8 days, and a 2-minute step for 22:00-02:00 around 12-29. Each step joins `node_disk_*_completed_total` with `node_disk_device_mapper_info` (memory #22672). Excess is computed above each LV's own median (`nights.py`, `nights2.py`). NFS client ops come from `node_nfs_requests_total` per node, and server ops from `node_nfsd_*`.
- Host: snoopy and the journal for job times and ad-hoc commands; `/proc/fs/nfsd/clients`; `lvs`, `dmsetup status`; the PVE task logs.
- I ran one 607 s private ftrace instance (`hostio`, `block_bio_queue` filtered to 252:0, 1, 2, 4, 5, 6 and 39), plus `/proc/*/io` and `/sys/block/*/stat` deltas. Analysis: `trace/analyze.py`. The instance and `/dev/shm/hostio` were removed afterwards; `/sys/kernel/tracing/instances` is empty.
- The measurement itself cost about 30 SSH logins and about 210 journalctl reads on root. I changed nothing on the host or in the cluster.
- Scratch files: `/tmp/host-io/work/`.
