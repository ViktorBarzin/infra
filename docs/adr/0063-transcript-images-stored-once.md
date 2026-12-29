# ADR-0063: Transcript images stored once; the session store backup is a chain

- Status: accepted; the backup half amended 2026-12-27
- Date: 2026-12-26
- Related: ADR-0039 (the session store), ADR-0051 (Pi and Codex), ADR-0057 (the Session viewer on the same server), ADR-0062 (DNS history in ClickHouse), `docs/plans/2026-12-26-infra-audit-followups.md` (phase 2), `docs/architecture/claude-session-store.md`, `docs/runbooks/restore-claude-sessions.md`

## Context

`claude.lines` keeps every transcript line in `raw`, verbatim, and computes every other column from it. A screenshot or an image file that Claude Code reads lands in the line as base64, often twice: once in the content block (`"data"`) and once in the Read tool's `toolUseResult` (`"base64"`). Measured on 2026-12-26:

| | |
|---|---|
| Rows | 4.77M |
| `raw` | 44 GiB, 16.2 GiB on disk (ZSTD(3) reaches only 2.7:1 on base64) |
| Base64 under `"data"` | 92,093 strings, 17.6 GiB |
| Base64 under `"base64"` | 35,785 strings, 6.0 GiB |
| Distinct images | 36,139 by the audit's count of `"data"` alone |
| Late lines | 13,818 lines in 7 days arrived with `ts` older than 14 days |

`lines` was partitioned by month. A month's partition (11.4 GiB for December) kept merging all month, and each merge wrote parts with new names. The backup took a full each Sunday and an incremental against that full on other days, so the incrementals grew from 3 to 5 GB through the week and repeated each other. With five fulls kept, one copy of `/srv/nfs/claude-sessions-backup` was 230 GB for a 22 GB database, and it exists three times: NFS, sda and the Synology.

The backup also left out two databases on the same server: `langfuse` (the Session viewer, 1.6 GiB) and the raw `netsec` tables (9.4 GiB). `langfuse` was left out as a copy that the backfill rebuilds (spec 006, store.no-backup), but the backfill cannot rebuild pi sessions or in-cluster agent sessions. Viktor left the raw `netsec` tables out on 2026-11-11, because at their steady state, about 75 GB with the 365-day TTL full, they would not fit the Synology, which then ran 91-98% full. ADR-0062 makes ClickHouse the only DNS history older than 14 days, so `netsec.technitium` needs a backup.

## Decision

- **Each image is stored once, as bytes.** `claude.images` holds one row per image, keyed by its SHA-256, decoded from base64. `claude.lines_store` holds the line with each image's base64 cut out, and two arrays: `image_hashes` and `image_offsets` (where in `raw` each image goes back). The reference lives outside the text, so no transcript text can be mistaken for one.
- **ClickHouse splits the line, not the ingester.** The ingester sends whole lines to `claude.lines_in`, a `Null` table. Its columns compute the split, and three materialized views write `lines_store`, `images` and `blocks`. A base64 string is cut only when it is a whole JSON string under `"data"` or `"base64"`, 100 characters or more, and decoding and encoding it gives the same characters back. Before a line is stored, the split is undone the way the view does it and compared with the original; a line that does not come back exactly is stored whole.
- **`claude.lines` is a view that returns every line byte for byte.** It reads each image through the dictionary `claude.images_dict` and puts the base64 back. Every reader keeps the name it used. The views that read only non-image fields (`requests`, `sessions`, `model_costs`, `turns`) read `lines_store` directly. A line whose image is missing fails with an error when its `raw` is read, rather than coming back without the image.
- **Weekly partitions** (`toMonday(ts)`) for `lines_store` and `images`. The `ORDER BY` stays.
- **The backup is a chain over three databases.** `backup.sh` saves `DATABASE claude, DATABASE langfuse, DATABASE netsec`, raw `netsec` included. Spec 006 changes with it: store.backed-up replaces store.no-backup. Sunday takes a full; every other run is an incremental on the run before. Retention is 35 days, and a chain is deleted as one unit when its newest backup is older than that. The chains come from each backup's `.backup` metadata, which names its base. After a full, each of its files whose name, size and checksum in `.backup` match a file stored in an older backup becomes a hard link to it.

The rebuild ran once, with ingest stopped, after a full backup under a name retention never matches. Every row of the view was compared with the old table before the names were swapped.

## Considered options

- **No dedupe; only weekly partitions and the chain.** Turned down. The images would still be about half of the table and of every full.
- **Drop the images.** Turned down. The store is the copy a rebuilt devvm restores transcripts from (ADR-0039), and `claude --resume` needs the lines as they were.
- **Daily partitions.** Turned down. Late lines (13,818 in a week) would reopen many small partitions, and the backup gains little over weeks.
- **The ingester splits the images.** Not chosen. Every copy of the binary would need the change, and the split would live in Go and the rebuild in SQL. In ClickHouse one definition serves the ingest and the rebuild.
- **A marker inside the text** (for example a control character and the hash). Not chosen. Valid JSON cannot hold a raw control character, so `JSONExtract*` on the stored line would fail; any JSON-valid marker can occur in a transcript, this ADR included.

## Consequences

- Measured on 2026-12-26, the day of the rebuild: the 4,768,974 lines take 9.04 GiB on disk, 3.56 GiB in `lines_store` and 5.48 GiB for 36,954 images in `images`, against 16.39 GiB in the old `lines`. The `claude` database went from 22.31 to 13.04 GiB. Every row read through the view matched the old table.
- The first full of the new chain holds all three databases and is 26 GB (`claude` 14, `langfuse` 1.7, `netsec` 11), of which 2.5 GB are hard links to older backups. The last full of the old layout, on 2026-12-20, was 18 GB for `claude` and the rollups, and its week of incrementals added 23 GB. An incremental one hour after the new full was 134 MB. The folder stays near 260 GB until the chains from before the rebuild expire, the last on 2027-01-30.
- Reading `raw` of image lines through the view costs about twice the old full scan (2.8 s against 1.2 s on a 90,714-line sample), because each image is fetched by hash and encoded again. Columns other than `raw` cost the same as before. For JSON fields other than images, read `lines_store.raw`.
- The ingester changed its insert target from `claude.lines` to `claude.lines_in` (homelab v0.80.0). An older binary fails its first transcript insert with `ACCESS_DENIED`; `t3-provision-users` (daily at 04:30, or `sudo systemctl start t3-provision-users.service`) builds `/usr/local/bin/homelab` from master and replaces it.
- The view runs as its caller (`SQL SECURITY INVOKER`), and `reader` holds `dictGet` on `claude.images_dict`. ClickHouse 26.11 runs a `DEFINER` view for any other user as a sealed plan without pushing the caller's `WHERE` into it; as `DEFINER`, one session read by `reader` fetched every image and ran past 100 s, and `restore` hit the gateway's 30 s limit.
- `lines_store` started with an empty insert dedup log, so a batch first sent before the swap and sent again later is stored twice instead of dropped. The ingest sends a session's files again from offset 0 when Claude Code moves the session back to a project directory it left (entering and leaving a worktree); the first run after the swap stored 2,284 lines of one such session twice, and they were deleted. Restore reads one copy of each offset. New batches are in the log, so this fades as sessions from before the swap stop moving.
- The dictionary reads `claude.images` as `images_dict`, a user without a password that is accepted only from inside the pod and may read `claude.images` only. A password would be copied into `schema.sql` and into every backup.
- A derived column is recomputed from `lines_store.raw` with `ALTER TABLE ... UPDATE`; that `raw` is valid JSON and lacks only the image bytes.
- Raw `netsec` is in the backup, reversing the decision of 2026-11-11. It grows toward about 75 GB as its 365-day TTL fills, and with it each week's full; with the hard links the folder holds one copy of each unchanged part, so it costs about one full plus the parts written or merged in 35 days. Browsing data is on NFS, sda and the Synology.
- At the 8 MiB/s cap the first full took 54 minutes. `nightly-chain` gives a dump 2 hours (`DUMP_TIMEOUT`), which holds about 59 GB. At December 2026's growth, about 0.4 GiB a day across `claude` and `netsec`, a full reaches that size around March 2027, before raw `netsec` reaches its steady state. The cap, the timeout or the scope of the full must change before then; `backup_duration_seconds` in Pushgateway shows how close a Sunday full is.
- `RESTORE DATABASE claude AS <other>` rewrites the dictionary and the view to the new name, but `images_dict` may read only `claude.images`, so the view of a scratch copy on the same server cannot read its images. Restore tests use a throwaway server, or compare `lines_store` and `images` directly.

## Amendment, 2026-12-27: nightly snapshots replace the chain

Viktor, on 2026-12-26: "With barely changed data we should spend seconds not minutes." The chain did not do that. A Sunday full wrote all 26 GB again in 54 minutes, an incremental took about 10 minutes, and both grow with the data. The image half of this ADR stays as decided. The backup half changes:

- **Each night is a snapshot made with Altinity clickhouse-backup 2.8.5** (`files/snapshot.sh`, the image pinned by digest). `clickhouse-backup create` freezes every table of `claude`, `langfuse` and `netsec` into a local backup of hard links on the data volume, so the job runs on the server's node with the same volume mounted. It is still the CronJob `clickhouse-backup`, started by nightly-chain.
- **One tar per data part on the share, hard-linked across nights.** The script writes `snap-<stamp>/shadow/<db>/<table>/<disk>/<part>.<id>.tar`, where `<id>` is the first 16 hex digits of the SHA-256 of the part's `checksums.txt`. A tar that the previous snapshot holds under the same path becomes a hard link to that file. A part never changes once written, so a night writes only the parts created since the last snapshot. tar sleeps one second after each 8 MiB it writes.
- **Each snapshot stands alone.** Retention deletes a snapshot 35 days after its stamp, each on its own, and never the newest. An unfinished run leaves `snap-<stamp>.part`, which the next run links from and deletes a day later. The native chains keep the retention they were written under; the last is gone about 2027-01-31.
- The Pushgateway job `claude-sessions-backup` keeps its metrics, and with them the alerts, and adds `backup_written_bytes`.

Why a tar per part and not the part's files: clickhouse-backup's local backup held 332,548 files in 2,058 parts on 2026-12-26. `netsec.eve` keeps its JSON `payload` as about 1,000 dynamic subcolumns, so each of its parts holds about 2,000 files, 76% of all files. Over the NFS mount, `rsync --link-dest` made 243 links a second: 23 minutes a night only to link files that did not change. 35 snapshots of files would also hold 11.6 million names for nfs-mirror and offsite-sync to walk. A tar per part is 2,058 links.

Considered options:

- **`rsync --link-dest` of the files**, the first design. Turned down for the 23 minutes and the 11.6 million names above.
- **Native `BACKUP` with a full once a month.** Turned down. Each incremental holds everything since its base, so they grow through the month, and a restore needs the whole chain.
- **clickhouse-backup's own incrementals (`--diff-from-remote`).** Turned down. They depend on their base as the native ones do, and they need remote storage set up.
- **kopia or restic over the frozen files.** Not chosen. Both store each part once, but they add a repository format and a second tool to every restore, and they still read every file each night.

Consequences, measured on 2026-12-26 and 2026-12-27:

- The first copy wrote 27.1 GB at 4 to 8 MB/s over seven runs. Each stopped or was stopped on etcd's WAL fsync p99 or a node reboot, and the next linked what it had written; the last took 16 minutes.
- The run right after it took 45 s. It linked 2,003 part tars (27.0 GB) and wrote 79 (119 MB), parts that ClickHouse had merged in between; `create` took 17 s, and the second snapshot added 115 MB to the share.
- With the first snapshot and every unfinished run deleted, no tar of the second had another link. Every table of the three databases came back from it on a throwaway server in 64 minutes and matched live: rows below a cutoff in every table, and hashes of sample days and months.
- `rsync -H`, as nfs-mirror and offsite-sync run it, sent the two snapshots as 2,173 files and 2,003 hard links.
- `create` takes 33 to 55 s each night whatever changed, and `delete local` removes the same 332,548 links again. Most of both is `netsec.eve`. They are metadata writes on the SAS pool, and on a busy evening etcd's WAL fsync p99 rose a few minutes after them. Fewer dynamic paths in `netsec.eve`'s `payload` (`max_dynamic_paths`) would cut both about tenfold; that is a schema change to `netsec` and not part of this amendment.
- Merges write parts under new names, so a night writes every part merged since the last snapshot. In December 2026 the parts still active from each day came to 0.3 to 0.5 GB on most days and 2.3 to 2.8 GB on days with large merges (2026-12-20 and 2026-12-23): 1 to 6 minutes at the cap.
- A restore unpacks tars, then `clickhouse-backup restore` attaches the parts by hard link. The unpack can be throttled, which the native `RESTORE` could not be. Steps: `docs/runbooks/restore-claude-sessions.md`.
- The job needs the server's ReadWriteOnce volume, which a second pod can mount only on the same node; a required pod affinity puts it there. It runs as uid 101 with `enable_service_links = false`, because the Service `clickhouse` would set `CLICKHOUSE_PORT=tcp://...:8123`, which clickhouse-backup reads as its port.
- `clickhouse-backup create` makes a folder `backup/` on every ClickHouse disk, the `backups` disk on the share included; the script removes it there.
- The first run after the share is lost writes everything again: 27 GB at the cap is about an hour. `DUMP_TIMEOUT` (2 hours) bounds it, as it bounded a full before.
