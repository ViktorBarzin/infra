# Immich Postgres: WAL archive and weekly base instead of nightly full dumps; MySQL: drop the frozen schemas

Status: approved 2026-12-27 after two blind challengers; their findings are folded in below. Steps 1 to 6 landed and applied on 2026-12-27; step 7 waits for 3 passing weeks of the restore test. Decisions are Viktor's from the 2026-12-27 session. This replaces decision 5 of `2026-12-26-postgres-wal-archive.md` ("MySQL and the Immich Postgres keep their nightly dumps for now").

## Why

Every night the Immich Postgres is exported whole (1.30 GB, 6:34) although it changes by about 140 MB of WAL a day, and the MySQL dump rewrites seven schemas that have been read-only since their apps moved to Postgres on 2026-12-26. A WAL archive with a weekly base copies only the change for Immich, and dropping the frozen schemas leaves MySQL with a dump of a few MB.

## Decisions (settled)

1. **Immich Postgres:** continuous WAL archive to `/srv/nfs/immich/postgresql-wal` by its own `archive_command`, a weekly physical base backup, and an automated weekly restore test. The nightly `pg_dumpall` stays until that test has passed 3 weeks running; then a portable `pg_dumpall` runs monthly and before every Immich Postgres image change.
2. **MySQL: no binary log.** Both challengers found that 7 of the 9 schemas are `READ ONLY` after the move to Postgres, and the two that change (uptimekuma, phpipam) dump to 3.7 MB. A binary log of Uptime Kuma's heartbeat churn would ship more than that dump. Viktor chose to drop the frozen schemas now, ahead of step 8 of `2026-12-26-mysql-to-postgres-plan.md`, with a final dump of each kept in `/srv/nfs/mysql-backup/archive/`.
3. The Immich restart for `archive_mode` happens at once (2026-12-27 evening).

## Facts measured on 2026-12-27

| Fact | Value |
|---|---|
| Immich Postgres | Deployment `immich/immich-postgresql`, PG 15.14, image `ghcr.io/immich-app/postgres:15-vectorchord0.4.3-pgvectors0.2.0`, 1.75 GB of data, volume 20 Gi (at its autoresize limit), 15 GB free, `pg_wal` 3.7 GB |
| WAL written | `pg_stat_wal.wal_bytes` 9.06 GB since 2026-10-23, about 140 MB a day; bursts of 3.7 GB (2026-12-19); zstd -3 on real segments: 1.3-2.5x |
| Nightly dump | `pg_dumpall` gzip, 1,295-1,299 MB, `/srv/nfs/immich/postgresql`, 14 days |
| Copy route | `/srv/nfs/immich/` goes from NFS straight to the Synology (offsite-sync Step 2, from the inotify change log), not through sda |
| Bytes a week | today 7 x 1.30 = 9.1 GB; planned: base about 1.0-1.3 GB + WAL 0.4-0.8 GB, about 1.5-2 GB |

## Design

```
immich-postgresql ─ archive_command (files/archive-wal.sh, zstd) ─> /srv/nfs/immich/postgresql-wal/ ─┐
                  ─ weekly pg_basebackup -X stream, Thursday 13:00 UTC ─> /srv/nfs/immich/postgresql-base/ ─┴─> Synology
                                                                         (nightly: whole folders, not only the change log)
```

Steps, each landed and checked before the next:

1. **Archive.** NFS volume `immich-postgresql-wal` at `/wal-archive`; override conf `archive_mode = on`, `archive_command = 'sh /scripts/archive-wal.sh %p %f'`, `archive_timeout = 15min`; `pg_hba` line `host replication immich all scram-sha-256` added by the init container. `archive-wal.sh` succeeds on an identical file already archived and fails on a different one, overwrites a leftover `.part`, and syncs before and after the rename (`tests/immich-archive-wal.test.sh`). Check: `pg_stat_archiver` `archived_count` rising, `failed_count` 0.
2. **Weekly base.** A new CronJob outside the nightly chain, Thursday 13:00 UTC (away from the Wednesday 13:00 CNPG base and the Tuesday 10:00 password rotation): `pg_basebackup -Ft -z -X stream` to `postgresql-base/<stamp>/`, with the image digest written next to it. The older base and the WAL before it are pruned only after the newer base has passed a restore test.
3. **Off-host completeness.** offsite-sync Step 2 copies the whole `postgresql-wal/` and `postgresql-base/` folders every night, whatever the change log holds; a nightly check lists the Synology copy and fails on a gap in the segment names since the oldest kept base.
4. **Metrics and alerts.** A small CronJob every 15 min pushes `pg_stat_archiver` (archived and failed counts, last archived time) and the `pg_wal` size. Alerts: failed count rising; last archived WAL older than 90 min; `pg_wal` over 6 GB; newest base older than 8 days; Synology gap check failed; restore test failed or older than 8 days.
5. **Restore test, weekly (Friday).** An hourly CronJob writes a marker row and `count(*)` of `asset` into a `verify_probe` table. The test Job starts a throwaway Postgres from the base's image digest in a scratch namespace, with the archive mounted **read-only** and `-c archive_mode=off`, restores the newest base and replays the archive to a target time with an explicit `recovery_target_timeline`, then checks the marker before the target is present and the next one is not, `count(*)` of `asset` matches the marker, one `smart_search` nearest-neighbour query uses the vchord index, and `pg_amcheck` passes on the main tables. The target is the marker's xid (`recovery_target_xid`), which stops replay at exactly that commit; the marker stores the asset count read before and after its insert and only a marker where they match is used. Monthly (first Friday) it runs from the Synology copy instead of the host copy: the cluster cannot mount the Synology's Backup share (its export squashes every uid), so host timer `immich-synology-pull` pulls the two folders back over SSH into `/srv/nfs/immich-synology-copy/` an hour before.
6. **Docs.** `docs/runbooks/restore-postgresql.md` (Immich point-in-time restore, `recovery_target_timeline` explicit, the image digest at the target time), `docs/architecture/backup-dr.md`, `docs/agents/databases.md`, `docs/agents/storage-backup.md`.
7. **Nightly dump stops** (done 2026-12-28, brought forward by Viktor: the dump runs weekly in the chain's Sunday run, 28-day retention, and the freshness rule stays shared with `postgresql-backup` at 8 days, since both are weekly) after step 5 has passed 3 weeks running: the `postgresql-backup` CronJob annotation goes from `daily` to a monthly schedule outside the chain, and the freshness rule shared with `postgresql-backup` (`backup_last_success_timestamp{job=~"postgresql-backup|immich-postgresql-backup"} > 129600`) is split, with Immich's set to 32 days; `scripts/cluster_healthcheck.sh` follows.

## Rollback

Each step is separate. `archive_mode = off` in the override restores today's behaviour after one restart; the nightly dump runs until step 7.

## Risks the plan accepts

- `/srv/nfs` is exported `async`, so a host power loss can tear the newest archived segments. The Synology gap check (step 3) and a fresh base after any host crash cover it.
- If archiving stalls, WAL piles up in `pg_wal`: 15 GB free is about four 3.7 GB bursts, not 100 days. The `pg_wal` size alert fires at 6 GB.
- A physical base restores only with the same vchord and pgvecto.rs builds; the base stores its image digest and step 2 takes a new base after every image change.
- The Immich Postgres pod now needs the NFS mount to start. Immich itself already needs NFS for its library.
