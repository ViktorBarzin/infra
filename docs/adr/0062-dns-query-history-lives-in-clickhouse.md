# ADR-0062: DNS query history lives in ClickHouse; Technitium's Postgres log keeps 14 days

- Status: accepted
- Date: 2026-12-26
- Related: `docs/plans/2026-12-26-infra-audit-followups.md` (phase 2), `docs/architecture/dns.md` ("Query Logging"), `docs/runbooks/network-ids.md` ("Technitium query log"), ADR-0060

## Context

All three Technitium instances write every query to the Postgres table `dns_logs` (database `technitium` on the shared CNPG cluster). The primary's query-log app deletes rows older than `maxLogDays`, which was 90. Since 2026-11-11 CronJob `netsec-technitium` copies each new row into ClickHouse `netsec.technitium` within 15 minutes. ClickHouse keeps the raw rows 365 days and the `technitium_hourly` rollup forever.

So the same 90 days were stored twice. Measured on 2026-12-26:

| | Postgres `dns_logs` | ClickHouse `netsec.technitium` |
|---|---|---|
| Rows | 31.9M, about 360k a day | the same rows, plus older ones back to 2026-08-13 |
| Size | 18 GB on disk (5.1 GB table, 13 GB in ten indexes) | 556 MiB |
| Backup | nightly `pg_dump` of 6.7 GB, copied on to the sda mirror and the Synology | `clickhouse-backup` |

Since 2026-12-26 AdGuard Home on the Sofia Flint answers the household (ADR-0060). Its query log goes only to ClickHouse (`instance = 'agh'`), so the household's lookup history was already ClickHouse-only. `dns_logs` now holds the lookups of pods, VLAN 10 and 20, and the homelab names AdGuard Home forwards.

Two things read `dns_logs`: the Technitium Grafana dashboard (24 hours by default) and the netsec copy (the newest 20,000 rows). Nothing else reads it: on 2026-12-26 the infra repo, the other repos under `~/code` and Grafana's database had no other reader.

## Decision

- **ClickHouse `netsec.technitium` is the DNS query history.** A question about lookups older than 14 days goes there, through `homelab netsec sql`. `homelab how` routes DNS-history questions there.
- **Technitium's Postgres log keeps 14 days.** The primary's app runs with `maxLogDays=14`, set every 6 hours by CronJob `technitium-password-sync` in `stacks/technitium`. The replicas keep `maxLogDays=0`, because their app version deletes by row count and would remove rows inside the window.
- **The cut waits for two checks.** First, every Postgres row is in ClickHouse: on 2026-12-26 one row was missing (2026-12-16, during the PTR flood) and was copied, and the per-day counts then matched for all 90 days. Second, raw `netsec` is in the ClickHouse backup, and a restore of it was tested.

## Considered options

- **Keep 90 days.** Turned down. It keeps a second copy of history that ClickHouse holds in 3% of the space, and it puts 6.7 GB through the nightly dump and both backup copies.
- **7 days.** Turned down. A row that the copy misses can be filled again only from Postgres, so the Postgres window is the time to notice a copy gap or a long ClickHouse outage. 14 days gives two weeks for that. The extra 7 days cost about 2.5M rows.
- **Drop the Postgres log.** Turned down. The netsec copy reads from it, and Technitium has no app that writes to ClickHouse, so a new collector would be necessary. The Technitium Grafana dashboard reads it too, and netsec has no Grafana datasource, because every Authentik user can read Grafana.

## Consequences

- The nightly `technitium` dump gets smaller. 14 days at today's rate is about 5M rows, against 31.9M rows for the 6.7 GB dump. Until 2026-12-30 the window also holds the 6.6M rows of the 2026-12-16 flood.
- The table files do not get smaller. Postgres reuses the freed space inside the table, so the table stops growing. Only `VACUUM FULL` returns the space to the volume, and it locks the table while it runs.
- ClickHouse holds the only lookups older than 14 days. To restore them, restore `netsec` from `clickhouse-backup` (`docs/runbooks/restore-claude-sessions.md`); the copy then fills the last 14 days from Postgres. A lost Postgres database loses at most the newest 15 minutes of history, the rows not yet copied; restore it from its dump (`docs/runbooks/restore-postgresql.md`).
- A row that the copy misses is lost when Postgres deletes it 14 days later. In the 90 days to 2026-12-26 the copy missed one row. `docs/runbooks/network-ids.md` has the check and the fill.
- The app deletes old rows with one `DELETE` statement every cleanup run, under Npgsql's default command timeout of 30 seconds, because its connection string sets none. A large backlog can run past the timeout, roll back and start again on every run. The cut from 90 to 14 days on 2026-12-26 removed 20,356,289 rows, so they were deleted by hand, one day per statement, before `maxLogDays` changed (`docs/architecture/dns.md`, "Query Logging"). In normal operation each run deletes about 15 minutes of rows.
- The Technitium Grafana dashboard shows at most 14 days. Its quick ranges stop at 14 days.

## Amendment 2026-12-27: one day, unlogged

`dns_logs` keeps 1 day, not 14, and is an UNLOGGED table. At 14 days it was 18 GB of the CNPG cluster's 46 GB, so it was 40% of every weekly base backup of the WAL archive, and its inserts with 15 indexes were about 9% of the cluster's WAL (`docs/plans/2026-12-27-postgres-wal-reduction.md`). ClickHouse had every row of the 14 days, checked by per-day counts, before the old rows were dropped. The Grafana dashboard reads 24 hours.

- The window to notice a copy gap is now one day; `NetsecTechnitiumStale` fires long before that.
- An UNLOGGED table writes no WAL. It is not in the WAL archive, the base backups or the replicas, and a crash or failover leaves it empty: the rows not yet copied, at most the newest 15 minutes, are lost. Since 2026-12-28 the nightly `pg_dump` keeps its definition but not its rows (`--exclude-table-data`), so no Postgres backup holds them.
- The id sequence `dns_logs_dlid_seq` is detached from the table (`OWNED BY NONE`) and stays logged, so `dlid` keeps rising after a failover and the copy's dlid cursor stays valid.
- The app creates the table logged on a new or restored database. Container `dns-logs-unlogged` in CronJob `technitium-password-sync` (every 6 hours) sets it back.
- The cut replaced the table in one transaction instead of deleting rows: a new unlogged table got the last day's 257,836 rows, the old table was dropped, and the 15 indexes and the primary key were built again under their own names. It held the table lock for 5 seconds.
