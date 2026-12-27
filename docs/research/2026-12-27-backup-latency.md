# Can the nightly backup finish in 12 minutes 41 seconds?

The median successful run took 7,614 seconds, and all 11 waited for the main Postgres dump before the mirror could start. Even with the entire dump phase free, the remaining work took a median 4,770 seconds.

Research and proposal, 2026-12-27 UTC. No production changes. The first ordinary night after the recent changes has yet to run. The target is a tenth of the historical median, rounded down to 761 seconds. This targets the median ordinary night. At current costs, a 761-second weekly mean allows 5,327 seconds total. One recent 2,481-second Postgres dump on Sunday and even the shorter 2,217-second Monday sync leave 629 seconds for five other nights, before other work. Immich alone took 378 seconds on Dec 27.

## Where the time went

| UTC night | Start through dumps | NFS mirror | LVM | Volume copies and config | T3 | Synology | Total | Mirror GB |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Dec 12 | 42:14 | 39:57 | 2:00 | 23:18 | 0:06 | 10:23 | 117:58 | 15.97 |
| Dec 14 | 33:50 | 24:11 | 0:25 | 29:28 | 0:40 | 36:57 | 125:31 | 13.14 |
| Dec 16 | 43:05 | 51:50 | 0:49 | 36:10 | 0:04 | 12:00 | 143:58 | 14.75 |
| Dec 17 | 40:24 | 36:34 | 1:36 | 27:46 | 0:03 | 19:16 | 125:39 | 22.48 |
| Dec 18 | 54:31 | 35:42 | 1:26 | 27:26 | 0:03 | 12:10 | 131:18 | 13.05 |
| Dec 19 | 51:45 | 35:22 | 0:57 | 36:54 | 0:10 | 13:10 | 138:18 | 15.52 |
| Dec 21 | 54:33 | 41:22 | 1:01 | 46:55 | 0:56 | 41:06 | 185:53 | 15.85 |
| Dec 22 | 47:06 | 21:41 | 0:21 | 31:08 | 0:02 | 11:11 | 111:29 | 12.66 |
| Dec 23 | 49:49 | 39:03 | 1:21 | 25:20 | 0:01 | 11:20 | 126:54 | 14.42 |
| Dec 24 | 69:47 | 22:56 | 0:47 | 42:57 | 0:04 | 12:46 | 149:17 | 16.54 |
| Dec 25 | 51:17 | 31:36 | 2:00 | 30:25 | 0:02 | 10:18 | 125:38 | 15.68 |
| Median | 49:49 | 35:42 | 1:01 | 30:25 | 0:04 | 12:10 | 126:54 | 15.52 |

Times are minutes and seconds. Each median is independent. The baseline includes both Monday full syncs. Dec 13, 15 and 20 returned failure in 157:53, 108:32 and 129:03. Dec 26 was a rerun. Dec 27 skipped dumps overnight and the daytime trial stopped early. Treat all five dates as incidents or diagnostic samples. No extrapolation from the cancelled trial.

- **Dumps.** [The controller](../../scripts/nightly-chain.sh) fills three slots before checking completed jobs. Queued work can wait another 30 seconds for a free slot that was just detected. On Dec 25 the main Postgres job occupied a slot for 49:00. All other jobs finished by 25:45. Across 11 nights the last other job finished at a median of 23:08. Dropping only the Postgres wait with the old schedule leaves a median of 106:18 end to end.
- **Mirror.** Dec 16 moved 14.75 GB in 51:50. Dec 24 moved 16.54 GB in 22:56. The correlation between payload and duration was 0.19 over 11 nights. On Dec 25 rsync enumerated 1,749,725 entries and transferred 8,198 regular files. The [new mirror](../../scripts/nfs-mirror.sh) selects whole changed trees. A single new object still selects all of cloud-buckets. Retiring old ClickHouse chains and the change in scan scope make the old counts unsuitable as a forecast.
- **Disk contention.** In two-minute host samples inside the Dec 25 mirror, sdc averaged 7.6 ms per read. During the aborted Dec 27 afternoon mirror it averaged 79 ms. The [idle I/O policy](../../scripts/nfs-mirror.service) protects guests. Disk counters cover all clients. Across the 11 nights neither average read latency nor byte count explained the full spread. Keep the priority and measure per tree.
- **Synology.** Incremental passes took a median 12:00 on the nine successful non-Mondays. Monday passes took 36:57 and 41:06. [The sync script](../../scripts/offsite-sync-backup.sh) scans everything when a new PVC week begins, the manifest overflows or the day is 1 through 7. The first seven December passes took 42:05 to 56:28 each, including failed chains. Dec 28 is a rollover. Dec 29 is the first ordinary candidate if the backlog clears.

## Why a few GB of edits generate more work

On Dec 25 the main Postgres job wrote 6.250 GB, ClickHouse 4.698 GB, MySQL 0.782 GB and etcd 0.443 GB. Together those artifacts were 12.17 GB against 15.68 GB of mirror payload. This is a scale comparison, without a per-file match. Immich's separate 1.296 GB Postgres export went directly from NFS to Synology. See [copy routes](../architecture/backup-dr.md).

The traditional NFS route writes a fresh GB three times across NFS, sda and Synology. A GB of archived WAL takes four logical writes including Garage. Immich bypasses sda. These are intended copies before filesystem overhead. No counter measures unique application edits or exact bytes received by Synology. The median of all sda device writes around the local stages was about 24.6 GB. Adding that number to the mirror payload would count the mirror twice.

[Daily backup](../../scripts/daily-backup.sh) reports the size of the whole week's PVC directory from `du -sb`. Its 103.86 GB on Dec 27 coincided with 7.54 GB of sda device writes between 04:29:18 and 04:53:18. The [new ClickHouse snapshot](../adr/0063-transcript-images-stored-once.md) reported 27.32 GB logical and 0.262 GB written at 13:02. The day's main Postgres job still wrote 6.24 GB. Weekly dumps would avoid about 5.35 GB per day per destination averaged over a week at that size, before WAL and base backups. No steady-state WAL estimate follows from a day with failover and two bases.

### Two specific sources of repeated work

1. **Garage.** On Dec 25 [the bucket loop](../../stacks/garage/files/backup_sync.sh) took 683 seconds. Wrongmove was last and occupied 656 seconds through job completion. Garage recorded 186,103 HEAD and 1,395 GET requests from 00:10:10 to 00:28:10, compared with 38 and 6 in the preceding 16-minute sample from 23:52:10 to 00:08:10. The counts cover all clients. On Dec 26 the rerun recorded 185,550 HEAD and 2,656 GET in 62 minutes. Wrongmove held 189,038 objects at the Dec 27 inventory. [Rclone's S3 documentation](https://rclone.org/s3/#avoiding-head-requests-to-read-the-modification-time) explains the per-object metadata request. The counters establish request volume. They cannot divide the time between S3 and NFS directory reads.
2. **Old snapshots.** [Snapshot creation](../../scripts/lvm-pvc-snapshot.sh) now excludes rebuildable caches. [The reader](../../scripts/daily-backup.sh) still picks the latest snapshot it can find for each origin. On Dec 27 it read two Dec 26 Renovate snapshots during the 11:03 gap between the Garage data and Immich log entries. In the middle eight minutes sda wrote just 348,160 bytes. These cache reads expire with the three-day retention period. They are a transient cost and a permanent stale-input risk.

| Snapshot read on Dec 27 | Reads | MB read |
|---|---:|---:|
| Renovate apps and main cache, previous day | 134,594 | 556 |
| Nextcloud | 104,471 | 519 |
| Forgejo | 36,203 | 659 |
| Garage metadata | 53,365 | 3,491 |

These are snapshot device reads, including metadata. The Nextcloud Sunday export change does not change this separate daily file walk. Even deducting the entire 663-second gap from 1,391 seconds leaves 728 seconds of volume work, before the 273-second snapshot stage. The previous estimate of 10 minutes for the whole volume copy was optimistic.

## Plan for an ordinary night

Serial execution cannot fit the budget. Reuse existing jobs and transfer completed data while independent work continues under the existing maintenance lock.

```text
00:00   Application jobs, maximum three     Snapshot eligible volumes
                    |                                 |
         Completed exports and NFS changes     Validated PVC copies
                    |                                 |
                    +------> sda by batch <-----------+
                                  |
         Immich direct --------> Synology ------> verify and acknowledge
```

1. Record each job's queue time, files examined, actual bytes transferred, destination and final acknowledgement. Capture disk waits and failed restores.
2. Pass the exact snapshot list to the reader. Remove the extra size walk from the timed path. Compare Garage inventories and copy verified changes. Retain the current scan for ambiguous data.
3. After the approved restore gate, move the main dump to Sunday. Start the longest remaining jobs first. Fill freed slots immediately.
4. Send completed batches independently. Keep one heavy reader per disk and stop overlap if guest latency rises. Retain the serial route for rollback.
5. Qualify against the same restore set for a full calendar month. Reject any improvement that comes from missing data or shifting bulk reads into the day.

## Timing experiment and rejection criteria

A replay used the 11 sets of observed job durations, three slots, immediate refill and no main Postgres job. Assigning each next job to the earliest free slot gave a median of 1,101 seconds in observed order and 822 seconds longest first. Substituting Dec 27 samples for MySQL, ClickHouse, Immich and Garage gave 540 seconds longest first. Inputs were 93, 109, 378 and 410 seconds plus an assumed 30 seconds each for scheduling and observation. With a hypothetical 120-second Garage slot the result was 438 seconds. This is a sensitivity test. It excludes new disk contention, lock waits and downstream work. It does not predict 10x.

| Elapsed deadline | Required evidence at that point |
|---|---|
| 1:00 | First verified batch begins transfer to Synology |
| 8:00 | All daily application jobs finished |
| 10:00 | Local work finished, including volume copies, mirror and T3. At most 130 seconds of Synology work remain |
| 12:10 | Both Synology routes acknowledged |
| 12:41 | Completeness checks passed and lock released |

The deadlines overlap. Synology has 670 seconds from the first batch and must lose at least 50 seconds from its historical incremental median even with no idle time. Measure separate service time and queue depth. Test the volume path alone first. If it exceeds 600 seconds, profile Nextcloud and Forgejo traversal, per-volume unlock and Garage metadata separately. Use the existing snapshot and an isolated reference copy to compare one versus two readers on independent devices. Keep a single reader on any shared disk. Failure to fit that budget rejects this design on the current hardware.

For the volume pilot, inventory LVs once per volume group, publish each validated volume as soon as it finishes and send the slowest volumes first. Test file-list generation against the existing copy during the normal quiet window. For unchanged volumes, allow reuse only with an authoritative unchanged snapshot comparison covering file data and metadata. File timestamps or the absence of an event cannot prove this. Keep full scans where proof is unavailable. Use rsync transfer statistics in place of the extra weekly size walk. On rollover, test rebuilding just the new PVC generation against its confirmed predecessor on Synology before the scheduled full comparison. Keep the existing cleanup cadence until paths and link groups match.

Measure scheduled midnight to verified completion, including delays. Publish ordinary and all-night medians, p95, worst run, unsuccessful nights, total weekly work, bytes by hop and age of the oldest unreplicated change. Count failed or incomplete nights as misses. Include Sundays, Monday rollover, first-week scans and post-base-backup days in the all-night series. Compare the same weekdays and modes before and after each change. Require zero coverage regressions and no increase in guest I/O stalls or etcd latency at comparable load. The historical timer starts with the service and ends at exit, so the proposed acceptance clock is stricter.

## Conditions for a safe rollout

- **Postgres.** Keep [the existing three-week restore gate](../plans/2026-12-26-postgres-wal-archive.md), 14-day recovery window and nightly MySQL and Immich exports. The [restore test](../../stacks/dbaas/modules/dbaas/restore_test.tf) reads PVE NFS. Verify an independent restore from Synology through its acknowledged WAL cutoff before accepting the new route. Exercise both ends of the retained recovery window once populated. Keep the last good dump per database until its successor succeeds. [Rotation](../../stacks/dbaas/modules/dbaas/main.tf) currently precedes the failure check and Wrongmove has a seven-day override. Update weekly retention, alerts and Cloud text together. Keep manual expiry separate.
- **Volumes.** Require the current run's snapshot for every expected volume. Preserve older copies on failure and report them as stale. Four Redis partial transfers were counted as OK on Dec 13, 16, 18 and 24. Nine SQLite exports fell back to raw copies on Dec 27 across seven services. The error stream was discarded. Preserve the error, validate a staged SQLite export including committed WAL rows, and publish only after validation. The raw file alone does not establish a good restore. See [SQLite WAL](https://sqlite.org/wal.html#the_wal_file). Retain granular [four-week file restores](../runbooks/restore-pvc-from-backup.md).
- **Garage.** Pilot Wrongmove only. Compare complete paginated listings to the last acknowledged inventory. Require a trustworthy content identity and preserve metadata semantics. On uncertainty, multipart ambiguity, same-size replacements or missing destination evidence, verify or recopy. Protect against mutation during listing. Preserve dated history before replacement, keep failed staging, and accept deletions only from a complete confirmed inventory. Compare output to the full sync in shadow mode. Never infer equality from size alone.
- **Mirror.** Skip only acknowledged immutable generations. Include new generations and all required hard-link donors together at both hops. Retain mutable tree scans, Sunday and recovery walks, exclusions and cleanup. [Rsync hard links](https://download.samba.org/pub/rsync/rsync.1#opt--hard-links) require both names. The [tracker](../../scripts/nfs-change-tracker.service) lacks move-out events, [log handoff](../../scripts/nfs-changes-take.sh) can lose appends and [inotify](https://man7.org/linux/man-pages/man7/inotify.7.html) can overflow. Raw path events cannot authorize deletion.
- **Handoff.** The current Synology job clears a shared manifest on success and publishes a success timestamp even on its error path. Before overlap, persist separate batches under the writer lock, pin their contents and link donors, and acknowledge only the verified batch. Keep mutable weekly trees serialized until sealed. Serialize pruning and full scans with writers. Inject interruption, lost events, rename, failed destination, stale snapshot and same-day rerun. Compare paths, content, permissions, symlinks, history and hard-link groups with the existing reference on both copies. On mismatch retain pending work, restore serial operation and reconcile before pruning.

## Reproducing the measurements

Use UTC and decimal GB. Query Loki with `homelab logs query` and Prometheus with `homelab metrics query`. No new backup or directory walk is required.

- From Dec 12 through 25, filter `{job="pve-journal",unit="nightly-chain.service"} !~ "^snoopy"` for dump starts and completions, step starts and chain completion. Subtract the logged duration from the completion timestamp for the start. Join jobs on their full names. Use `nfs-mirror.service` lines for literal data and file counts. Use `daily-backup.service` for fallback, partial and decrypt lines. Compare `offsite-sync-backup.service` modes. On Dec 21 to 25 the check `awk '/nightly chain finished rc=0/{print $NF, ($NF+0>761?"FAIL":"PASS")}'` on those completion lines returns five failures.
- Use `{namespace="garage",pod=~"garage-backup-.*"}` bucket boundaries and `api_s3_request_counter{job="garage"}[20m] @ 1798158540`. Subtract first from last per endpoint. Check timestamps with `backup_last_success_timestamp` before using `backup_output_bytes`, `backup_written_bytes`, `backup_duration_seconds` and `garage_bucket_objects`.
- Subtract first and last `node_disk_written_bytes_total` samples on sda within two minutes either side of start through Synology start. For the snapshot table, match `node_disk_device_mapper_info` to PV claims at the time, then difference `node_disk_reads_completed_total` and `node_disk_read_bytes_total` over 04:23 to 04:54 on Dec 27. Check for counter resets and device reuse. For read latency divide time spent reading by reads completed. Use 00:51:20 to 01:22:56 on Dec 25 and 13:45 to 17:55 on Dec 27. Sample boundaries limit precision.
