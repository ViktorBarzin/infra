# Shared Postgres primary: who reads from disk, and what would cut it

Goal: cut disk operations per second on the Sofia R730. This part covers the reads of the shared Postgres primary, pg-cluster-v18-2 (host LV `sas/vm-9999-pvc-5b423d4a...`, device `dm-251` on the SAS pair sdd). All work was read-only: SELECTs, EXPLAIN without ANALYZE, pg_stat_statements through a rolled-back `CREATE EXTENSION`, cgroup files, Prometheus.

## Answer in four lines

- The 100 reads/s over 11:00-14:00 UTC was 79% one job: a daytime re-run of the nightly `postgresql-backup` (Job `postgresql-backup-chain-202612271259`), which pg_dumped all 75 databases at 13:04-13:48 (876k of 1.106M host reads). Dawarich's 12:00 points recount added 12.5%, the Wrongmove image prune 3%, everything else 5% (about 5 reads/s).
- Outside batch jobs the primary reads very little: three live windows of 12-13 minutes measured 42.6, 4.4 and 4.0 host reads/s, and the 42.6 was the Wrongmove hourly image prune.
- Over a normal day the reads come from five batch jobs: Dawarich achievements check (01:30, about 1.0M reads), the nightly dump (about 0.9M), Wrongmove's night sweep and enrich (about 0.75M), Dawarich's 6-hourly points recount (about 0.5M) and Wrongmove's hourly image prune (about 0.35M).
- The pod sits at its 7 GiB memory limit and its page cache refaults all the time. Large sequential scans bypass shared_buffers (ring buffer), so only a bigger page cache or less scanning helps them. Raising shared_buffers alone would not.

## Method and limits

- Host side: `node_disk_reads_completed_total{job="proxmox-host",device="dm-251"}` (the LV, from `kubectl get pv` volumeHandle and `node_disk_device_mapper_info`).
- Per database over time: CNPG metrics `cnpg_pg_stat_database_blks_read` and `blk_read_time`, scraped every 2 minutes.
- Per statement: pg_stat_statements, snapshot diffs (summed over userid per (dbname, queryid)). Cumulative view since the postmaster start at 2026-12-26 23:11:57 UTC.
- Disk or page cache: read time per block. Page-cache hits cost 0.02-0.2 ms per block; disk reads on sdd cost 3-20 ms per block.
- Limits:
  - pg_stat_statements is blind to most read volume. It holds 4,767 of 5,000 entries and has deallocated 86 times since start, so one-off heavy statements (every pg_dump `COPY`, the Dawarich achievements queries) were evicted. Over 15 h it accounts for 2.48M blocks, while pg_stat_database counted about 14.2M. The big batch jobs are attributed by timing (CNPG per-database counters, Job and Sidekiq log timestamps), not by statement.
  - Prometheus has a gap from about 08:00 to 10:30 UTC for both host and CNPG metrics. The first dump re-run (a to w) fell in it.
  - Per-table counters (`pg_statio_*`) were never reset on this instance, so only their diffs are used.

## 11:00-14:00 UTC, the window in the brief

| Segment (UTC) | Host reads | Share | Host r/s | What |
|---|---:|---:|---:|---|
| 13:04-13:48 | 876,040 | 79.2% | 332 | `postgresql-backup` re-run: pg_dump of every DB in alphabetical order. The Wrongmove leg (13:20-13:47) reports its blocks at 13:43-13:48, when each long COPY ends |
| 12:00-12:10 | 138,789 | 12.5% | 231 | Dawarich `Users::PointsCounterCorrectionJob` (cron 0 */6, ran 12:00:21-12:05:26) |
| 11:15-11:25 | 34,581 | 3.1% | 58 | Wrongmove `enrich.images.prune` (minute 17 hourly) |
| rest (128 min) | 57,000 | 5.2% | 7 | steady app traffic |
| **total** | **1,106,258** | | **102** | matches the brief's 100 r/s |

The dump read about 3.5M blocks (28.7 GB from the OS): Wrongmove 1.07M, Dawarich 0.76M, Technitium 0.75M (heap of `dns_logs`; indexes are not dumped), Woodpecker 0.31M, health 0.10M, nextcloud 0.09M, and smaller ones. Host reads averaged 33 KiB, because sequential reads merge. A second full dump ran in the morning: Dawarich +1.07M and Technitium +0.67M blocks during the metrics gap, with its Wrongmove leg at 10:47-10:48 (0.98M blocks, 69k host reads). Last night's chain did not dump Postgres: no Technitium read burst between 23:15 and 08:00.

## Since the primary started (23:12 to 14:29 UTC, gap excluded)

| Segment | Host reads | Share | Source (evidence) |
|---|---:|---:|---|
| 01:20-01:50 | 982,295 | 29.7% | Dawarich `Achievements::CheckJob` for one user, 01:30:35-01:43:45 (790 s, Sidekiq log), enqueued by `BulkCheckJob` (cron 30 1). Dawarich read 4.35M blocks (35.6 GB) in 13 min, the equivalent of about 10 passes over `points` (3.45 GB heap) |
| 13:04-13:48 | 876,040 | 26.5% | dump re-run 2 (above) |
| 01:50-04:15 | 460,144 | 13.9% | Wrongmove sweeps (CronJobs 02:00, 02:30, 03:00, 03:30) 446k blocks; Dawarich 478k blocks, mostly one 3.6 GB burst at 03:42 (daily since at least 12-13; job not identified) |
| 04:15-04:50 | 383,549 | 11.6% | Wrongmove enrich pipeline, 514k blocks at 3.25 ms/block (random, 12 KiB host reads) |
| 04:50-08:00 | 225,319 | 6.8% | Dawarich points recount 06:00 (90 s run), Wrongmove, aiostreams |
| 10:52-13:04 | 225,439 | 6.8% | Dawarich points recount 12:00, Wrongmove prune 11:17 |
| 10:40-10:52 | 69,310 | 2.1% | dump re-run 1, Wrongmove leg |
| other | 84,343 | 2.6% | |
| **total** | **3,306,438** | | 77 r/s average since start |

Daily totals on this LV for 12-13 to 12-24 ranged from 15.7 to 95 r/s, typically 25-55. A normal day, built from the events above: achievements about 1.0M, nightly dump about 0.9M, Wrongmove night pipeline about 0.75M, Dawarich recount 4 x 130k = 0.5M, Wrongmove prune about 0.35M, Dawarich 03:42 burst 0.1M, steady 4-5 r/s = 0.4M. That is about 4.1M reads a day, or 47 r/s. This is an estimate, not a measurement.

## Live windows (pg_stat_statements diffs)

| Window (UTC) | Host r/s | PG blks_read/s | Top reader |
|---|---:|---:|---|
| 14:16:40-14:29:20 | 42.6 (11 KiB reads) | 72 | Wrongmove prune lookup: 36,256 blocks, 45.5/s, 171 ms/s read time, 3.75 ms/block, 85.6% of statement reads |
| 14:29:30-14:41:30 | 4.4 | 6.0 | Woodpecker `log_entries` by step_id 1.9/s, Technitium `dns_logs` inserts 0.26/s |
| 14:41:30-14:53:30 | 4.0 | 9-10 | a nextcloud job-stats query (page cache), Wrongmove 1.9/s |

Per-minute host reads in the first window: 14:19 = 144 r/s and 14:21 = 91 r/s, then 3-10 r/s.

## Why each source reads from disk

### 1. Dawarich achievements check, 01:30 daily (about 1.0M reads)

- `Achievements::RegionSetChecker` and the dwell calculators scan the user's `points` many times. `points` is 2.18M rows in 442k pages (3.45 GB heap, about 1.6 KB per row), plus 1.25 GB of indexes.
- The scans are larger than shared_buffers/4 (768 MB), so Postgres reads them through a 256 KB ring buffer. Only the OS page cache can keep `points` between passes.
- That page cache is about 2.4 GB (cgroup `file` 5.78 GB minus `shmem` 3.36 GB), which is smaller than one pass. So every pass goes back to disk.
- Dawarich holds almost none of shared_buffers right now: under 7 MB, outside the top 18 by pg_buffercache.

### 2. Nightly `postgresql-backup` (about 0.9M reads per run)

- One pg_dump per database (`stacks/dbaas/modules/dbaas/main.tf`, around line 2600) reads every table's heap and TOAST once. A cache cannot help a read that happens once a day.
- Technitium `dns_logs` and Wrongmove are 61% of the dump's blocks.
- Side effect: tables under 768 MB are dumped through the main buffer pool, not the ring. After the 13:43 Wrongmove dump, `street_crimes`, `streets`, `postcodes`, `travel_times` and `street_crime_points` were 100% resident with no hot buffers. Their 300 MB of space had held other databases' hot pages. I did not measure the cost of reading those back.
- Today it ran twice in daytime (nightly-chain re-runs 09:48 and 12:59 UTC).

### 3. Wrongmove night sweep and enrich (about 0.75M reads)

Cumulative pg_stat_statements since 23:12, for statements that read at 3-16 ms per block (disk):

| Statement | Calls | Blocks read | Read ms/s | ms/block |
|---|---:|---:|---:|---:|
| `listings` + `listing_payloads.payload` batch select | 1,866 | 222,419 | 19.9 | 4.86 |
| batch upsert CTE (`jsonb_to_recordset`) | 1,865 | 120,759 | 5.9 | 2.66 |
| `listing_payloads` sweep upsert, `... where payload is distinct from excluded.payload` | 153,345 | 96,594 | 29.3 | 16.45 |
| `area_crime` by property_id | 1,865 | 82,514 | 8.7 | 5.75 |
| `listing_features` by listing_id | 1,866 | 58,987 | 5.75 | 5.29 |
| `listing_image_hashes` by listing_id | 678 | 30,908 | 5.6 | 9.75 |

- The sweep upsert changed only 6,874 of 153,345 rows (4.5%). To evaluate its `setWhere` (`PAYLOAD_CHANGED`, `web/src/server/ingest/changed-columns.server.ts`), Postgres reads each stored payload back from disk.
- `area_crime` is read by `area_crime_pkey` and then the heap, for `crime_count`. Its visibility map is 100% set (75,163 of 75,163 pages), so a covering index would make this an index-only scan.
- Wrongmove holds 73.6% of shared_buffers (2.26 GB). Its batch working set is larger than that: `listing_payloads` TOAST 2.6 GB, `photo_embeddings` 1.9 GB, `area_crime` 866 MB, `property_prepared` 793 MB, `listing_image_hashes` 619 MB, `listing_features` 448 MB.

### 4. Dawarich points recount, every 6 h (about 130k reads per run)

- `SELECT COUNT(*) FROM points WHERE user_id = $1`: 6 calls, 491,332 blocks read, 2.76 ms/block, the largest single entry in pg_stat_statements.
- The plan is a Parallel Index Only Scan on `index_points_on_user_id_and_created_at` (81 MB). But only 82.7% of `points` pages are all-visible (365,587 of 442,001), so each tuple on the other 76k pages costs a heap fetch.
- Autovacuum never triggers on `points`: 55,766 dead tuples against a threshold of 50 + 0.2 x 2.18M = 436k. `last_autovacuum` is empty since the switchover.

### 5. Wrongmove image prune, minute 17 hourly (about 0.35M reads a day)

- `select distinct image_url_hash from listing_image_hashes where image_url_hash = any($1) and kind = $2`, from `web/src/server/enrich/images/retention.server.ts`, with `kind = 'photo'`.
- The plan is an Index Scan on `listing_image_hashes_image_url_hash_idx` with `Filter: (kind = $2)`. Every index match costs a heap fetch, only to fail the filter. It returned 0 rows in all 2,375 calls measured.
- The heap is 197 MB, 52.8% resident in shared_buffers, so about 15-36k random disk reads per run.

### Smaller steady readers

Woodpecker `log_entries` by step_id (CI log views, 0.4-1.9 blocks/s), Technitium `dns_logs` inserts (15 indexes, 0.26 blocks/s), Authentik task-log inserts (0.16-0.5 blocks/s), aiostreams `DELETE FROM cache WHERE expires_at < $1` (100k blocks since start, all page-cache hits at 0.0 ms, so about 0 disk reads). Together they stay under 5 host reads/s.

## Memory and cache

| Item | Value |
|---|---|
| Pod limit / request | 7 GiB / 4352 MiB; `memory.current` 7.28 GB |
| cgroup anon / shmem (shared_buffers) / page cache | 1.13 GB / 3.36 GB / 2.42 GB |
| `memory.events max` | 149,489 times at the limit in 15.7 h |
| `workingset_refault_file` | 22.3M pages = 91 GB in 15.7 h, against 106 GB read from the LV. About 86% of disk bytes were pages this pod had cached earlier and evicted (MGLRU on, kernel 6.8) |
| Page cache turnover | `pgsteal` 30.5M pages (116 GB) through a 2.4 GB cache |
| shared_buffers | 393,216 buffers, 0 free; Wrongmove 73.6%, claude_memory 5.9%, tv 3.5% |
| Databases | 46 GB in 75 DBs: technitium 18 GB, wrongmove 9.8, dawarich 6.8, woodpecker 2.9, nextcloud 1.6 |
| Bytes from the OS vs from disk since start | PG 2.13 MB/s, LV 1.95 MB/s. The page cache absorbs little on average |
| k8s-node4 | 32 GB, 14.8 GB available, memory requests 99% allocated (node2 the same) |

- **More shared_buffers alone:** this does not help the biggest readers. Dawarich's and pg_dump's large scans use the ring buffer. Inside the same 7 GiB limit, more shared_buffers means less page cache.
- **A higher pod limit, request unchanged:** this would help where the same data is re-read within minutes. With the limit at 12 GiB and shared_buffers kept at 3 GB, the page cache grows from 2.4 to about 7.4 GB, which is enough to hold `points` (3.45 GB) for the 13-minute achievements run. Expected savings:
  - Achievements: from about 982k reads to about 150k, if one pass comes from disk.
  - Wrongmove night pipeline and the Dawarich recounts: part of their reads.
  - The dump: nothing.
  - My estimate is 0.9-1.3M reads a day (10-15 r/s). I have not measured this.
- **Cost of the raise:**
  - A CNPG rolling restart with a switchover, about 3 minutes without writes for every app, and Woodpecker restarts.
  - Both instances get the limit.
  - It adds limit overcommit on nodes whose requests are already 99% allocated.
- **Earlier decision:** decision #20098 (2026-12-10) declined a memory raise because the whole hot set was about 13 GB. The narrower point here is that the largest single reader needs about 4-5 GB of page cache during one 13-minute job.

## Ranked fixes

Savings are host reads a day on this LV, with the day average in r/s. Ranked by savings, then risk. The cuts are not additive: the memory raise and fix 4 both cut the achievements reads.

| # | Fix | Saves | Risk | Where |
|---|---|---:|---|---|
| 1 | Keep `postgresql-backup` to its one nightly run; leave it out of daytime `nightly-chain` re-runs (`--only`) unless a dump is missing | today's 2 extra runs: about 1.8M (21 r/s today); 79% of the 11-14 window | none | whoever re-runs `scripts/nightly-chain.sh` |
| 2 | Turn Dawarich achievements off for users who do not use them (`users.settings` key `achievements_enabled` = false; the `with_feature` scope skips them) | about 1.0M (11 r/s) | low; loses the feature | Dawarich user settings; Viktor decides |
| 3 | Or raise the pg-cluster-v18 memory limit 7 to 12 GiB, request unchanged, shared_buffers unchanged | about 0.9-1.3M (10-15 r/s), estimate | medium: switchover, overcommit | `stacks/dbaas/modules/dbaas/main.tf` CNPG resources |
| 4 | Wrongmove: index `(image_url_hash, kind)`, or partial `(image_url_hash) WHERE kind = 'photo'`, in place of `listing_image_hashes_image_url_hash_idx` | about 0.25-0.35M (3-4 r/s); zero heap reads for a lookup that matches nothing | low; a 180 MB index built CONCURRENTLY | wrongmove repo, drizzle migration |
| 5 | Trim the nightly dump: `--exclude-table-data` for technitium `dns_logs` (14-day telemetry; CNPG WAL archive plus the weekly base backup still cover it) | about 0.2M a night (2 r/s) | low-medium; a backup policy change | `stacks/dbaas/modules/dbaas/main.tf` postgresql-backup |
| 6 | Dawarich `points`: per-table `autovacuum_vacuum_scale_factor` and `autovacuum_vacuum_insert_scale_factor` 0.01, so the visibility map stays near 100% and the recount reads only the 81 MB index | about 0.3M net of vacuum reads (3 r/s), estimate | low; table storage parameters | dbaas provisioning SQL in `stacks/dbaas`, or Dawarich upstream |
| 7 | Wrongmove sweep upsert: compare a stored payload hash instead of the payload | about 0.15M (1.7 r/s); the largest read-time statement at 29 ms/s | low-medium; column plus backfill | wrongmove `web/src/server/ingest/changed-columns.server.ts`, sweeps |
| 8 | Wrongmove `area_crime`: covering index `(property_id) INCLUDE (crime_count)` (visibility map 100%) | about 0.13M (1.5 r/s) | low | wrongmove repo |
| 9 | Raise shared_buffers alone | about 0 for the big scans | moves memory away from the page cache | not recommended |

Fixes 2 (or 3), 4, 5, 6, 7 and 8 together cut a normal day from about 4.1M to about 2.0M reads (47 to about 23 r/s). Fix 1 matters only on days with re-runs, like today. The steady floor of 4-5 r/s is not a target.

## Side findings

- At 13:40-13:57 the primary logged `archive command failed` 330 times and lost its leader lease once (`Primary lease lost`, API server unreachable 13:40-13:45). Archiving recovered: last archive 14:40:24, last failure 13:57:42.
- The replica's LV (pg-cluster-v18-1, same sdd) read 242 r/s at 03:00-04:00 UTC. That was the CNPG base backup `pg-cluster-v18-tl23-202612270307`, taken from the standby after the timeline change.

## Files

- Scripts: `/tmp/node-iops/pg-scripts/`
  - `snap.sh`: one-shot snapshot of pg_stat_statements, pg_stat_database, pg_stat_io and the checkpointer.
  - `ana.py`: diff of two snapshots, or cumulative view.
  - `statio.sh` and `statiodiff.py`: per-table reads.
  - `winsum.py`, `segments.py`, `bursts.py`, `permin.py`, `hourly.py`: Prometheus host and per-DB attribution.
  - `bufrel.sh`: shared_buffers residency per relation, without CREATE.
- Raw data: `/tmp/node-iops/pg/`
  - `snap-1416.txt`, `snap-1429.txt`, `snap-1441.txt`, `snap-1453.txt`: snapshots.
  - `cum-1416.txt`, `win1.txt`, `win2.txt`, `win3.txt`: analysis output.
  - `statio-*-14xx.txt`: per-table counters.
  - `fullq.txt`: full statement texts.
