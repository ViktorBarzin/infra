# Shared Postgres memory: what the 7 GiB is, why it grows, what would shrink it

Read-only investigation, 2026-12-27 18:55-19:25 UTC. Primary is `pg-cluster-v18-1` on k8s-node2 since the 15:21 UTC switchover (timeline 24). SELECTs, cgroup files and Prometheus only. No pg_stat_statements this time (it needs a rolled-back CREATE EXTENSION); statement data below comes from this morning's snapshots in `/tmp/node-iops/pg/`.

## Answer in five lines

- Postgres itself uses about 4.5 GiB of the 7 GiB: 3.13 GiB of shared memory (shared_buffers 3 GB plus 150 MB), 1.1 GiB of private backend memory for 261 idle connections, and 0.28 GiB of kernel memory, most of it page tables.
- The rest, 1.4 to 2.5 GiB, is the kernel's file cache. Linux fills any spare room in the cgroup with it, so the pod sits at whatever limit it has. That is normal and not an OOM risk: `memory.events oom` is 0.
- That file cache does almost nothing for disk reads. Over 14 days, the primary's volume read about as many bytes as Postgres asked the OS for. Of the pages Postgres asked the OS for, 0-20% came from cache, and the median was about 0. Node-wide reclaim on k8s-node2 also takes this cache below the limit.
- The limit grew 14x in 8 months (512 Mi to 7 Gi, six raises). Each raise was for more connections or a bigger shared_buffers. Over the same time the data grew 7.5x (6.6 GB to 49.4 GB), driven by three tenants: Technitium, Wrongmove and Dawarich.
- What would let the limit shrink: fewer idle backends (worth 0.3-1.0 GiB) and Wrongmove moved out of the shared pool. Wrongmove holds 52% of shared_buffers and causes 60% of the cluster's read wait. A 4 GiB limit cannot work with shared_buffers at 3 GB, and 5 GiB needs shared_buffers back at 2 GB.

## 1. What the 7 GiB is made of

Primary cgroup (`/sys/fs/cgroup/memory.stat`, container `postgres`; the barman sidecar has its own cgroup) at 19:06 UTC:

| Part | MiB | Whose | Released under pressure? |
|---|---:|---|---|
| shmem: shared_buffers 3072 MB + other shared memory 150 MB (`pg_shmem_allocations` 3222 MB; WAL buffers 16, buffer descriptors 24, lock tables etc. 33) | 3,204 | Postgres | no (no swap) |
| anon: private memory of 261 client backends and 10 auxiliary processes | 1,133 | Postgres | no |
| kernel: page tables 195 (3 GB of shared memory mapped with 4 KiB pages by 270 processes; `huge_pages_status` off), slab 92, stacks 5 | 291 | Postgres, indirectly | mostly no |
| file cache (`file` minus `shmem`): inactive 1,297, active 98 | 1,395 | kernel | yes |
| **memory.current** | **6,024** (5.88 GiB) | | |

- `memory.peak` 7,174 MiB, which is the 7 GiB limit. `memory.events max` 21,399, `oom` 0.
- This morning on the previous primary (`pg-cluster-v18-2`, /tmp/node-iops/pg-reads.md), with the same anon and shmem, the file cache was 2.42 GB and memory.current 7.28 GB. The cgroup hit the limit 149,489 times in 15.7 h, which means reclaim, not OOM.
- The replica now: 5.08 GB current, anon 59 MB, shmem 3.34 GB, file cache 1.57 GB.
- **Postgres's own memory: about 4.5 GiB** (shmem + anon + kernel). **Kernel file cache: 1.4 GiB now, up to 2.5 GiB when the pod sits at the limit.**

Per-backend memory:

- 261 client backends, all idle except my session. 1,133 MiB of anon / 261 = 4.3 MiB each on average.
- smaps_rollup per process (Anonymous minus about 2.1 MiB per process that is shared copy-on-write with the postmaster):

| Database | Backends | Private memory |
|---|---:|---|
| authentik | 48 | about 450 MiB (40% of all anon), 11.5 MiB each, through its own session-mode PgBouncer (`pool_size` 20 x 3 pods) |
| wrongmove | 12 | about 93 MiB; one worker at 37.7 MiB |
| langfuse | 34 | about 80 MiB |
| forgejo | 10 | about 65 MiB |
| tv, cloud, crowdsec, wealth, reels | 10-15 each | 15-40 MiB each |

- work_mem 16 MB, hash_mem_multiplier 2, maintenance_work_mem 64 MB, 3 autovacuum workers. `temp_bytes` since the promotion is under 1 MB in every database, so sorts and hashes fit in memory. Query memory is not a driver.
- `max_connections` costs almost nothing by itself. All per-slot shared memory together is under 40 MB. Memory follows the backends that are open, not the setting.

## 2. Which databases need the memory

Size on disk, total 49.4 GB in 74 connectable databases:

| Database | Size | Biggest relation |
|---|---:|---|
| technitium | 19.6 GB | `dns_logs` 18 GB: 5.1 GB heap, **13 GB in 15 indexes**, 11.5M rows, 14 days kept (min timestamp 12-13 19:00) |
| wrongmove | 10.3 GB | `listing_payloads` 3.2 GB (2.7 GB TOAST), `photo_embeddings` 2.1 GB, `area_crime` 0.87 GB, `property_prepared` 0.79 GB, `listing_image_hashes` 0.62 GB |
| dawarich | 7.1 GB | `points` 6.6 GB: 3.45 GB heap, 1.9 GB TOAST, 1.24 GB indexes, 2.18M rows |
| woodpecker | 3.1 GB | `log_entries` 2.85 GB |
| health | 1.85 GB | `health_records` 1.7 GB, read about 1 GB/day |
| nextcloud | 1.7 GB | `oc_filecache` 1.5 GB |

shared_buffers by database (pg_buffercache 1.6 is installed in database `postgres`). 393,216 buffers, 0 free:

| Database | In pool | Hot (usagecount 3 or more) | Note |
|---|---:|---:|---|
| wrongmove | 1,584 MB (52%) | 948 MB | `listing_enrichment`, `listing_image_hashes` + 2 indexes, `listings`, `listing_payloads` 39% resident |
| dawarich | 406 MB | 7 MB | `points` 393 MB = 11% of its heap; its big scans go through the ring buffer |
| claude_memory | 183 MB | 182 MB | |
| tv | 136 MB | 107 MB | |
| aiostreams | 128 MB | 17 MB | |
| the rest | 635 MB | 468 MB | technitium 54 MB, authentik 76, nextcloud 72, woodpecker 56 |
| **all** | 3,072 MB | 1,729 MB | usagecount 0 (next to evict): 517 MB |

All tenants except Wrongmove and Dawarich fit in about 1.1 GB of shared_buffers, 0.77 GB of it hot.

Live 10-minute window, 19:06:14-19:16:15 UTC (pg_stat_database and pg_statio_user_tables in every database, snapshot diff):

- 8,922 blocks read from the OS (14.8/s, 70 MB), 5.08M hits, hit rate 99.82%.
- Top readers: terraform_state 3.5/s (TOAST of the `*.states` rows during CI applies), dawarich 2.3/s (`points` heap), woodpecker 1.0/s (`log_entries`), technitium 0.6/s, authentik 0.6/s. wrongmove read 0.18/s against 1,506 hits/s.
- In the same 10 minutes the cgroup refaulted 88 MiB of file pages and reclaimed 363 MiB, 76k pages of it by direct reclaim, without touching its limit (`memory.events max` unchanged). k8s-node2 had 1.28 GiB free. Node-wide reclaim takes this pod's file cache whatever its limit is.
- An evening window shows the steady state. The big reads happen in batch jobs, so the daily numbers below rank the tenants.

Daily, from CNPG `cnpg_pg_stat_database_*` on the primary (read time is valid only since `track_io_timing` went on, 12-26):

| Database | Read GB/day, 7-day avg | Read GB, last 24 h | Read wait, last 24 h | Hit rate, 7 days | Memory pressure |
|---|---:|---:|---:|---:|---|
| wrongmove | 32.7 | 37.9 | **9,227 s (60%)**, 2.0 ms/block | 99.1% | **1st**: half the pool, and a batch working set of about 7 GB that still misses |
| dawarich | 51.6 | 56.3 | 3,667 s (24%), 0.53 ms/block | 89.6% | **2nd**: `points` re-scanned at 01:30 (24-34 GB in that hour) and every 6 h. Needs 3.5-4.7 GB of cache for one 13-minute job |
| technitium | 49.8 | 79.2 | 432 s (3%), 0.04 ms/block | 80.9% | low: 54 MB in the pool. Reads are the dump (5.6 GB a run) and rare dashboard queries (94 GB in the hour from 14:00 on 12-26, `index_all` last used 14:15) |
| woodpecker | 4.4 | 8.4 | 364 s | 98.4% | low |
| aiostreams | 6.5 | 6.7 | 71 s | 89.3% | low (page-cache hits) |
| everyone else | under 1.5 each | | under 2.5% each | 98-99.9% | about 1 GB of the pool together |

Total over the cluster: 155 GB/day read from the OS (7-day average) and 7.8 TB/day of buffer hits.

Where the misses go:

- On the morning primary, `pg_stat_io` counted 77% of relation reads in the `normal` context, which can use the buffer pool. 23% were `bulkread` or `vacuum` reads through the ring buffer.
- Client backends evicted 12.6M buffers (96 GB) through the 3 GB pool.
- So the re-read set is much larger than any pool size that is up for discussion. Decision #20098 put it at about 13 GB.

## 3. Why it keeps growing

| Date | Commit | Limit | shared_buffers | max_connections | Reason |
|---|---|---|---|---|---|
| before 04-12 | | 512 Mi | 128 MB | 100 | |
| 2026-04-12 | 82b0f6c4c | 2 Gi | 512 MB | 100 | Immich `clip_index` evicted (Immich has its own Postgres since) |
| 2026-05-11 | 58cdccace | 3 Gi | 1 GB | 200 | 90 of 100 connections idle |
| 2026-07-26 | ad9ebe960 | 3 Gi | | | request lowered 3Gi to 2560Mi for N-1 headroom |
| 2026-09-02 | a2af07bff | 4 Gi | 2 GB | 200 | Dawarich held 97% of the pool, claude_memory's HNSW index was evicted. Walked back 6 days later: the pool was full again (#12049) |
| 2026-11-16 | a9db045bf | 5 Gi | 2 GB | 300 | Cloud B15: 100 more connection slots |
| 2026-12-02 | 5f601b722 | 5 Gi | 2 GB | 350 | Wrongmove connections |
| 2026-12-10 | | | | | Viktor declined a raise for the disk reads (#20098) |
| 2026-12-26 | 7d6ded743 | 7 Gi | 3 GB | 400 | Seven apps from MySQL. The 2 GB pool was full, and the primary peaked at 4.97 of 5 GiB |

What drives the growth:

- **Connections**: three raises (May, Nov, Dec 26). 90 backends in May, 261 open now, peaks of 289-327. At about 4.3 MiB plus page tables each, that is 1.1-1.3 GiB of real memory.
- **shared_buffers chasing tenant working sets**: Sep for Dawarich, Dec 26 for Wrongmove plus Nextcloud. Data on the cluster went from 6.6 GB (07-01) to 49.4 GB:
  - technitium 0 to 19.6 GB (since August)
  - wrongmove 0 to 10.3 GB (since 11-29)
  - dawarich 2.6 to 7.1 GB
  - woodpecker 0.85 to 3.1 GB
  - nextcloud +1.7 GB (12-26)
  
  Two tenants hold the hot set. Technitium is big on disk but cold.
- **The file cache grows with every raise and looks like "using the limit"**, which invites the next raise. The primary's daily peak working set was 4.97 GiB at 5 Gi and 5.97 GiB at 7 Gi.

I cannot yet measure what the 12-26 raise to 3 GB bought:

- Evening reads at 19-21 UTC ran 14-164 blocks/s on 12-18 to 12-25.
- My 19:06 window today read 14.8/s.
- That is one window, and today also had two extra daytime dumps.

## 4. Options

Memory figures are per instance (two instances). Disk effects are blocks read from the OS per day unless stated.

| # | Option | Memory saved | Disk-read effect | Risk | Owner |
|---|---|---|---|---|---|
| 1 | Stop reading "at limit" as "needs more". Size the limit as shmem + peak anon + about 1 GiB, and alert on `oom` and anon, not on usage | stops the next raise | none | none | infra, `stacks/dbaas` and alerts |
| 2 | Cut idle backends. Authentik's PgBouncer to transaction mode or `default_pool_size` 20 to about 8. Pool caps for langfuse (34), tv, cloud, wealth, forgejo, reels | 0.3 GiB from Authentik; 0.8-1.0 GiB if 261 backends fall to about 60 (cluster pooler) | none | low for pool sizes; medium for transaction mode (LISTEN, advisory locks, prepared statements) | authentik stack, each app |
| 3 | Move Wrongmove to its own small CNPG cluster (shared_buffers 1.5-2 GB, limit about 3-3.5 GiB). The shared one then runs shared_buffers 2 GB and a limit of about 4.5-5 GiB | shared cluster -2 to -2.5 GiB; the new cluster adds about 3 GiB; about neutral in total | shared tenants get the whole pool back. Wrongmove's 38 GB/day and 60% of read wait become its own | medium: migration window, new backups, credentials | Viktor, wrongmove repo, `stacks/dbaas` |
| 4 | Lower shared_buffers 3 to 2 GB and the limit 7 to 5 GiB (undo 12-26) without moving anyone | 2 GiB real (1 GiB shmem + 1 GiB cache); requests -1 GiB each | back to the pre-12-26 pool: full, evicting about 250 buffers/s; Wrongmove and Nextcloud lose residency. Size of the cost not measured | medium: a switchover; OOM margin about 0.6 GiB at today's anon | `stacks/dbaas` |
| 5 | Lower the limit only, 7 to 5.5 GiB, shared_buffers unchanged | 1.5 GiB of limit (overcommit, not RAM in use) | small: the file cache absorbs 0-20% today | low-medium: OOM if anon passes about 1.9 GiB; a switchover | `stacks/dbaas` |
| 6 | Dawarich: achievements off for users who do not use them; autovacuum scale factor 0.01 on `points` | none directly; removes the job that would need 3.5-4.7 GB of cache | -1.0M and -0.3M host reads/day | low | Dawarich settings, `stacks/dbaas` |
| 7 | Wrongmove query fixes: `(image_url_hash, kind)` index, covering `area_crime` index, payload hash | shrinks the batch working set | -0.5M host reads/day (pg-reads.md fixes 4, 7, 8) | low | wrongmove repo |
| 8 | Technitium: keep 7 days instead of 14, leave `dns_logs` out of the nightly dump. 10 of its 15 indexes show 0 scans, but over only 3.7 h of counters | about 0 (cold tenant) | -5.6 GB per dump run; disk -9 GB | low-medium: Technitium creates its own indexes, so drop them only through the app | Technitium Query Logs app, `stacks/dbaas` backup |
| 9 | Huge pages for shared_buffers | 0.19 GiB of page tables | none | medium: node hugepage reservation and pod resource | infra, nodes |
| 10 | Raise to 12 Gi (pg-reads.md) | -5 GiB | -0.9 to -1.3M host reads/day, estimate | overcommit; declined 12-10 | |

What a 4-5 GiB limit would cost:

- **4 GiB** does not fit shared_buffers 3 GB. Postgres's own 4.5 GiB is above the limit, so the kernel would OOM-kill backends. With shared_buffers 2 GB, own memory is about 3.5-3.9 GiB, which leaves under 0.5 GiB. It is workable only after option 2.
- **5 GiB** needs shared_buffers 2 GB (option 4). The file-cache part of the cut costs almost no disk reads, because that cache already absorbs about nothing. The shared_buffers part brings back the pre-12-26 pool for Wrongmove and Nextcloud.
- After option 3, 4.5-5 GiB with shared_buffers 2 GB is comfortable. The remaining hot set is about 0.8 GB plus Dawarich.

## Files

- `/tmp/node-iops/pgmem/snapA.txt`, `snapB.txt`: cgroup, pg_stat_database, pg_stat_io and per-table counters at 19:06:14 and 19:16:15 UTC. Diff with `scripts/diff.py`.
- `/tmp/node-iops/pgmem/smaps.txt`: per-process smaps_rollup. `buf-db.txt`: pool by database and database sizes.
- `/tmp/node-iops/pgmem/scripts/snap.sh`: the read-only snapshot.
