# Pooler re-evaluation: fix the apps, separate Authentik

Read-only, 2026-12-27 22:10-22:35 UTC. Primary `pg-cluster-v18-1` (postmaster since the 15:21 switchover). SELECTs on the primary, `git grep` in infra (origin/master c2cd18503) and the app repos, reads inside app pods, CNPG 1.30.2 source, PgBouncer, Prisma, Forgejo, Authentik and PostgreSQL 18 docs. Nothing changed. Raw files: `/tmp/node-iops/reeval/`.

## Answer in five lines

- 278 client backends at 22:31; 92 of them are non-LISTEN and idle over 300 s. App config and the app-kit release that already exists remove about 70-75 of them; Authentik's own PgBouncer in transaction mode removes another 21-29.
- Together that is about 85-100 backends (278 to about 180-190) and **0.4-0.5 GiB** of the primary's 1.1 GiB of backend memory. The shared pooler estimate was 0.7-1.0 GiB (`pooler-facts.md`).
- Half of the app fix is already built: `@viktorbarzin/pg` 1.3.0 closes idle pool connections after 30 s. Seven apps run it (2 backends per pod). Cloud's console, wealth, datenight, infra_map, tasks, wifi, alexa_assistant and reels still run 1.0.0 or 1.2.0 (5 per pod, idle for hours).
- Cannot be fixed by config: CrowdSec (no idle setting, 12 backends), the 27 LISTEN sessions (one per pod by design), claude_memory (keeps idle connections on purpose). Busy apps (wrongmove, reels worker, glitchtip, grafana, aiostreams) have nothing idle to remove.
- Authentik is best separated in the pooler it already has: switch it to transaction mode with a session-mode `direct` entry. The only thing that also keeps other apps from taking Authentik's Postgres slots is `reserved_connections` plus `GRANT pg_use_reserved_connections TO authentik`. No pooler option isolates Authentik from a primary failover; the 08-16 and 12-27 Authentik outages were both failovers.

## A. Fix the apps

### What is idle now

`pg_stat_activity` at 22:12 and 22:31 (`act-2212.txt`, `conns-2212.txt`, `idle-2231.txt`), client IPs mapped to running pods (`podips-running.txt`). "Idle" is non-LISTEN and idle over 300 s.

| Database | Backends | Idle > 300 s | Pattern |
|---|---:|---:|---|
| authentik | 52-54 | 11 (+7 LISTEN) | 3 PgBouncer pods, session mode. By last query: 7 LISTEN, 8 channel layer, 2 dramatiq tasks and locks, 4 cache reads idle 2-7 h (pinned client sessions), 14-15 back in the pool after `DISCARD ALL`, the rest attached to clients and used in the last minute |
| langfuse | 34 | 29-33 | web 17, worker 17. Prisma 6.19.3, no `connection_limit`, 8 CPUs, so the default pool is 8 x 2 + 1 = 17. Connections idle 3.7-5.7 h: Prisma's documented 300 s idle close does not happen here (cause not found) |
| cloud | 14 | 6-8 | 2 console pods x 5 (LISTEN + 4 pool idle 1,000-6,000 s), reconciler 4 busy. `@viktorbarzin/pg` 1.0.0 |
| tv | 14 | 5 | already on a 30 s idle timeout; each of 7 pods keeps `POOL_MIN = 1` |
| crowdsec | 12 | 3 | 3 LAPI x 4. Only `max_open_conns: 10` is set |
| wealth | 11 | 5 | web 5 (pg 1.2.0), fire 2, sweep 2 (one idle 4.5 h each), worker 2 busy |
| forgejo | 10 | 6-8 | 1 pod, `MAX_IDLE_CONNS=10`, `CONN_MAX_LIFETIME=3600s`, no idle time |
| reels | 10 | 3 | web 5 (pre-1.3.0 pattern, idle 6.8 h; no local clone), worker 5 busy |
| datenight, infra_map, tasks | 5 each | 3 each | pg 1.2.0, LISTEN + 4 pool idle 4-7 h |
| wifi, alexa_assistant | 5 each | 0 | pg 1.2.0 / 1.0.0, pool busy within 70 s |
| trading | 4 | 1-3 | SQLAlchemy default `QueuePool` (5 kept, no idle close) |
| claude_memory | 3 | 1-2 | asyncpg `min_size=2`, `max_inactive_connection_lifetime=0` on purpose |
| basket, jobs, bite_to_watch, ha_fleet, tatkovagradina, Cloud Projects | 2 per pod | 0 | already on pg 1.3.0: LISTEN + 1 pool kept warm by the 30 s realtime ping |

### Fix per app

Memory per closed backend: idle non-LISTEN backends that also existed at 19:06 averaged 2.3 MiB private (57 backends, Pss minus 2.1 MiB shared, the `pg-memory.md` method, joined on pid); app-kit ones 1.3-2.0, langfuse 2.3, Authentik 9.4, Forgejo 6.5 (all of its backends). Page tables add up to 0.7 MiB each.

| App | Fix | Backends removed | Memory | Where |
|---|---|---:|---:|---|
| langfuse | `DATABASE_ARGS=connection_limit=3` (the image's entrypoint appends it to the URL it builds). Optionally `&max_idle_connection_lifetime=60`, unproven here since the 300 s default is not observed | 28 (34 to 6) | 65-85 MiB | `langfuse.additionalEnv` in `stacks/langfuse/values.yaml` |
| app-kit apps on 1.0.0/1.2.0 | bump `@viktorbarzin/pg` to 1.3.0 and redeploy; no config knob exists before 1.3.0 | cloud 6, wealth 5, datenight/infra_map/tasks/reels 12, wifi and alexa 0-6: 23-29 | 40-65 MiB | each app repo; Cloud's console in viktor/cloud |
| forgejo | `FORGEJO__database__MAX_IDLE_CONNS=2`, `FORGEJO__database__CONN_MAX_IDLETIME=60s` (Forgejo 17.0.3 has `SetConnMaxIdleTime`) | 6-8 | 30-50 MiB | `stacks/forgejo/main.tf` |
| authentik, session mode kept | `server_idle_timeout = 60` (default 600) | 5-6 (the pool's 60-600 s idle servers; pinned client sessions are not touched) | 50-60 MiB | `pgbouncer.ini` |
| authentik, transaction mode | see B1 | 21-29 | 0.19-0.27 GiB | `pgbouncer.ini`, `values.yaml` |
| tv | `POOL_MIN` 1 to 0 | 5 | about 10 MiB | tv repo, `server/packages/data/src/pg.ts` (code) |
| trading | `pool_size=1` on `create_async_engine` (overflow connections close on return) | 2-3 | about 10 MiB | trading-bot `shared/db.py` (code) |
| crowdsec | none: CrowdSec sets only `SetMaxOpenConns`, Go keeps 2 idle per `sql.DB` | 0 | 0 | cannot by config |
| claude_memory | none: the repo measured 0.8-2 s first plans on a fresh backend | 0 | 0 | keep |

Totals, page tables included: with Authentik left in session mode, about 70-79 backends and 0.2-0.3 GiB. With Authentik in transaction mode, about 85-100 backends and **0.4-0.5 GiB**. The Authentik share assumes the backends it closes cost its 19:06 average of 9.4 MiB; if they are the lighter ones it is nearer 0.1-0.15 GiB.

### Cost

- A new backend is a fork plus SCRAM-SHA-256 at 4,096 iterations. The PBKDF2 work is on the client (about 1-3 ms of CPU); the server computes two HMACs. 142 of 276 sessions use TLS, which adds a handshake. tv's code comment puts an in-cluster reconnect at a few ms.
- Churn today: 84 new sessions in 50 s (woodpecker 20, nextcloud 16, terraform_state 7). The fixes add a few per minute per app.
- A fresh backend starts with empty catalog caches. That costs claude_memory up to 2 s, which is why it stays as it is; the app-kit schemas are small.
- The Tuesday rotation gap that idle timeouts widen was accepted on 12-26 (#22597, #22301).

## B. Separate Authentik

Facts used by every option:

- Authentik 2026.11.1 has the `direct` alias (`/authentik/root/settings.py`, `lib/config.py` in the pod): `AUTHENTIK_POSTGRESQL__DIRECT__HOST` (and `__NAME`, `__PORT`) takes the channel layer's pool and LISTEN, dramatiq's LISTEN and lock connections, and the migration lock. `AUTHENTIK_POSTGRESQL__DISABLE_SERVER_SIDE_CURSORS=true` is the rest. Its psycopg pool is forced off in this version (`lib/config.py`, issue 14320), so it needs PgBouncer in some mode.
- Measured direct load: 7 LISTEN + 8 channel-layer + 2-4 dramatiq connections, so about 17-19 stay persistent. The transaction pool needs about 2-4 per PgBouncer pod for 22 statements/s. Result about 23-31 backends, against 52 now. `pooler-facts.md` assumed about 12; the channel-layer pool is why I get more.
- Authentik's password is static in Vault `secret/platform` (`authentik_postgres_password`), not a Tuesday static role. Its role has no CONNECTION LIMIT.
- PgBouncer in use: 1.26.1 (`edoburu/pgbouncer:v1.26.1-p0`, and CNPG 1.30.2's default `ghcr.io/cloudnative-pg/pgbouncer:1.26.1`). 1.26.2 (2026-12-15) is a security release for ten CVEs.
- PgBouncer per-database `pool_mode` since 1.6, per-user `pool_size` since 1.23, `max_db_client_connections` and `max_user_client_connections` since 1.24.0 (2025-01-10); `pool_size`, `reserve_pool_size`, `max_db_connections` are per-database keys (pgbouncer.org changelog and config).
- CNPG 1.30.2 Pooler (`internal/webhook/v1/pooler_webhook.go` at v1.30.2, CRD fields): only the `*` database, one `poolMode` per Pooler, 77 allowed parameters including `default_pool_size`, `min_pool_size`, `max_db_connections`, `max_user_connections`, `server_idle_timeout`, `server_lifetime`, `max_prepared_statements`, `track_extra_parameters`; **not** `max_db_client_connections` or `max_user_client_connections`; nothing per database or user. Fields: `pg_hba`, `authQuery`, `image`, `template`, `serviceTemplate`, `monitoring`. The Pooler must live in `dbaas`.
- `reserved_connections` (PG 16+) keeps N slots for members of `pg_use_reserved_connections`. It is postmaster context and is not on CNPG 1.30.2's fixed or blocked list (`pkg/postgres/configuration.go`). Live: 0.

| Option | Isolation | Upkeep | Rotation | Memory |
|---|---|---|---|---|
| 1. Authentik's PgBouncer to transaction mode; the direct alias straight to `postgresql.dbaas` or to a second `[databases]` entry with `pool_mode=session`; `max_prepared_statements` stays at its 1.24+ default of 200 for psycopg's prepared statements; `server_idle_timeout` 60 | Strong at the pooler: own pods, process and pool, nobody else connects. Shares Postgres slots and the primary | None new: 2-3 env vars and the ini, all in TF; bump to 1.26.2 | Unchanged: static password, the #19622 manual recipe | 0.19-0.27 GiB (52 to 23-31) |
| 2. Dedicated CNPG Pooler for Authentik, `pg_hba` limited to `authentik`, direct alias to `postgresql.dbaas` | Same as 1 once `pg_hba` restricts it (otherwise `*` takes any database) | Replaces the hand-built Deployment, ConfigMap and Secret; moves Authentik's DB path into `dbaas`, with pods that the operator rolls on CNPG upgrades | Better: `auth_query` over the operator's TLS client certificate, so a password change needs only Authentik's env | Same as 1 |
| 3. One self-managed PgBouncer for every app, per-database `pool_size`, `max_db_connections`, `max_db_client_connections`, per-user caps | Medium: caps stop one app from taking every server or client slot, but one process, CPU, config and failure domain carries sign-in | High: 75 databases or `*` plus overrides, `auth_query` function, exporter, TLS, PDB, and the 47-stack move with direct paths (`pooler-facts.md` section 3) | Needs `auth_query`; an `auth_file` cannot follow Tuesday rotations | Up to 0.7-1.0 GiB if every app moves; Authentik's share as in 1 |
| 4. Shared CNPG Pooler (what the spec allows) | Weak: one `max_db_connections` for every database, global `max_client_conn`; Authentik cannot get a bigger or protected share. Strong only as one Pooler per tier, which is option 2 plus a second Pooler | CNPG-managed, plus the same direct-path work as 3 | `auth_query`; challengers asked for client `maxLifetime` under 600 s | 0.7-1.0 GiB with all apps |
| Add to any: `reserved_connections = 20`, `GRANT pg_use_reserved_connections TO authentik` | The only Postgres-level guard: other roles cannot take Authentik's last 20 slots | One parameter and one grant in `stacks/dbaas`; a rolling restart with a switchover, which briefly breaks Authentik (#22993) | none | 0 |

## C. Recommendation

Raise Langfuse's and Forgejo's idle settings, finish the `@viktorbarzin/pg` 1.3.0 rollout in the eight apps still on 1.0.0 or 1.2.0, switch Authentik's own PgBouncer (bumped to 1.26.2) to transaction mode with a session-mode `direct` entry, and add `reserved_connections` for Authentik at the next planned restart; no shared pooler. That frees about 85-100 backends and 0.4-0.5 GiB, against 0.7-1.0 GiB for the shared pooler. It costs three stack edits, eight app releases, and a few ms per reconnect.

## Files

- `/tmp/node-iops/reeval/act-2212.txt`, `conns-2212.txt`, `pids-2222.txt`, `idle-2231.txt`: activity snapshots.
- `/tmp/node-iops/reeval/podips-running.txt`: pod IP map. `sess-a.txt`, `sess-b.txt`: session counts 50 s apart.
- `/tmp/node-iops/reeval/pooler_webhook_v1.30.2.go`, `cnpg-configuration-1.30.2.go`: CNPG 1.30.2 source.
