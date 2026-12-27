# Shrink the main Postgres WAL

Status: decided by Viktor on 2026-12-27; steps 1 to 3 applied the same day, steps 4 and 5 under investigation.

## Why

The CNPG cluster `pg-cluster-v18` writes about 7.5 GB of WAL a day, and since 2026-12-26 every byte goes to the WAL archive and is copied four times (Garage, NFS, sda, Synology). The archive then costs more than the nightly dump it is meant to replace. In June the same cluster wrote 0.4 to 1.1 GB a day.

## Measured (2026-12-27, `pg_waldump` on the primary, 15:40 to 22:08 UTC)

2.04 GB of WAL in 6.5 hours. By database:

| Database | WAL | Share | What writes it |
|---|---|---|---|
| terraform_state | 396 MB | 19.5% | 177 of 219 states rewritten; CI applied every stack several times |
| wrongmove | 395 MB | 19.4% | embeddings, `property_prepared` TOAST rewrites, pg-boss |
| aiostreams | 257 MB | 12.6% | anime tables: about 517k rows deleted and re-inserted per refresh; cache |
| technitium | 183 MB | 9.0% | `dns_logs` inserts into 15 indexes; table 18 GB of the cluster's 46 GB |
| woodpecker | 181 MB | 8.9% | CI step logs (`log_entries`) |
| authentik | 166 MB | 8.1% | sessions, cache, tasks (kept as is) |

By record type, 24% is hint-bit full-page images (`FPI_FOR_HINT`, data checksums are on), which fall with the inserts and deletes above. `checkpoint_timeout` is already 60 minutes and `wal_compression` is zstd.

## Decisions

1. **Technitium `dns_logs`**: keep 1 day and make the table UNLOGGED. ClickHouse `netsec.technitium` keeps the rows 365 days (ADR-0062, amended).
2. **aiostreams**: `cache`, `anime_records`, `anime_ids`, `anime_synonyms`, `anime_build` and `distributed_locks` UNLOGGED. `anime_build` goes with the data, so after a failover AIOStreams sees no build and rebuilds at its next refresh.
3. **Woodpecker logs**: `WOODPECKER_LOG_STORE=file` on the server pod's `emptyDir`; no backup. Old `log_entries` rows truncated after the switch. Logs are read only for recent failures.
4. **Terraform state rewrites**: investigate which attributes change on every refresh, then stop them.
5. **wrongmove**: investigate which writes are avoidable rewrites.

## Steps

1. Swap `dns_logs` for an unlogged table holding the last day, in one transaction (done 22:21 UTC, 5 s lock, 18 GB to 121 MB). `technitium-password-sync` sets `maxLogDays` 1 and keeps the table unlogged.
2. aiostreams init container `pg-unlogged` sets its tables unlogged at every pod start.
3. Woodpecker values: file log store; then `TRUNCATE log_entries`.
4. and 5. Findings come back as a decision for Viktor before any change.

Check: WAL per day from `pg_stat_wal` and the archived bytes per day in `/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal`, a day after the last step.
