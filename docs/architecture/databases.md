# Databases

## Overview

The cluster provides shared database services (PostgreSQL, MySQL, Redis) for multi-tenant workloads with automated credential rotation via Vault. PostgreSQL uses CloudNativePG (CNPG), which apps reach directly with no pooler, MySQL runs as a single StatefulSet (`mysql-v26`), and Redis provides a shared cache layer. SQLite is used for per-app local storage with careful attention to filesystem compatibility.

## Architecture Diagram

```mermaid
graph TB
    subgraph Apps
        A1[trading-bot]
        A2[apple-health-data]
        A3[wrongmove]
        A4[claude-memory-mcp]
    end

    subgraph PostgreSQL
        A1 --> CNPG_RW[CNPG primary<br/>pg-cluster-v18, PG 18]
        A2 --> CNPG_RW
        A4 --> CNPG_RW
        CNPG_RW --> CNPG_R1[CNPG replicas x2]
    end

    subgraph MySQL
        A3 --> MYC[MySQL 26.7<br/>mysql-v26-0]
        MYC --> LVM1[Proxmox-LVM Storage]
        MYC -.anti-affinity.-> NODE1[Exclude GPU nodes]
    end

    subgraph Redis
        A1 --> RED[Redis<br/>redis-master.redis.svc.cluster.local]
    end

    subgraph Vault
        V[Vault DB Engine]
        V -.7-day rotation.-> CNPG_RW
        V -.7-day rotation.-> MYC
    end

    style CNPG_RW fill:#2088ff
    style MYC fill:#f39c12
    style RED fill:#dc382d
```

## Components

| Component | Version | Location | Purpose |
|-----------|---------|----------|---------|
| PostgreSQL (CNPG) | PG 18.6 with PostGIS and pgvector (`ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18-pgvector0.8.7-20261117`, pinned by digest; `vector` is a trusted extension, so a database owner can create it; PostGIS needs a superuser) | `dbaas` namespace | `pg-cluster-v18`: primary + 1 replica, auto-failover. The PG16 rollback copy `pg-cluster` was deleted on 2026-12-07 |
| PgBouncer | 1.26.2 | `authentik` namespace | Pools Authentik's own connections only, in transaction mode; Authentik's LISTEN and advisory-lock sessions go straight to the primary. App databases have no pooler |
| MySQL | 26.10.0 (`docker.io/library/mysql:26.10.0`) | `dbaas` namespace | Single MySQL instance (StatefulSet `mysql-v26`). The 8.4.8 rollback copy `mysql-standalone` was deleted on 2026-12-26 |
| Redis | Latest | `redis` namespace | Shared cache layer |
| Vault DB Engine | - | `vault` namespace | Automated credential rotation |

### Database Endpoints

| Service | Endpoint | Notes |
|---------|----------|-------|
| PostgreSQL (primary) | `pg-cluster-rw.dbaas.svc.cluster.local` | `postgresql_host` in `config.tfvars`. CoreDNS answers it with the primary of `var.pg_active_cluster` |
| MySQL | `mysql.dbaas.svc.cluster.local` | Selects the pod named by `local.mysql_active` (`mysql-v26` since 2026-10-15) |
| Redis | `redis-master.redis.svc.cluster.local` | `redis_host` in `config.tfvars`. Selects the one pod `redis-v2-0` |
| PostgreSQL (compat) | `postgresql.dbaas.svc.cluster.local` | Compatibility service, selects the primary of `var.pg_active_cluster` |

## How It Works

### PostgreSQL (CNPG)

1. **CNPG Cluster**: Manages PostgreSQL primary and replicas
   - Primary: `pg-cluster-rw.dbaas.svc.cluster.local`
   - Auto-failover on primary failure
   - Replicas for read scaling

2. **Connections**: apps connect directly to the primary. There is no pooler in `dbaas`; PgBouncer runs only in front of Authentik (`stacks/authentik/modules/authentik/pgbouncer.tf`, transaction mode). Each app closes its own idle connections instead (`docs/agents/databases.md`, "Idle connections and Authentik's reserved slots"). `max_connections` is 400 on `pg-cluster-v18` (raised from 200 to 300 on 2026-11-16 for Cloud, backlog B15, to 350 on 2026-12-02 for wrongmove, bead wm-kbg7, and to 400 on 2026-12-26 for the apps that moved from MySQL), so each app's pool size counts against one shared budget. Server-side TCP keepalives (idle 60 s, interval 10 s, count 6, `tcp_user_timeout` 120 s, since 2026-12-26) drop the session of a pod that died without closing it about 2 min after its last traffic; before, the kernel's 7200 s default kept such sessions for over 2 h (`docs/agents/databases.md`, "CNPG tuning").

3. **Credential Rotation**: Vault DB engine rotates credentials every 7 days
   - Apps fetch credentials from Vault on startup
   - Vault manages rotation lifecycle

4. **Uptime check**: Uptime Kuma monitor `PostgreSQL pg-cluster (dbaas)` logs into `pg-cluster-rw` every 60 s as `uptime_kuma_probe` (CONNECT on `postgres` only, connection limit 3) and runs `SELECT 1`, so a full connection table or an auth failure shows as down, not only a dead pod. The role and its password are owned by `stacks/uptime-kuma` (added 2026-10-10).

5. **Verify probe**: the pg-cluster verify Job (`stacks/dbaas/verify.sh`, run by `scripts/verify/run`, see `docs/runbooks/verify-jobs.md`) logs in as `verify_probe`. It owns only the `verify_probe` scratch database, where it writes a row on the primary, reads it back on a replica and drops the table; it has `pg_monitor` for `pg_stat_replication` and CONNECT on `dawarich` and `claude_memory` for the PostGIS and pgvector queries. Connection limit 3, no superuser. The role and database are created by `null_resource.pg_verify_probe` in `stacks/dbaas`; the password is a Vault static role (`pg-verify-probe`, 7-day rotation) delivered to the `verify` namespace by ESO (added 2026-10-10).

6. **Metrics and alerts**: Prometheus scrapes CNPG's built-in exporter (port 9187) with the `cnpg` job, which adds `cnpg_cluster` and `cnpg_role` labels. On top of CNPG's default queries, `pg-cluster-v18` loads the ConfigMap `dbaas/pg-custom-queries` (`kubernetes_config_map.pg_custom_queries` in `stacks/dbaas`; labelled `cnpg.io/reload`, so an edit reloads without a restart). It exports `cnpg_pg_notification_queue_usage`, the fraction of the cluster-wide `NOTIFY` queue in use, from the primary only (added 2026-10-16 for the realtime contract in the default app stack ADR, app-stack `docs/adr/0001-default-app-stack.md`), `cnpg_cloud_provisioner_foreign_roles_count`, the number of roles Cloud's `cloud_provisioner` administers whose name is not `p_*`, and `cnpg_cloud_provisioner_role_limits_unlimited` and `cnpg_cloud_provisioner_role_limits_connlimit_sum`, Cloud's LOGIN roles with no CONNECTION LIMIT or one above 20 and the sum of their limits (added 2026-11-13; `docs/agents/databases.md`, "Cloud on the shared CNPG cluster"). App data freshness, read in the app's database as `cnpg_metrics_exporter` with column grants only (`null_resource.pg_metrics_exporter_app_grants`): `cnpg_dawarich_points_last_created_timestamp_seconds` (Viktor's newest Dawarich point), `cnpg_payslip_freshness_latest_pay_date_timestamp_seconds` and `..._latest_deposit_date_timestamp_seconds`, and `cnpg_uk_price_index_latest_month_timestamp_seconds{series}` (added 2026-12-30; they replaced CronJobs that pushed the same values, and feed `DawarichIngestionStale`, `PayslipStale` and `UkInflationStale`). A query that fails or finds no row exports nothing, and the `DawarichIngestionMonitorStale` or `PayslipFreshnessExportStale` alert fires. A migration that recreates one of those tables drops its grant: re-apply `dbaas` after bumping `script` on that resource. Alerts: `PGConnectionsHigh` (>85% of `max_connections` for 10m), `PGConnectionsCritical` (>95% for 3m), `PGNotifyQueueHigh` (`NOTIFY` queue above 50% for 5m, warning), `CloudProvisionerForeignRole` (any such role for 2m), `CloudProjectRoleUnlimited` (any such role for 2m) and `CloudProjectConnectionsOverCeiling` (sum above 68 for 5m); the last three are critical and page. The queue holds 8 GB for every database on the cluster; once it is full, every `NOTIFY` fails at `COMMIT`. The usual cause is a `LISTEN` session left idle inside an open transaction. The rollback copy `pg-cluster` does not load the custom queries.

**Used by**:
- trading-bot
- apple-health-data (health)
- linkwarden
- woodpecker
- claude-memory-mcp
- tripit
- langfuse (Session viewer: users, organisations, project keys; its session data is in ClickHouse)
- grafana (Grafana's own state since 2026-12-26: role `grafana`, CONNECTION LIMIT 8, pool 5)
- roundcubemail (since 2026-12-26: role `roundcubemail`, CONNECTION LIMIT 5)
- speedtest (since 2026-12-26: role `speedtest`, CONNECTION LIMIT 5)
- shlink (since 2026-12-26: role `shlink`, CONNECTION LIMIT 12)
- 5 active PG roles

### MySQL standalone

1. **Topology**: one MySQL 26.10.0 instance, a raw `kubernetes_stateful_set_v1` (`mysql-v26`) in `stacks/dbaas/modules/dbaas/main.tf`. It took over from the 8.4.8 StatefulSet `mysql-standalone` on 2026-10-15 in a blue-green move (`docs/runbooks/mysql-major-upgrade.md`), and `local.mysql_active` names the instance the `mysql` Service points at. `mysql-standalone` was kept as a read-only rollback copy until 2026-12-26, when it, its PVC and its Services were deleted; rollback now means restoring the nightly per-database dumps (`docs/runbooks/restore-mysql.md`). `mysql-standalone` itself replaced the MySQL InnoDB Cluster on 2026-04-16.

2. **Storage**: PVC `data-mysql-v26-0`, 30Gi on `proxmox-lvm-encrypted-sas` (the SAS RAID1, autoresizer limit 60Gi).

3. **Anti-Affinity**: excludes nodes labelled `nvidia.com/gpu.present=true`, keeping the database off the GPU node.

4. **Resource Allocation**: 1152Mi request / 2Gi limit, 256 MiB InnoDB buffer pool. It was 4Gi/6Gi with a 2 GiB pool until 2026-12-26, when seven of nine tenants moved to Postgres, then 1Gi/2Gi until 2027-01-02. The request is the peak working set after the 2026-12-26 restart (928 MiB) plus 20%, rounded up to 64Mi.

5. **Write tuning** (`mysql-standalone-cnf`, shared by `mysql-v26-cnf`): `skip-log-bin`, `innodb_flush_log_at_trx_commit=2`, `innodb_doublewrite=DETECT_ONLY`, `innodb_flush_neighbors=0`, and `innodb_idle_flush_pct=0` (1 from 2026-12-10, 0 since 2026-12-29). It stops the page cleaner from writing dirty pages out in idle seconds, so repeated updates to the same hot page (Uptime Kuma's heartbeat and stat tables) become one write: at 1, `Innodb_data_written` fell from ~38 to ~12 GB/day, but after the 2026-12-26 tenant moves it still wrote every dirty page within ~25 s (9.8 page writes/s for 4.3 row changes/s). At 0 pages are flushed at the 10% redo or 10% dirty-pool low-water marks; crash recovery replays up to ~100 MB of redo. `innodb_io_capacity` stays 2000 so free-page production keeps up (`Innodb_buffer_pool_wait_free` is the counter to watch). The StatefulSet has no config hash, so a cnf change takes effect at the next restart; apply it live with `SET GLOBAL` as well.

The InnoDB Cluster's leftovers (a CR stuck in deletion since 2026-04-18 on the finalizers of the removed operator, its scaled-to-zero StatefulSet, router Deployment, Services, PDB, Secrets and RoleBindings, plus the `mysql.oracle.com` and `zalando.org` kopf CRDs) were removed on 2026-10-10. None of them was in Terraform state.

**Used by** (one schema each, 2026-12-26):
- uptimekuma
- phpipam
- `verify_probe`, written by the MySQL verify Job

Moved to Postgres under `docs/plans/2026-12-26-mysql-to-postgres-plan.md`: roundcubemail, speedtest, shlink, freshrss, forgejo and nextcloud (2026-12-26). Nextcloud used its own `occ db:convert-type` with three workarounds: a stand-in `nextcloud.MD5()` on MySQL (MySQL 26 removed the builtin, and convert-type runs migration data steps on the source, so the source cannot be read-only during it), an emptied target schema instead of `--clear-schema` (which fails on the `oc_sharing_*` foreign keys), and dropping four owned sequences on Snowflake-ID columns (`oc_jobs`, `oc_previews`, `oc_preview_versions`, `oc_preview_locations`) after schema creation, which otherwise break its sequence resync. The rotating password reaches Nextcloud as `NC_dbpassword`, which overrides `config.php`. Forgejo's schema came from `forgejo migrate` and its rows from a DuckDB copy; its own `forgejo dump --database postgres` does not load, because Forgejo 17 declares foreign keys inside CREATE TABLE and the dump creates tables in alphabetical order. Their MySQL schemas stayed `READ ONLY` as a data copy until 2026-12-27.

Grafana moved to Postgres on 2026-12-26 as a fresh start.

On 2026-12-27 the seven moved apps' schemas (roundcubemail, speedtest, shlink, freshrss, grafana, forgejo, nextcloud) and users were dropped, with the empty `resume` and `technitium` schemas, the Vault roles `mysql-grafana`, `mysql-nextcloud`, `mysql-shlink` and `mysql-speedtest`, and `null_resource.mysql_static_user` in `dbaas`. Their final dumps are `/srv/nfs/mysql-backup/archive/<schema>_final_2026-12-27.sql.gz` on the PVE host.

Eight unused schemas (wrongmove, crowdsec, crowdsec-metabase, codimd, finance, finance-backup, vikunja, onlyoffice) and the users `codimd`, `crowdsec`, `wrongmove`, `technitium` and `paperless-ngx` were dropped on 2026-12-26, with the Vault roles `mysql-codimd`, `mysql-wrongmove` and `mysql-technitium`. Their final dumps are on the PVE host in `/srv/nfs/mysql-backup/archive/<schema>_final_2026-12-26.sql.gz`, outside the 14-day rotation. Technitium's query logs go to Postgres since 2026-08-04.

**Observability** (added 2026-10-10, software-currency groundwork): Deployment `mysqld-exporter` in `dbaas` (`prom/mysqld-exporter:v0.20.0`, port 9104; Renovate proposes image bumps) connects to `mysql.dbaas.svc.cluster.local:3306` as the read-only `exporter` user and is scraped by the annotation-driven `kubernetes-pods` job (`app="mysqld-exporter"`). It is a separate Deployment rather than a sidecar, so it can be changed without restarting mysqld. The user has `PROCESS`, `REPLICATION CLIENT` and `SELECT` on `performance_schema` only, with `MAX_USER_CONNECTIONS 3`; it is created by `null_resource.mysql_exporter_user`, a local-exec into the MySQL pod, and its password is derived from the root password (`sha256`), so it rotates with it. Uptime Kuma separately polls MySQL as `MySQL Standalone (dbaas)`, logged in as its own `uptimekuma` user; `internal-monitor-sync` reads that user's password from the `uptime-kuma-db-creds` Secret (Vault static role `mysql-uptimekuma`) on each run, so the weekly rotation reaches the monitor within 10 minutes. The MySQL verify Job logs in as `verify_probe` (ALL on the `verify_probe` schema only, `MAX_USER_CONNECTIONS 3`), created by `null_resource.mysql_verify_probe_user`; its password is the Vault static role `mysql-verify-probe`, delivered by ESO to the `verify` namespace. Alerts: `MysqlStandaloneDown` (no ready replica of the active StatefulSet, `mysql-v26`, critical; the name predates the 26.7 move) and `MySQLNotServing` (`mysql_up == 0` for 5m while the pod is ready, critical; it stays quiet when `MysqlStandaloneDown` already covers the outage).

### Redis

Single **standalone** instance shared by all consumers. Clients talk to `redis-master.redis.svc.cluster.local:6379` (`var.redis_host`), which selects the single redis pod directly. **No Sentinel, no HAProxy, no replicas**: reverted from 3-node HA on 2026-05-30 (see "Why standalone" below). **This is not a pure cache**: db 0, 1, 4 and 5 carry TTL-less queue, stream and Bayes state, so persistence must stay on.

Each consumer logs in as its own ACL user (`acl_users.json`) and its namespace is on the NetworkPolicy allow-list (`local.redis_client_namespaces`). The instance has 16 dbs. Allocation, from each stack's connection string:

| db | Consumers | State |
|---|---|---|
| 0 | Immich (BullMQ `immich_bull:*`), paperless-ngx (Celery broker), Nextcloud (distributed cache and file locking), Dawarich (cache), Rybbit (sessions and counters, on `default`), browser-bridge (`bb:*`), uptime-kuma (monitor) | queues: no TTL |
| 1 | Dawarich (Sidekiq) | queue: no TTL |
| 2 | Dawarich (Action Cable), grampsweb (Celery broker and results) | |
| 3 | Dawarich (Rack::Attack), grampsweb (rate limiter) | |
| 4 | trading-bot (Redis Streams consumer groups); old `affine_job:*` keys from the removed AFFiNE | streams: no TTL |
| 5 | mailserver (rspamd Bayes, history, replies) | Bayes tokens: no TTL |
| 6 | wardrobe (arq queues `arq:tagging`, `arq:images`, caches) | queues |
| 7-10 | free | |
| 11 | tv (share registry) | |
| 12 | tv (channels) | |
| 13 | turnstile-gate (the shared Anubis challenge store) | TTL'd |
| 14 | free | |
| 15 | verify (the redis verify Job's scratch key) | |

A new consumer takes a free db and adds its row here.

**Architecture**:

1 pod in StatefulSet `redis-v2` (`replicas=1`, `podManagementPolicy=Parallel` retained for STS-field immutability), running `redis` + `redis_exporter` containers on an exact `docker.io/library/redis:<version>-alpine` tag (8.12.1 on 2026-12-28; pinned to an immutable tag since 2026-08-16 so a reschedule can never downgrade the binary below the RDB format on the PVC). Data on a `proxmox-lvm-encrypted` PVC (`data-redis-v2-0`, 5Gi→20Gi autoresize).

- `maxmemory=640mb` (83% of the 768Mi pod limit), **`maxmemory-policy=volatile-lru`**. The instance is shared by two workload classes: CACHES (want LRU eviction of disposable keys) and QUEUES (Immich BullMQ `bull:*`, Celery `_kombu:*` — must never be evicted or jobs vanish). `volatile-lru` evicts only keys carrying a TTL (caches set them) and never touches TTL-less keys (queue jobs), serving both correctly in one instance. Backstop: alert `RedisMemoryPressure` at 80% — if it ever fills with non-volatile keys, writes error like `noeviction`.
- Not every queue user is here: Langfuse (the Session viewer) requires `noeviction` for all its keys, because an evicted key is a lost queue job, so it runs its own Valkey, Deployment `langfuse-valkey` in namespace `langfuse` (`maxmemory 256mb`, `noeviction`, no persistence; `stacks/langfuse`), rather than change this instance's policy for everyone.
- Persistence: **AOF is the recovery path** (`appendonly=yes`, `appendfsync=no` since 2026-12-29, `everysec` before); RDB snapshots are down to a single lazy save point, `save 3600 1` (2026-08-16, was `save 900 1 / 300 100 / 60 10000`). Redis loads from `appendonlydir/` whenever AOF is on and never reads `dump.rdb`, so the old cadence wrote a full dataset copy every ~4 min that nothing read back — measured at ~14.7 GB/day of the 18.3 GB/day (30d avg) this PVC put on the IOPS-bound sdc RAID1. The recovery window is ~30 s on a node crash or power loss: with `appendfsync=no` the kernel writes the AOF back about every 30 s (Viktor accepted that on 2026-12-29 to drop the once-a-second fsync, about 5 physical writes/s on the SAS mirror; it was ~1 s with `everysec`). A Redis crash alone loses nothing, and a clean shutdown fsyncs. The one save point that remains is deliberate: it keeps `dump.rdb` ≤1 h stale as a fallback for the case where the AOF will not load (see `aof-load-corrupt-tail-max-size` below), and Redis only performs a final blocking SAVE on clean SIGTERM when at least one save point is configured, so each pod roll leaves a fresh dump behind. Explicit `BGSAVE` is unaffected by save points, so the weekly RDB backup below still works. `aof-load-corrupt-tail-max-size=1024` tolerates ≤1KB of AOF tail garbage from an unclean reboot instead of crashlooping; past that the operator boots from `dump.rdb`.
  - The old disk-wear note here (sdb Samsung 850 EVO, <1 GB/day) described the wrong device: this PVC is an LV in VG `pve` on the **sdc HDD RAID1**, and it was writing 18–22 GB/day, not <1 GB/day.
- Memory `requests=limits=768Mi`. BGSAVE + AOF-rewrite fork can double RSS via COW; `auto-aof-rewrite-percentage=200` + `auto-aof-rewrite-min-size=1gb` (128mb until 2026-12-10, which rewrote the ~43 MB base 64 times a day) keep rewrites to a few a day. The tv app sends ~98% of the AOF bytes, so the AOF grows to ~1 GB between rewrites and a restart replays up to that much. One more rewrite runs every night just before the volume snapshots: the host's `lvm-pvc-snapshot` starts the suspended CronJob `redis-aof-compact` (`compact_aof.sh`, as the ACL user `backup`), so daily-backup copies a ~32 MB base instead of a day of log (since 2026-12-30).
- Service `redis-master` (name/DNS unchanged across the HA teardown so no consumer needed editing). It sets `publishNotReadyAddresses: true` (2026-12-14): pod readiness waits for the exporter sidecar too, and on a reschedule its image pull once kept the only endpoint unpublished for 13 min while redis itself was serving. The image is pinned to an exact version that Renovate bumps through the CI rails. Under Keel it was opted out (`keel.sh/policy=never`) after a patch bump to `:8.0.6-alpine` rejected the AOF config and crashed it; the Keel cutover (batch B11, 2026-10-10) removed the opt-out.
- Weekly RDB backup to NFS (`/srv/nfs/redis-backup/`, Sunday 03:00, 28-day retention, Pushgateway metrics).
- Auth disabled — NetworkPolicy is the isolation layer. `requirepass` + creds rollout to all clients remains a planned follow-up.
- **Downtime model**: a single instance means a pod restart (image bump, node drain, OOM) is a few-seconds cluster-wide Redis blip. Explicitly accepted (Viktor, 2026-05-30) as the price of eliminating the HA failure modes below. There is no PDB (a single-replica PDB would only block node drains).

**Access control (B40, phase R1)**: one named ACL user per consumer namespace, plus `acl-admin`, `exporter`, `backup`, `probe` and `verify` (`stacks/redis/modules/redis/acl_users.json`). Passwords are generated by Terraform into Vault `secret/redis/users`; the aclfile `/data/acl/users.acl` on the PVC holds only `#<sha256>` hashes. The `redis-acl-sync` Job applies the users as `acl-admin` over the network (`ACL SETUSER` in one `MULTI`, then `ACL SAVE`), so no second pod mounts the ReadWriteOnce volume, and it fails closed on any broken input. The `redis` apply runs it only when the users, their rules or the Vault password version change; a new or restored volume gets every user from the seed aclfile. The hourly `redis-r3-counter` CronJob counts clients per user for the R4 gate. The `default` user keeps `on nopass ~* &* +@all` until R4, so clients are unchanged; the NetworkPolicy allow-list stays the fence until then. Runbook: `docs/runbooks/redis-acl.md`.

**Observability**: `oliver006/redis_exporter` sidecar (v1.100.0 on 2026-12-28) on port 9121, auto-scraped. Alerts: `RedisDown`, `RedisMemoryPressure` (>80%), `RedisEvictions`, `RedisForkLatencyHigh` (`redis_latest_fork_seconds > 0.5`; until 2026-10-10 it queried a metric name the exporter does not publish and could not fire), `RedisAOFRewriteLong`, `RedisBackupStale`, `RedisBackupNeverSucceeded`, `RedisAclSyncFailed`, `RedisAclSyncNeverSucceeded`. (`RedisReplicationLagHigh` + `RedisReplicasMissing` removed with the replicas.)

**Why standalone** — HA Redis caused more outages than it prevented in this homelab. Five incidents: (a) 2026-04-04 service selector routed writes to a replica → `READONLY`; (b) 2026-04-19 AM master OOMKilled during BGSAVE+PSYNC (256Mi too tight); (c) 2026-04-19 PM sentinel quorum drift (2 sentinels, no majority) routed writes to a slave; (d) 2026-04-22 five-factor flap cascade (soft anti-affinity co-located pods + aggressive sentinel/probe timing + HAProxy polling race); (e) **2026-05-30 split-brain** — `redis-v2-0` booted during a network partition, hit the init script's deterministic "pod-0 is bootstrap master" fallback, and became a SECOND master alongside the sentinel-elected `redis-v2-2`; HAProxy's `expect rstring role:master` matched both and round-robined client connections across them, so Immich enqueued BullMQ jobs on one master while its workers blocked-popped on the other → every queue wedged, new-upload thumbnails 404'd cluster-wide. The 3-sentinel design (beads `code-v2b`) was built specifically to prevent split-brain after incident (c), yet the bootstrap fallback manufactured one anyway. Conclusion: for a homelab cache/broker, a single instance with a few-seconds restart blip is strictly simpler and more reliable than chasing Sentinel correctness. Mirrors the MySQL InnoDB-Cluster → standalone reversion (2026-04-16). Post-mortem: `docs/post-mortems/2026-05-30-redis-split-brain.md`.

### ClickHouse (rybbit)

Single-replica Deployment `clickhouse` in the `rybbit` namespace (`clickhouse/clickhouse-server:26.11.22.26`, `Recreate` strategy), the event store for Rybbit analytics and the Raw events store of the Event pipeline (database `events_raw`, kept forever; ADR-0041, `docs/runbooks/product-analytics.md`). Rybbit's replay tables keep 90 days: a one-shot Job `clickhouse-schema-<hash>` sets their TTL after every change of its script, the ClickHouse image or the Rybbit image, because Rybbit creates them with 30 days. Data on the `rybbit-clickhouse-data-proxmox` PVC. Config overrides live in ConfigMap `clickhouse-memory-config`, mounted into `config.d/` (`memory.xml` for the memory cap and the disabled system logs, the same list as `claude-sessions`, so no job truncates them, `prometheus.xml` for metrics). `profile.xml`, mounted into `users.d/`, sets `input_format_read_datetime_number_as_raw_value=1` for the `default` profile. Since ClickHouse 26.8 a bare JSON integer for a `DateTime64` column is read as Unix seconds. Rybbit sends replay timestamps as millisecond integers, so without this setting every `session_replay_events` row lands at 9999-12-31 and the replay TTL never fires (infra#206). Check this setting again before any ClickHouse upgrade that changes JSON input parsing.

**Observability** (added 2026-10-10, software-currency groundwork): ClickHouse's built-in Prometheus endpoint on port 9363 (`/metrics`), scraped by the annotation-driven `kubernetes-pods` job, so its series carry `job="kubernetes-pods", namespace="rybbit", app="clickhouse"`. It exports `ClickHouseMetrics_*`, `ClickHouseHistogramMetrics_*` and `ClickHouseAsyncMetrics_*`, about 1,300 series. ProfileEvents (1,586 more series, mostly zero) and errors are off; turn them on in `prometheus.xml` when a dashboard or alert needs them. Alert: `ClickHouseDown` (scrape `up` below 1, or no series, for 10m; warning).

**Backup** (added 2026-10-10, software-currency groundwork): CronJob `clickhouse-backup`, daily 01:10 UTC, on the server's own image. It dumps every user table as schema (`SHOW CREATE TABLE`) plus rows in Native format (zstd, `.native.zst`, since 2026-11-20) to `/srv/nfs/clickhouse-backup/<yyyymmdd-hhmm>/` (PVC `rybbit-clickhouse-backup-host`), restores the dump into `clickhouse-local` and checks row counts before writing. `session_replay_events` is dumped by UTC day into the shared store `/srv/nfs/clickhouse-backup/chunks/` and a day already stored is reused, so nightly time and new bytes track the days that changed rather than the 90-day replay window (infra#215); each run's `chunks.tsv` lists the chunks it is made of, then pushes `backup_last_success_timestamp{job="clickhouse-backup"}`. 14-day retention. It connects over the native protocol on port 9000, which the `clickhouse` Service exposes for this. Alerts: `ClickHouseBackupStale` (36h), `ClickHouseBackupNeverRun`. Restore: `docs/runbooks/restore-clickhouse.md`.

### ClickHouse (claude-sessions)

Single-replica Deployment `clickhouse` in the `claude-sessions` namespace (`clickhouse/clickhouse-server:26.11.22.26`, same pin as rybbit, `Recreate`), the store of every Claude Code session on the devvm and, since 2026-11-11, the rest of each user's `~/.claude` and `~/.codex` for `homelab claude-sessions restore` (ADR-0039). Data on PVC `claude-sessions-data-encrypted` (`proxmox-lvm-encrypted-sas`, 20Gi, autoresizes to 200Gi). Config, users, initdb schema and the backup script are in `stacks/claude-sessions/files/`. Users: `default` (admin), `ingest` (INSERT only), `reader` (SELECT with limits), and others listed in the session store doc. Since 2026-12-23 it also holds the `langfuse` database of the Session viewer (Langfuse, ADR-0057, `docs/architecture/session-viewer.md`) under its own user `langfuse`, which reaches only that database, and the pod's memory went to a 2Gi request and 6Gi limit with `max_server_memory_usage` 5.2 GB. Exposed to the LAN as `claude-sessions-db.viktorbarzin.me` (internal DNS, IP allowlist). Backup: CronJob `clickhouse-backup`, started by the nightly chain at about 00:01 UTC, a `clickhouse-backup` snapshot of `claude`, `langfuse` and `netsec` to `/srv/nfs/claude-sessions-backup/snap-*` (one tar per part, unchanged parts hard-linked to the night before, each snapshot kept 35 days; ADR-0063 amendment of 2026-12-27), pushing `backup_last_success_timestamp{job="claude-sessions-backup"}`. Alerts: `ClaudeSessionsDBDown`, `ClaudeSessionsIngestStale`, `ClaudeSessionsUserWaitingForRestore`, `ClaudeSessionsMCPSecretsUncaptured`, `ClaudeSessionsMCPSecretsUnfilled`, `ClaudeSessionsBackupStale`, `ClaudeSessionsBackupNeverRun`. Details: `docs/architecture/claude-session-store.md`; restore: `docs/runbooks/restore-claude-sessions.md`.

### Dolt (beads-server)

Single-replica Deployment `dolt` in the `beads-server` namespace (`dolthub/dolt-sql-server:2.4.2`, `Recreate` strategy), MySQL-protocol on port 3306, data on the `dolt-data` proxmox-lvm PVC. Databases: `code` (beads issues, used by `bd` and BeadBoard; bd schema v66 since 2026-10-20, see `docs/runbooks/beads-bd-upgrade.md`) and `beads` (`presence_claims` for the presence CLI). Root has no password; access is in-cluster only.

**Backup** (added 2026-10-10, software-currency groundwork): CronJob `dolt-backup`, weekly: the nightly chain runs it on Sunday nights (since 2026-12-28; daily before). An init container on `mysql:8.4.8` runs mysqldump per database (`dolt dump` has no remote mode in 2.4.2, and Dolt rejects `--single-transaction`), with view definitions appended from `dolt_schemas`. The main container, on the server's Dolt image, restores the dump into a scratch Dolt directory, checks every table and view, then writes `<db>.sql.gz` files to `/srv/nfs/dolt-backup/<yyyymmdd-hhmm>/` (PVC `beads-dolt-backup-host`) and pushes `backup_last_success_timestamp{job="dolt-backup"}`. 28-day retention (4 dumps). The dump holds current rows, including uncommitted working-set changes, but not Dolt commit history. Alerts: `DoltBackupStale` (36h), `DoltBackupNeverRun`. Restore: `docs/runbooks/restore-dolt.md`.

**History backup** (added 2026-10-19): CronJob `dolt-history-backup`, every night in the nightly chain. It keeps commit history, branches, tags and working sets, and the live server does almost no work for it. An init container on `mysql:8.4.11` records each database's commit and branch counts. The main container, on the server's Dolt image, runs on the server's node (pod affinity, since `dolt-data` is RWO), mounts `dolt-data` read-only and copies each database into a memory-backed scratch directory in crash-consistent order: noms manifest, then table files, then the append-only chunk journal. `dolt fsck` must pass on the copy and its counts must be at least what the probe saw, or it copies again (3 tries). It then runs `dolt backup sync-url` from the copy, writes the store as `<db>.tar` (plus `doltcfg.tar` with users and grants) to `/srv/nfs/dolt-backup/history/<yyyymmdd-hhmm>/`, restores the NFS copy with `dolt backup restore`, checks the counts match, and pushes `backup_last_success_timestamp{job="dolt-history-backup"}`. It keeps the newest 14 runs by count and only touches `history/`. Both CronJobs end in `-backup`, so the Renovate rails run both before applying a Dolt bump. A first version that called `CALL dolt_backup('sync-url')` on the live server stalled it for 17 minutes on 2026-10-19 (the server was then pinned at its 512Mi limit), which is why the sync runs on a copy. The same day the `dolt` container went from 512Mi to 1536Mi (request and limit): at 512Mi its page cache was constantly evicted and re-read (224 MB/s of disk reads on k8s-node3, ~14s MySQL handshakes).

### SQLite (Per-App)

**Apps using SQLite**:
- headscale
- vaultwarden
- plotting-book
- holiday-planner
- priority-pass

**Critical**: SQLite on NFS is unreliable
- NFS lacks proper `fsync()` support
- Causes database corruption under load
- **Solution**: Use Proxmox-LVM volumes for SQLite apps

### Vault Database Engine

**Rotation Schedule**: 7 days (604800s)

**PostgreSQL Rotation**:
- health (apple-health-data)
- linkwarden
- woodpecker
- claude_memory
- tripit (Vault static role `pg-tripit`)
- langfuse (Vault static role `pg-langfuse`, Tuesday 10:07)
- speedtest (Vault static role `pg-speedtest`, Tuesday 10:16)
- roundcubemail (Vault static role `pg-roundcubemail`, Tuesday 10:22)
- shlink (Vault static role `pg-shlink`, Tuesday 10:24)
- grafana (Vault static role `pg-grafana`, Tuesday 10:02)
- nextcloud (Vault static role `pg-nextcloud`, Tuesday 10:14; `NC_dbpassword` env, Reloader restarts the pod)

**MySQL Rotation**:
- uptimekuma
- phpipam, plus the read-only `mysql-phpipam-read`
- verify-probe

**Excluded from Rotation**:
- authentik (uses PgBouncer, incompatible)
- crowdsec (Helm-baked credentials)
- Root users (manual management)

**How Rotation Works**:
1. Vault rotates the MySQL user's password (static role, 7-day period)
2. ExternalSecrets Operator syncs new password to K8s Secret (15-min refresh)
3. Apps read from K8s Secret via `secret_key_ref` env vars

## Configuration

### Terraform Shared Variables

Always use shared variables, never hardcode endpoints:

```hcl
variable "postgresql_host" {
  default = "pg-cluster-rw.dbaas.svc.cluster.local"  # config.tfvars
}

variable "mysql_host" {
  default = "mysql.dbaas.svc.cluster.local"
}

variable "redis_host" {
  default = "redis-master.redis.svc.cluster.local"
}
```

### Vault Paths

**PostgreSQL Dynamic Credentials**:
```
database/creds/postgres-<app>-role
```

**MySQL Dynamic Credentials**:
```
database/creds/mysql-<app>-role
```

**Static Credentials** (non-rotated):
```
secret/data/mysql/root
secret/data/postgres/root
```

### Version Pinning

Database images carry exact pins in Terraform. Renovate bumps them through the CI rails, which take a backup before the apply and run the stack's verify after it (`docs/architecture/automated-upgrades.md`):
- MySQL: pinned version in Terraform; 8.x patch and minor releases land, 9.x and 26.x majors are held
- PostgreSQL: pinned CNPG operator version (held) and image; Postgres majors are held
- Redis: pinned image tag

**Rationale**: Database upgrades require careful planning and testing

### Example Terraform Stack (PostgreSQL)

```hcl
resource "vault_database_secret_backend_role" "app" {
  backend             = "database"
  name                = "postgres-myapp-role"
  db_name             = "postgres"
  creation_statements = [
    "CREATE USER \"{{name}}\" WITH PASSWORD '{{password}}' VALID UNTIL '{{expiration}}';",
    "GRANT ALL PRIVILEGES ON DATABASE myapp TO \"{{name}}\";"
  ]
  default_ttl         = 604800  # 7 days
  max_ttl             = 604800
}

resource "kubernetes_secret" "db_creds" {
  metadata {
    name      = "myapp-db"
    namespace = "default"
  }

  data = {
    host     = var.postgresql_host
    database = "myapp"
    # App fetches username/password from Vault at runtime
  }
}
```

## Decisions & Rationale

### Why CNPG Instead of Postgres Operator?

**Alternatives considered**:
1. **Zalando Postgres Operator**: Mature but complex
2. **Bitnami PostgreSQL Helm**: Simple but manual failover
3. **CNPG (chosen)**: Kubernetes-native, auto-failover, active development

**Benefits**:
- Native Kubernetes CRDs
- Automatic failover and recovery
- Active community and updates
- Better resource efficiency than Zalando

### Why no pooler for app databases?

Earlier versions of this page described a shared 3-replica PgBouncer in `dbaas`. As of 2026-10-16 none runs there, and `postgresql_host` points at the primary. Direct connections keep session features such as `LISTEN/NOTIFY` and prepared statements working. The trade-off is that every app's pool counts against `max_connections` (350).

### Why a single MySQL instance?

The cluster ran MySQL InnoDB Cluster until 2026-04-16, when MySQL moved to the single `mysql-standalone` StatefulSet (and on 2026-10-15 to `mysql-v26`, MySQL 26.x). Recovery relies on the nightly per-database dumps of `mysql-backup` and `docs/runbooks/restore-mysql.md`. The original comparison is kept below for history.

**Alternatives considered at the time** (InnoDB Cluster era):
1. **Single MySQL instance**: No HA
2. **Galera Cluster**: Complex, split-brain issues
3. **InnoDB Cluster (chosen then)**: Built-in multi-master, auto-recovery

**Benefits**:
- Native MySQL HA solution
- Automatic split-brain resolution
- Simpler than Galera

### Why Block Storage for Databases?

- NFS lacks proper `fsync()` support (causes SQLite corruption)
- Proxmox-LVM provides block-level storage with proper write guarantees
- Lower latency than NFS for database workloads

### Why 7-Day Credential Rotation?

- Balance between security (shorter is better) and operational overhead
- 7 days allows ample time to debug issues before next rotation
- Reduces rotation-related disruptions while maintaining security hygiene

### Why Shared Redis (Not Per-App)?

- Most apps use Redis for ephemeral data (caching, sessions)
- Over-provisioning Redis wastes memory
- Shared instance sufficient for current load
- Can migrate to per-app if needed

## Troubleshooting

### PostgreSQL: "Too many connections"

**Cause**: the sum of app connection pools has reached `max_connections` (400). There is no pooler in front of app databases. Sessions of pods that died count too until TCP keepalives drop them, about 2 min after their last traffic.

**Fix**: find which roles hold the connections, then lower that app's pool size in its stack.
```bash
PRIMARY=$(kubectl get cluster -n dbaas pg-cluster-v18 -o jsonpath='{.status.currentPrimary}')
kubectl exec -n dbaas "$PRIMARY" -- psql -c "SELECT usename, count(*) FROM pg_stat_activity GROUP BY 1 ORDER BY 2 DESC"
```

### PostgreSQL: Primary Failover Not Working

**Cause**: CNPG controller not running or network partition

**Fix**:
```bash
# Check CNPG operator
kubectl get pods -n cnpg-system

# Check cluster status
kubectl get cluster -n dbaas

# Manually trigger failover (last resort)
kubectl cnpg promote pg-cluster-2 -n dbaas
```

### PostgreSQL: CNPG Operator Restarting With "leader election lost"

**Cause**: the operator holds a leader-election Lease and exits when it cannot renew it in time. With the upstream defaults (lease 15s, renew deadline 10s, so a 5s request timeout) a slow etcd write was enough: operator 1.30.1 restarted 67 times in its first 2d13h (2026-10-12 to 10-15), each one logging `Failed to renew lease ... context deadline exceeded`.

**Fix in place**: `stacks/cnpg` passes `--leader-lease-duration=60` and `--leader-renew-deadline=45` through the chart's `additionalArgs` (2026-10-15), matching the control-plane tuning in `stacks/rbac/modules/rbac/leader-election-tuning.tf`. The retry period is not configurable in 1.30 and stays at 2s. Running Postgres instances keep serving while the operator restarts; failover and reconciliation wait until it is back.

Since 2026-12-27 the operator runs 2 replicas, one per node (`topologySpreadConstraints` on `kubernetes.io/hostname`, `DoNotSchedule`). One holds the Lease `db9c8771.cnpg.io` and reconciles; both serve the admission webhooks, so a Cluster create or update still passes while one node reboots. A dead leader's Lease expires after up to 60 s before the standby takes over. The leader renews the Lease every 2 s, about 0.49 etcd writes/s, and the controller has no flag for that interval (1.30.x, 1.31.0, main). Viktor keeps the 2 replicas anyway (2026-12-29): failover must never wait for a single operator pod to move.

```bash
kubectl -n cnpg-system get deploy cnpg-cloudnative-pg -o jsonpath='{.spec.template.spec.containers[0].args}'
kubectl -n cnpg-system get lease db9c8771.cnpg.io -o jsonpath='{.spec.holderIdentity}'
homelab metrics query 'sum(increase(kube_pod_container_status_restarts_total{namespace="cnpg-system"}[24h]))'
```

### PostgreSQL: Primary Shut Down by the Isolation Check While the Apiserver Is Slow

**Cause**: in CNPG 1.30.1 the instance liveness probe runs the primary isolation check. The primary asks the apiserver for its Cluster; if that request fails and it also cannot reach another instance, the probe fails, and after `failureThreshold` failures the kubelet kills Postgres. With the defaults (1000 ms request timeout, 30 s liveness timeout) a slow-etcd window on the shared pve HDD was enough. On 2026-10-19 at 05:41 the k8s-node5 reboot took replica `pg-cluster-v18-2` away, the primary's apiserver GET failed three times at 10 s intervals ("Instance connectivity error - liveness probe failing ... context deadline exceeded"), and it shut down. Failover to `pg-cluster-v18-3` completed at 05:45:07, about 3.5 minutes without a primary. The same `10.96.0.1:443 ... context deadline exceeded` lines appear from every instance on every node during slow-etcd windows; they are apiserver latency, not a per-node network fault.

**Fix in place** (2026-10-19, Viktor's choice over moving etcd off the HDD; see `storage.md`, "Why etcd Stays on the Shared HDD"): the `pg-cluster-v18` spec in `stacks/dbaas/modules/dbaas/main.tf` sets `livenessProbeTimeout: 60` (failureThreshold 6), `probes.liveness.timeoutSeconds: 10`, and `isolationCheck.requestTimeout: 3000` / `connectionTimeout: 1000`. A primary now self-fences after about 60 s of isolation instead of about 30 s, which is also how long a genuinely isolated primary can keep accepting writes. Changing these fields rolls the instances; since 2026-12-26 (`primaryUpdateMethod: switchover`) the primary moves to the restarted replica instead of restarting in place.

```bash
kubectl -n dbaas get pod -l cnpg.io/cluster=pg-cluster-v18,cnpg.io/instanceRole=primary \
  -o jsonpath='{.items[0].spec.containers[?(@.name=="postgres")].livenessProbe}'
kubectl -n dbaas get cluster pg-cluster-v18 -o jsonpath='{.spec.probes}'
```

### MySQL: Pod Stuck on Excluded Node

**Cause**: Anti-affinity rule not applied (should exclude k8s-node1)

**Fix**:
```bash
# Check pod affinity rules
kubectl get pod <mysql-pod> -n dbaas -o yaml | grep -A 10 affinity

# Delete pod to reschedule
kubectl delete pod <mysql-pod> -n dbaas
```

### MySQL: Pod Scheduled on GPU Node

**Cause**: Anti-affinity rule not preventing scheduling on k8s-node1

**Fix**:
```bash
# Check pod affinity rules
kubectl get pod <mysql-pod> -n dbaas -o yaml | grep -A 10 affinity

# Delete pod to reschedule away from node1
kubectl delete pod <mysql-pod> -n dbaas
```

### SQLite: Database Corruption

**Cause**: SQLite on NFS volume

**Fix**:
```bash
# Check volume type
kubectl get pv | grep <app>

# If NFS, migrate to proxmox-lvm:
# 1. Create proxmox-lvm PVC
# 2. Backup SQLite database
# 3. Restore to proxmox-lvm volume
# 4. Update app to use new volume
```

### Vault Rotation: "User already exists"

**Cause**: Previous rotation failed to clean up

**Fix**:
```bash
# Connect to database
kubectl exec -it <mysql-pod> -n dbaas -- mysql -u root -p

# List users
SELECT user, host FROM mysql.user WHERE user LIKE 'v-root-%';

# Drop stale users
DROP USER 'v-root-postgres-<hash>'@'%';

# Retry rotation
vault read database/rotate-root/postgres
```

### Redis: Out of Memory

**Cause**: the instance is full of keys without a TTL. `maxmemory-policy volatile-lru` evicts only keys with a TTL, so writes then fail like `noeviction` (alert `RedisMemoryPressure` fires first at 80%).

**Fix**: find the db that grew, then raise `maxmemory` and the pod's memory limit together in `stacks/redis/modules/redis/main.tf` and apply `redis`. Never switch to `allkeys-lru`: it evicts queue jobs.
```bash
kubectl -n redis exec redis-v2-0 -c redis -- redis-cli INFO keyspace
```

### App Can't Connect: "Connection refused"

**Cause**: Service endpoint not reachable, or the app points at a host that no longer exists

**Fix**:
```bash
# Check service endpoints
kubectl get endpoints postgresql -n dbaas
kubectl get endpoints pg-cluster-v18-rw -n dbaas
```
The app's DB host should be `pg-cluster-rw.dbaas.svc.cluster.local` (or `postgresql.dbaas.svc.cluster.local`), set through its stack's `postgresql_host`.

## Related

- [CI/CD Pipeline](./ci-cd.md) — Database credentials in CI/CD
- [Multi-Tenancy](./multi-tenancy.md) — Per-user database provisioning
- Runbook: `../runbooks/database-failover.md` — Manual failover procedures
- Runbook: `../runbooks/vault-rotation-troubleshooting.md` — Debug credential rotation
- Vault documentation: Database secrets engine
- CNPG documentation: Cluster configuration
