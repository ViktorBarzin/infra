# SAS mirror (sdd, VG `sas`): what generates disk operations (2026-12-29)

Read-only investigation, 2026-12-29 08:35-09:15 UTC. Main window: the last 24 h, 2026-12-28 09:00 to 12-29 09:00 UTC, the same window as `attr-24h.txt`. Prometheus has no data for 12-28 16:00-19:00, so hourly averages use 21 h.

## Answer

- **The disk did 220 physical ops/s** (99 reads, 121 writes, 20% busy). The SAS volumes add up to 248, because each guest fsync shows up as an empty write on the volume. sdd runs in write-through mode (`/sys/block/sdd/queue/write_cache`), so the kernel finishes those flushes without sending them to the disk. Volume writes total 149 w/s, but sdd shows 121. In a 20 s sample, the volumes wrote 85.5 w/s, the pool 60 and sdd 56. So the write numbers in `attr-24h.txt` overcount fsync-heavy volumes: Postgres by about 11.5 w/s per instance, MySQL by 3, Redis by 1. sdc also reports write-through, so the same check applies to the pve VG.
- **Postgres is about 53% of the disk**: about 116 of 220 physical ops/s, split almost evenly between the primary and the replica.
  - **Steady writes are WAL commit fsyncs.** Each instance does about 11-12 small WAL writes a second.
    - On the primary, committing backends make them: goldmane_edges 2.3/s, authentik 2.2/s, the WAL writer for the four async-commit databases 2.1/s, crowdsec 1.0/s, then chess_coach, cloud, nextcloud, wealth, jobs and basket at 0.3-0.6/s each.
    - **The replica's WAL receiver writes and fsyncs each chunk as soon as the primary flushes it**: 11.8 writes and 11.8 flushes a second.
    - **Restartpoints rewrite the same pages, and at night more of them** than the primary's checkpoints: 65-133k buffers against 43-56k. That is why the replica writes as much as the primary (38.5 against 40.2 volume w/s).
  - **Primary reads now come only from batch jobs.**
    - Last 12 h: 35 r/s on average. Wrongmove's night pipeline was 49% of it, Dawarich 37%, and everything else about 5 r/s.
    - The cuts since Dec 27 show up:
      - The 00:00 dump hour dropped from 239-439 r/s to 62.
      - The 06:00 Dawarich recount dropped from 28-60 r/s to 1.
      - The :17 Wrongmove image check dropped from 15-36k reads a run to 0-1k.
      - The Dawarich achievements hour dropped to 2 r/s.
    - The payload-hash change did not cut reads: 0.75 blocks per upsert, against 0.63 before.
  - **Replica reads (31.6 r/s) were three one-off events, not normal load**: a base backup after the 21:19 switchover (650k reads), a hand-run `pg_dump` inside the replica pod at 13:00 (about 640k) and two replica restarts during node work (about 460k at 21:35). On normal days the replica reads 1-10 r/s.
- **The rest of the disk:**
  - **renovate-cache, 12.5 r/s.** Every hourly Renovate pod mounts the volume cold and reads about 62k small blocks.
  - **Garage metadata, 9.4 r/s and 8.5 w/s.** 44% of the reads are Wrongmove listing all 190k image objects every hour. Each metadata row Garage changes costs about 25 disk writes.
  - **buildkitd, 7.5 r/s and about 8 w/s**, in bursts of 100-180k writes during fallback builds.
  - **ClickHouse, about 14 w/s.** It writes 464 new parts and 15k files an hour, and 37% of its writes are filesystem journal.
  - **MySQL, about 8 physical w/s.** Uptime Kuma changes 4.3 rows/s, which turns into 9.8 page writes/s, because idle flushing writes every dirty page within about 25 s.
  - **Redis, about 5 w/s.** The append-only file is fsynced every second.

## Ranked sources, 24 h (12-28 09:00 to 12-29 09:00 UTC)

"Volume" is the host LV counter. "Physical" removes the guest flushes measured by tracing. The share is of the 220 physical ops/s on sdd.

| # | Source | Reads/s | Writes/s (volume) | Physical ops/s | Share | Mechanism | Evidence |
|---|---|---:|---:|---:|---:|---|---|
| 1 | Postgres primary (pg-cluster-v18-1 until 21:19, then -2) | 29.7 | 40.2 | ~58 | 26% | Reads: Wrongmove night sweeps and enrich (02-05), Dawarich batch jobs (00:00 cache preheat, toponym refresh), plus 1 to 5 r/s steady. Writes: about 11.5 WAL write+fsync pairs a second from commits, hourly checkpoints (15-56k buffers each), filesystem journal 1.7-2.7/s, kernel writeback 1.5-2.4/s | host `node_disk_*` per LV, split by `cnpg_pg_replication_in_recovery`; bpftrace `block_bio_queue` on node1 dm 252:11, 2 windows |
| 2 | Postgres replica | 31.6 (normal day 1-10) | 38.5 | ~58 (normal ~37) | 26% | Writes: the WAL receiver writes 11.8/s and flushes 11.8/s; restartpoints write the same dirty pages. Reads: the timeline-25 base backup at 23:07-23:21 (650k), a manual pg_dump at 13:xx (about 640k), catch-up after restarts at 21:35 and 22:14 | ftrace on node2 dm 254:11; `kubectl get backups`; postgres log (`pg_dump`, "conflict with recovery", 13:56) |
| 3 | Garage meta (`garage-meta-encrypted`) | 9.9 | 8.9 | ~18.8 | 8.5% | LMDB metadata. Reads: Wrongmove's hourly retention job at :17 lists all 190k objects (44% of reads, 16-120k reads a run when the cache is cold), and the backup walks at 00:xx and 19:xx (about 75k each). Writes: copy-on-write B-trees, about 25 volume writes per table row, about 125 per S3 write | raw counters on dm-266 by minute of the hour; `table_internal_update_counter`, `api_s3_request_counter`; `retention.server.ts` |
| 4 | buildkitd cache | 6.0 | 10.1 | ~16 | 7.3% | BuildKit for the in-cluster fallback runner: layer unpack, snapshots, export, GC. Bursts of 100-180k writes an hour during builds, idle otherwise. New on SAS since 12-27 | dm-13 raw counters by hour |
| 5 | ClickHouse (`claude-sessions-data-encrypted`) | 2.3 | 13.5 | ~15.5 | 7.0% | 464 parts and 15,061 files created in an hour (netsec.eve 53% of the files, 440 files a part), Vector flushing every 60 s, then merges. 22.4 writeback writes/s and 13.4 journal writes/s at the guest, merged to 15.5/s at the host. Reads come from analytic queries (25 r/s during one query in the trace window) | `system.parts` (modification_time, files); ftrace on node5 dm 254:4 |
| 6 | renovate-cache | 13.7 | 1.3 | ~15 | 6.8% | The `renovate` CronJob runs at :47 hourly, and a fresh pod mounts the volume with a cold page cache. A full run reads about 62k blocks of 4.7 KiB in 4-8 min; about 17 runs a day do the full scan (1.08M reads/day) | dm-297 raw counters; job start times; `config.js` `persistRepoData`, `repositoryCache` |
| 7 | MySQL (`data-mysql-v26-0`) | 0.1 | 10.8 | ~7.8 | 3.5% | Uptime Kuma heartbeats and stat tables: 4.3 row changes/s turn into 9.8 page flushes/s of 16 KiB with O_DIRECT, plus 3.9 data fsyncs/s. Checkpoint age is 115 KB of a 1 GiB redo log | `SHOW GLOBAL STATUS` twice, 415 s apart; ftrace: `ib_pg_flush_co` 9.2 w/s, flushes 3.1/s |
| 8 | Garage data | 3.5 | 3.8 | ~7.3 | 3.3% | Blocks for Postgres WAL segments and base backups (one base backup took 120k writes), Wrongmove images; nightly backup reads (151k at 00:00) | dm-264 raw counters by window |
| 9 | Redis (`data-redis-v2-0`) | 1.0 | 5.8 | ~5 | 2.3% | AOF fsync every second (tv app is about 98% of AOF bytes; AOF 585 MB), RDB every hour | `INFO persistence`; `stacks/redis/modules/redis/main.tf` |
| 10 | Small: opnsense VM disk 1.7 w, renovate-apps-cache 1.7, snapshot reads 1.1, Immich Postgres 0.7 | | | ~5 | 2% | | `attr-24h.txt` |

Disk time points the same way. Summed read and write latency over 24 h ranks pg-cluster-v18-1 first, then buildkitd, pg-cluster-v18-2, ClickHouse, Garage data and renovate-cache. Random reads cost the most: 04:00-05:00 was 47% busy at 288 ops/s, while 00:00-01:00 was 30% busy at 446.

## Postgres

### Reads: who misses the cache now

Primary host reads by hour of day. Pre-change days are 12-14 to 12-25; 12-29 is after the cuts.

| Hour (UTC) | Before (12-14..12-25) | 12-28 | 12-29 | What |
|---|---:|---:|---:|---|
| 00 | 239-439 | 206 | 62 | Nightly pg_dump (weekly since 12-28 22:16), Dawarich `Cache::PreheatingJob` |
| 01 | 11-39 (265 on 12-27) | 49 | 2 | Dawarich achievements, 01:30 |
| 02-04 | 28-176 | 65 / 73 / 120 | 39 / 56 / 113 | Wrongmove sweeps (02:00-03:30) and enrich |
| 06 | 28-60 | 34 | 1 | Dawarich 6-hourly points recount (autovacuum at 1% since 12-28) |
| 0-8 average | 54-204, typically about 95 | 70 | 35 | |

Last 12 h on the primary (pg-cluster-v18-2), host reads split by each database's share of `blk_read_time` per hour:

| Database | Host reads | Share | Per second |
|---|---:|---:|---:|
| wrongmove | 743k | 49% | 17.2 |
| dawarich | 564k | 37% | 13.1 |
| authentik | 47k | 3% | 1.1 |
| all others | 169k | 11% | 3.9 |
| total | 1.52M | | 35.2 |

**Wrongmove, night of 12-29.** These are deltas of cumulative `pg_stat_statements` on pg-cluster-v18-2 against the 12-27 14:16 snapshot. No snapshot exists from just before 02:00, so these are approximate.

| Statement | Blocks read |
|---|---:|
| listings + `listing_payloads.payload` batch select | about 214k |
| batch upsert CTE (`jsonb_to_recordset`) | about 123k |
| new `listing_payloads` upsert with `payload_hash` (all calls since the 21:19 promotion: 156k calls, 10.3 ms/block) | 117k |
| `listing_features` by listing_id | about 62k |
| `listing_image_hashes` by listing_id | about 41k |
| `area_crime` sums: now via `area_crime_property_id_crime_count_idx`, 30 blocks/call against 44 | about 23k |

- Host reads at 02:00-05:00 totalled 748k.
- The tables that read the most, cumulative: `listing_payloads` 2.94M blocks (2.19M TOAST), `property_prepared` 1.09M, `listing_enrichment` 0.78M, `photo_embeddings` 0.77M, `listing_image_hashes` 0.60M, `area_crime` 0.55M.

**Wrongmove, daytime.**

- The OnTheMarket advert-text backfill runs at `0 9 * * *`. One call read 98,916 blocks in 8 minutes (437 s of read time). It is `with pending as ... order by p.payload ? $14` in `web/src/server/ingest/onthemarket/advert-text-backfill.server.ts`, so it reads the TOAST payload of every candidate listing.
- Detail recovery (`10 15 * * *`) uses the same shape.
- The hourly image check now reads 0-1k host blocks in minutes 16-21 during the day. Before the new index it read 18-20k.

**Dawarich.**

- `Cache::PreheatingJob` at 00:00: 221k host reads on 12-29.
- `Stats::ToponymsRefreshJob` (cron every 5 min) has bursts: `FETCH FORWARD 2000 FROM stats_toponyms_*` read 25k blocks at 08:52-09:00.
- `points` is 3.45 GB of heap, larger than the pod's page cache, so a full pass goes to disk.

Steady readers between jobs, 08:40-08:50: 2.85 blocks/s in total (wrongmove 1.1, terraform_state 1.1), and the host volume read 1.6 r/s.

### Writes: WAL fsyncs, checkpoints, journal

Block requests on the dm-crypt device inside the guest:

| Instance, window | Total bios/s | WAL write + flush | Journal | Writeback | Checkpointer | Host volume w/s |
|---|---:|---:|---:|---:|---:|---:|
| Primary, 08:40-08:50 (no checkpoint running) | 27.4 | 11.6 + 11.6 | 1.9 | 1.5 | 0 | 27.2 |
| Primary, 08:55-09:00 (checkpoint running) | 82.4 (53.7 Dawarich reads) | 11.2 + 11.2 | 2.9 | 2.4 | 0.5 (85 KiB merged) | n/a |
| Replica, 08:40-08:50 | 27.7 | 11.8 + 11.8 (WAL receiver) | 1.2 | 0.6 | 0 | 26.1 |

WAL fsyncs per database on the primary, 08:55-09:00. Process IDs were mapped to databases every 0.5 s.

| Source | Fsyncs/s | Async commit? |
|---|---:|---|
| goldmane_edges | 2.29 | no |
| authentik | 2.15 | no |
| WAL writer (async databases: wrongmove, technitium, aiostreams, glitchtip) | 2.11 | |
| crowdsec | 0.96 | no |
| chess_coach | 0.55 | no |
| cloud, nextcloud, wealth, jobs, basket, reels, forgejo | 0.17-0.40 each | no |

- **WAL volume:** quiet hours 90-120 MB/h. The night pipeline writes 450-760 MB/h.
- **One-offs on 12-28:**
  - The Wrongmove payload-hash backfill at 15:00: 1.2M rows, 4.6 GB of WAL, 125 and 103 w/s on the two volumes.
  - The chess_coach puzzle import at 22:00: 2.5M rows, 1.9 GB of WAL.
  - Switchover full-page images: 348k in the 21:00 hour.
- **Archiving:** `archive_timeout` 300 s forces at least 12.4 segments an hour.
- **Checkpoints:** about hourly (`checkpoint_timeout` 3600 s). In the day they write 15-21k buffers, at night 43-56k. Each checkpoint fsyncs 1,100-2,300 files.
- **Temp files:** 136k blocks since 12-26 (91% basket). Not a factor.
- **Autovacuum and bgwriter:** under 0.3 writes/s in the windows.

### Why the replica writes as much as the primary

1. Physical streaming replication sends every WAL byte. The walsender sends WAL right after each flush on the primary, and the WAL receiver writes each chunk and fsyncs it. So the replica's WAL write rate follows the primary's commit-flush rate: 11.8 against 11.6 a second, measured in the same 10 minutes.
2. Replay dirties the same pages, and restartpoints follow the primary's checkpoints. At night the replica's restartpoints wrote more than the primary's checkpoints did: 03:47 99.5k against 52.6k, 04:47 65.1k against 43.5k, 05:47 132.5k against 55.8k buffers. On the primary, backends and the bgwriter write some pages before the checkpoint does.
3. The replica runs no queries (`blks_read` 0), so it has no extra reads, except base backups, which CNPG takes from a standby, and catch-up after restarts.

### The bursts, last 36 h

| When (UTC) | Volume | Cause |
|---|---|---|
| 12-28 13:00-14:00 | replica 177 r/s | Manual `pg_dump` of dawarich and wrongmove in the replica pod over `[local]` (3.4M blocks; cancelled by recovery conflicts) |
| 12-28 15:00-16:00 | 125 and 103 w/s | Wrongmove `payload_hash` backfill (commit 5ba2171a), 4.6 GB of WAL |
| 12-28 21:15-21:40 | 496 r/s, then 1,537 r/s on -1 | Switchover to -2 at 21:19; -1 restarted at 21:35 and caught up |
| 12-28 22:00-23:00 | 87 and 56 w/s | chess_coach import; -1 restarted at 22:10 for the node2 rebuild; base backup at 22:07 failed |
| 12-28 23:07-23:21 | -1 855-1,015 r/s | Base backup of timeline 25 (`pg-wal-timeline-backup`): 650k reads, plus 120k Garage data writes and 140k Garage metadata ops. About 0.94M SAS ops in total |
| 12-29 00:00 | -2 62 r/s | Dawarich cache preheat |
| 12-29 02:00-05:00 | -2 39-113 r/s, 35-70 w/s | Wrongmove night pipeline, checkpoints and restartpoints |
| 12-29 09:00-09:08 | -2 about 65k reads | Wrongmove advert-text backfill |

The 5-minute profile by minute of the hour has a flat median (62-98 ops/s). The bursts come from specific jobs, not from every hour.

## Other volumes

- **Garage meta.**
  - Reads, 815k over 24 h:
    - 356k (44%) in minutes 17-24: Wrongmove `enrich.images.prune` pages through `ListObjectsV2` on 190k objects. About 56-65k reads a run when Garage's page cache is cold, 0 when warm.
    - The backup's HeadObject walk at 00:xx and 19:xx (20k HEADs each): 75k and 148k.
  - Writes, 690k: 25 per table row on average and 12-50 per hour.
  - Garage changed 27k rows in 21 h, mostly for WAL segments, Wrongmove image PUTs at night and base backups. `metadata_fsync` is off, so dirty LMDB pages are written back by the kernel. They land in new places each commit because LMDB is copy-on-write, so they do not merge.
- **Garage data.** A base backup is 120k writes. The nightly backup reads the new objects (10.4 GB, 151k reads at 00:00) to copy them to NFS. The bucket `pg-cluster-v18-wal` holds 56 GB.
- **ClickHouse.**
  - In one hour: netsec.eve 18 parts and 7,924 files, langfuse events 20 parts and 2,540 files, claude.pool_requests 63 parts, netsec.technitium 27 parts.
  - Of the guest write requests, 37% are ext4 journal blocks and 63% kernel writeback.
  - `query_log` and `part_log` are off, so merges and queries cannot be attributed per table.
- **buildkitd.** Writes come only in hours with fallback builds: 10:00 178k, 14:00 133k, 19:00 107k, 00:00 95k, 01:00 113k. It was idle during the trace. It is on SAS by Viktor's choice (12-26, `stacks/woodpecker/buildkitd.tf`).
- **renovate-cache.** Each hourly pod starts with an empty page cache, because the volume is unmounted between pods. A full run reads 62k blocks of 4.7 KiB; a skipped run (exit 75) reads about 1k. renovate-apps-cache (every 6 h) and renovate-cloud-apps-cache (every 2 h) work the same way at 1-1.6 r/s.
- **MySQL.**
  - Uptime Kuma: heartbeat inserts and deletes, `stat_minutely` inserts and deletes, `stat_hourly` and `stat_daily` updates. phpIPAM is idle.
  - Redo write rate is 4.7 KB/s against a 1 GiB redo log, but the checkpoint age is 115 KB and 582 pages are dirty. Every dirty page is written within about 25 s.
  - The 12-10 comment in `main.tf` expected dirty pages to "build up to a few thousand" at `innodb_idle_flush_pct=1`. Since the 12-26 move of seven tenants to Postgres they do not: 20 idle-flush pages/s is more than Kuma dirties.
- **Redis.** `appendfsync everysec`, AOF 585 MB (base 32 MB, rewrite at 1 GB), `save 3600 1`. 1 flush/s plus the AOF data and journal writes.

## Candidate cuts

**Applied 2026-12-29** (Viktor: "go with all your picks. Also we can rely more on daily backups. I am not worried about power loss losing some chunks of data"):

- 1: MySQL `innodb_idle_flush_pct=0` (`stacks/dbaas`, cnf and `SET GLOBAL`). `innodb_flush_log_at_trx_commit` was already 2.
- 2: Renovate every 3 hours, `47 */3 * * *` (`stacks/renovate`). Later the same day (Viktor: "Yes, warm long-lived pod") the CronJob became one long-lived pod that keeps the cache volume mounted (infra 8baba4170): a second run read 89 blocks against 62,647 for a cold one.
- 3: Postgres `synchronous_commit=off` cluster-wide, every database, and `wal_writer_delay=1s` (`stacks/dbaas`).
- 4: Wrongmove image retention once a day at 06:17 UTC instead of hourly, still 1,200 deletes a run (realestate-crawler 0be2eb85, ADR-0009 there). The December backfills' images now take months to age out instead of days.
- 5: ClickHouse: netsec Vector sinks send every 5 minutes, `netsec.eve` keeps parts under 128 MiB compact (`min_bytes_for_wide_part`), and the Pool usage collector inserts once a minute (infra 31816ff45). Parts written fell from 2,358 to 746 an hour. Later the same day: the AdGuard query-log copy into `netsec.technitium` runs every 5 minutes (118 to 24 parts an hour), and the `requests`, `sessions` and `model_costs` views read two stored columns instead of parsing raw transcript lines (19-40 GiB read per query to under 1 GiB) (infra c9f02449).
- 6 and 8: Wrongmove night and daily reads (realestate-crawler 3cd6b008, c996c0da, 28fa2833): the card builder no longer rebuilds every live property at 04:20, advert-text reads a stored flag, and sweeps skip unchanged cards. The area_crime "4x" finding was counters from different periods, not a heap path.
- 7: Redis `appendfsync no` (`stacks/redis`).
- 9: no base backup on each new timeline (`pg-wal-timeline-backup` removed from `stacks/dbaas`; Viktor: "Yes, test then drop"). A scratch cluster on CNPG 1.30.2 and plugin-barman-cloud 0.16.0 restored from a timeline-1 base across two switchovers and a failover with every row; the weekly base stays.
- 10: Dawarich's midnight `Cache::PreheatingJob` disabled with Sidekiq-Cron's own switch (Dawarich 1.26.6 has no setting; undo command in `stacks/dawarich/main.tf`). The iOS app's first stats load of the day takes about 23 s uncached. The toponym refresh is unchanged: it keeps stats correct and has no setting.

Savings are physical sdd ops/s, a day average, unless marked as volume. The shares are of 220.

| # | Change | Saves (estimate) | How estimated | Effort | Risk | Needs Viktor? |
|---|---|---:|---|---|---|---|
| 1 | MySQL `innodb_idle_flush_pct` 1 to 0. The MySQL manual gives 0-100; check on 26.10 with `SET GLOBAL` first | about 5 (volume 7-8) | 9.8 page writes/s for 4.3 row changes/s. Without idle flushing, pages are flushed only at 10% redo (about 100 MB, hours at 4.7 KB/s) or 10% dirty pool, so hot Kuma pages merge | one line in `standalone.cnf` plus `SET GLOBAL` | low: crash recovery replays up to about 100 MB of redo | no, the same class as the 12-10 change |
| 2 | Renovate: keep its cache warm with one long-lived pod that runs every hour and keeps the volume mounted (cgroup room for about 300 MB of page cache). Or run less often | up to about 11 with a warm cache; about 8 if run every 3 h | 1.08M reads/day = 62k per full run x about 17 runs | medium (loop pod, keep the Pushgateway metrics and the skip check) or trivial (schedule) | low | yes, for the cadence (one bump at a time, ADR-0064) |
| 3 | Postgres WAL fsyncs: `synchronous_commit=off` for goldmane_edges, crowdsec, chess_coach, jobs, basket, reels and wealth, and `wal_writer_delay` 200 ms to 1 s. Cluster-wide async saves more | about 12 for the listed set (6 per instance); about 20 for cluster-wide | These databases make 5.0 fsyncs/s, and the WAL writer would drop from 2.1/s to at most 1/s; the replica follows the primary's flush rate | `pg_table_settings`-style map in `app_databases.tf` plus a CNPG parameter; reload, no restart | if the primary crashes, async databases lose up to about 3 s of acknowledged commits. A failover already loses unreplicated WAL, since replication is async | yes, it extends decision #20129 |
| 4 | Wrongmove image retention: run daily, or delete by key from Postgres instead of listing the bucket | about 4 (Garage meta reads) | 356k of 815k Garage-meta reads/day are in minutes 17-24 | small, wrongmove repo | low | no |
| 5 | ClickHouse: lower `max_dynamic_paths` on netsec.eve (440 files a part), Vector `timeout_secs` 60 to 300 for netsec sinks, batch claude.pool_requests (63 parts/h) | about 5-8, not measured | write requests follow files and parts; eve is 53% of files, netsec sinks most of the parts | small to medium | netsec data lands 5 minutes late | yes, freshness |
| 6 | Wrongmove night pipeline: stop the batch select from reading `listing_payloads.payload` TOAST unless needed; the payload-hash upsert still reads the heap row (0.75 blocks per call) | part of about 8.7 (748k reads/night) | statement deltas above | medium, wrongmove repo | low | no. A pg_stat_statements snapshot pair at 01:55 and 05:05 would rank it exactly |
| 7 | Redis `appendfsync everysec` to `no`, so the kernel writes back about every 30 s | about 2-3 (volume 3-4) | 1 fsync/s plus AOF and journal writes, against about 0.1/s after | one line, `CONFIG SET` | a node crash loses up to about 30 s of writes instead of 1 s | yes |
| 8 | Wrongmove daily jobs that filter and sort on `payload ? key` (advert-text backfill 09:00, detail recovery 15:10): a stored boolean column or an expression index | about 1-1.5 | 99k blocks in one call; detail recovery has the same shape | small, wrongmove repo | low | no |
| 9 | Base backup on every new timeline (`pg-wal-timeline-backup`): test whether a point-in-time restore can cross the switch from the previous base backup plus the archived `.history` file; if it can, keep only the weekly base | about 0.94M ops per switchover; while the Flatcar rollout drains nodes that was 4 timelines in 3 days | measured for timeline 25 | a restore test, then delete a CronJob | medium until the restore test passes | yes |
| 10 | Dawarich: `Cache::PreheatingJob` (00:00, about 220k reads) and toponym refresh bursts (about 25k blocks each) | about 3-4 at most | `blk_read_time` attribution | upstream Dawarich, or more page cache (declined in #20098) | | yes |
| - | `archive_timeout` 5 min to longer | under 0.3 | about 6 fewer WAL PUTs an hour x about 125 meta writes | trivial | coarser point-in-time restore | not recommended |

Cuts 1 to 8 together come to about 40-50 physical ops/s, about a fifth of the SAS disk. They do not overlap: 3 cuts Postgres writes and 6 cuts Postgres reads, and the others act on different volumes.

Not re-proposed, already landed and holding:

- Weekly dumps, and dumps without `dns_logs`: the 00:00 hour went from 239-439 to 62 r/s.
- Autovacuum on `points`: 06:00 went from 28-60 to 1 r/s.
- The `(image_url_hash, kind)` index: the image check went from 15-36k reads a run to 0-1k.
- The covering `area_crime` index: 44 to 30 blocks per call.

The payload-hash change landed but did not lower reads.

## What I could not measure

- **Wrongmove's night statements, exactly.** `pg_stat_statements` mixes this instance's stats from 12-26 23:11 to 12-27 15:21 with stats since 21:19 last night. I used deltas against the 12-27 snapshot.
- **Disk work behind the PERC controller.** sdd reports write-through, so the controller's own cache behaviour, and how many writes it merges, is not visible.
- **ClickHouse merges and queries per table**: `part_log` and `query_log` are off. Garage per-tree LMDB writes: no tracing inside Garage.
- **Trace coverage.** The traces were 5-10 minute windows in quiet hours. Checkpoints ran only in window 2, buildkitd was idle, and night write composition comes from checkpoint logs and counters, not traces.
- **Daily averages** have 21 of 24 hours (Prometheus gap 12-28 16:00-19:00). Node maintenance (Flatcar rollout, two switchovers, two replica restarts) inflated 12-28. A normal day after the cuts is about 17-21 primary r/s, an estimate built from the events above.

## How it was measured

- **Per volume:** `node_disk_{reads,writes}_completed_total` joined with `node_disk_device_mapper_info{vg_name="sas"}`. Prometheus scrapes every 2 minutes, so 2-minute raw diffs come from `<metric>[Nh]` at `--at` (scripts `lvh.py`, `lvday.py`, `rawdiff.py`, `winops.py`, `pgrole.py`).
- **7-day distribution** of hourly rates (median, p90): Postgres writes 29 and 50 w/s per instance, reads 6-8 and 117-132 r/s. The trace windows sat at the median.
- **Guest block tracing.** bpftrace on k8s-node1 (`block_bio_queue` on dm 252:11, with a 0.5 s PID-to-database poller). Private ftrace instances on k8s-node2 (dm 254:11) and k8s-node5 (254:4 ClickHouse, 8:96 buildkitd, 254:10 MySQL). All were removed afterwards; `/sys/kernel/tracing/instances` is empty and `/dev/shm` is clean on all three nodes.
- **Postgres counters:**
  - `pg_stat_io`, `pg_stat_wal`, `pg_stat_checkpointer`, `pg_stat_bgwriter`, `pg_stat_database` and cgroup `io.stat` snapshots on both pods (`pgsnap.sh`, `pgdiff.py`).
  - `pg_stat_statements` through a rolled-back `CREATE EXTENSION` (`pgss-dump.sh`, `pgssdiff.py`).
  - CNPG `cnpg_pg_stat_database_blk_read_time` for per-database attribution (`rdattr.py`).
  - Checkpoint and restartpoint log lines.
- **Other volumes:** ClickHouse `system.parts`; MySQL `SHOW GLOBAL STATUS` twice; Redis `INFO persistence`; Garage `/metrics`.
- **Files:** `/tmp/host-io/sas-work/` (scripts, traces, snapshots).
