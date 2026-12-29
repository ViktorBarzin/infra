# One pooler in front of pg-cluster-v18: facts

Read-only fact-finding, 2026-12-27 20:30-21:10 UTC. Primary `pg-cluster-v18-1`. SELECTs on the primary, Prometheus, `git grep` in infra and the app repos, CNPG 1.30.2 and PgBouncer docs. Nothing changed. Raw files: `/tmp/node-iops/pooler/`.

## Answer in six lines

- Postgres holds 254-281 client backends today (328 peak in 7 days, 400 max_connections). They are almost all idle: 48 database/user pairs, 27 of them hold a `LISTEN` session.
- Real concurrency is small. A 10-minute sample every 0.25 s: mean 0.48 busy backends, p99 3, max 6. Prometheus (one sample per 2 min): 7-day p50 3, p99 8, max 15-16; 30-day max 33 (12-03).
- Most traffic is safe in **transaction mode** once `max_prepared_statements` is on (PgBouncer default 200). What breaks is a known, short list: `LISTEN` sessions, session advisory locks around migrations, and five app-specific session tricks.
- The pooled traffic would need about 50-100 server connections, the sessions that must stay direct about 30-40: 85-140 in all, against 261-281 today.
- That frees about 0.7-1.0 GiB of the primary's 1.1 GiB of backend memory, plus about 0.1 GiB of page tables. Authentik alone is about 0.35 GiB of it.
- The 12-26 plan's gate for a pooler, fewer than 60 free slots at the 7-day peak, is not met: 397 usable minus 328 leaves 69. A pooler now is a memory decision, not a slots decision.

## 1. Connections now, by database

Snapshot 20:38 UTC (`act1.txt`, `clients-mapped.txt`) and the 7-day peak per database from `cnpg_backends_total` (`peak-total-by-db.txt`). All connections idle except the sampler and a `pg_dump` of wrongmove.

| Database | Now | 7-day peak | Client pods | LISTEN now | Idle for (median / max) |
|---|---:|---:|---|---:|---|
| authentik | 52 | 62 | 3 `pgbouncer` pods (session mode, pool 20 + 5 per pod) | 6 | 71 s / 5.3 h |
| langfuse | 34 | 37 | web 17, worker 17 | 0 | 2.2 h / 4.1 h |
| wrongmove | 15-18 | 28 | 3 web, 1 worker, 1 prepared-builder | 3 | 12 s / 5.3 h |
| tv | 14 | 33 | control, relay x2, gateway, recorder, transcoder | 0 | 44 s / 1.8 h |
| cloud | 14 | 22 | 2 web, reconciler | 2 | 6 min |
| crowdsec | 12 | 20 | 3 LAPI x 4 | 0 | 22 s / 4.7 h |
| wealth | 11 | 14 | web 5, worker, fire, sweep 2 each | 1 | 2.6 h |
| aiostreams | 10 | 10 | 1 pod | 0 | 22 s |
| forgejo | 10 | 11 | 1 pod | 0 | 55 s |
| reels | 10 | 15 | web 5, worker 5 | 1 | |
| alexa_assistant, datenight, infra_map, tasks, wifi | 5 each | 5-9 | 1 web pod each | 1 each | |
| tatkovagradina | 4 | 10 | web, worker | 2 | |
| trading | 4 | 7 | workers | 0 | 3.7 min |
| basket, jobs, ha_fleet | 3 each | 7-10 | web + worker | 1 each | |
| grafana, ntfy, glitchtip, technitium, claude_memory, dawarich | 2-4 each | 5-11 | | 0 | |
| p_fleet_boot, p_p67, p_salsa (Cloud) | 2 each | 2-3 | 1 app pod each | 1 each | |
| 15 more with 1-2 each | | | | 3 | |
| 26 databases | 0 | 0-9 | affine, n8n, nextcloud, freshrss, shlink, tandoor, roundcube, payslip_ingest, job_hunter, recruiter_responder, wealthfolio_sync and others | | |

Through `postgresql-lb` (10.0.20.200, seen as node IPs): terraform_state 1, inbox 2 (agent-api on the devvm), ha_london 2 (London Pi).

Session state seen live:

- `LISTEN`: 27 sessions (authentik 6, wrongmove 3, cloud 2, tatkovagradina 2, 14 app-kit apps 1 each).
- Advisory locks held: only terraform_state (2, session-level). Last statements show authentik `pg_advisory_unlock(...)` and dawarich `pg_advisory_unlock(3043703665)` (Rails migration lock).
- No long app transactions; one `idle in transaction` (ha_london, 0 s).
- Role connection limits that would cap pooled server connections: wrongmove 40, nextcloud 32, forgejo 30, ha_london 20, shlink 12, basket/jobs 10, Cloud roles 5-10.

## 2. What breaks in transaction mode, per app

PgBouncer transaction mode never supports: `LISTEN`, session `SET`, `WITH HOLD` cursors, SQL `PREPARE`, temp tables that outlive a transaction, session advisory locks. It supports protocol-level named prepared statements when `max_prepared_statements` is non-zero (default 200), `NOTIFY`, `ON COMMIT DROP` temp tables, and on PG 18 it tracks `search_path` and `application_name`. Known cost: after a migration changes a table, a statement other clients share can fail with `cached plan must not change result type` until `RECONNECT` on the PgBouncer console. Bun re-prepares and retries outside a transaction.

| App (db) | Driver | Verdict | Blocker or setting |
|---|---|---|---|
| 14 app-kit apps (alexa_assistant, basket, bite_to_watch, cloud, datenight, ha_fleet, infra_map, jobs, reels web, tatkovagradina, wealth, wifi, Cloud projects; tasks on postgres.js) | Drizzle on Bun SQL, `@viktorbarzin/pg`, `@viktorbarzin/realtime` | **split** | Pool queries are safe with `max_prepared_statements` (Bun names its statements by default). The realtime `LISTEN` connection and the `migrate` init container's session `pg_advisory_lock` need a direct or session endpoint. Both use the same `DATABASE_URL` today. |
| wrongmove | Bun SQL, pg-boss 12.40 over `fromBunSql` | **needs code changes** (or session) | `migrateJobs` takes a session `pg_advisory_lock` on a reserved connection; `request-abort.server.ts` and `cancel-on-abort.server.ts` tag the session with `set_config('application_name', tag, false)` and cancel by `pg_backend_pid()`, which under a pooler can cancel another client's query; migrate sets `lock_timeout` for the session. Temp tables are `ON COMMIT DROP` (safe); all other locks are `pg_advisory_xact_lock` (safe). |
| wealth | Bun SQL, pg-boss 12.39 | **needs a change** | `boss.server.ts` session `pg_advisory_lock(hashtext('wealth:pg-boss'))`. |
| tatkovagradina | Bun SQL | **needs a change** | `newsletter/sync.server.ts` session `pg_try_advisory_lock` on a reserved connection. |
| tripit | asyncpg + SQLAlchemy | **needs session** for the mail listener | `mail_listener.py` holds a session `pg_try_advisory_lock` across commits by design. |
| authentik | Django, psycopg 3 | **safe with settings** | `AUTHENTIK_POSTGRESQL__DISABLE_SERVER_SIDE_CURSORS=true` and `AUTHENTIK_POSTGRESQL__DIRECT__HOST` for the channels `LISTEN`, the dramatiq `LISTEN` and lock connections, and the migration lock. The installed 2026.11.1 has the `direct` alias (`root/settings.py`). |
| tv | postgres.js 4.2 | **safe** with `max_prepared_statements` | Only `pg_advisory_xact_lock`; change notices go through Redis, not `LISTEN`. Keeps `POOL_MIN` connections open per pod. |
| langfuse | Prisma | **safe with settings** | `pgbouncer=true` (or rely on `max_prepared_statements`) and `DIRECT_URL` for its migrations. |
| linkwarden, affine | Prisma | **safe with settings** | Migrations at start need a direct URL; not checked whether linkwarden's schema reads `directUrl`. |
| dawarich | Rails ActiveRecord | **safe with settings** | `advisory_locks=false` (migration lock seen live); prepared statements are protocol-level. |
| grafana | Go | **safe with a setting** | `migration_locking = false` (session advisory lock around migrations). |
| glitchtip, paperless_ngx | Django + psycopg 3 (glitchtip through django-vpg 0.8, no LISTEN or advisory locks) | **safe with a setting** | `DISABLE_SERVER_SIDE_CURSORS`; not checked whether either image exposes it. |
| health | asyncpg + SQLAlchemy | **probably safe** | `dedup.py` creates a temp table without `ON COMMIT DROP` on the raw connection and drops it at the end: safe only if all of it runs in one transaction. |
| claude_memory, learning, nextcloud_todos, trading, bambuddy, payslip_ingest, job_hunter, recruiter_responder | asyncpg + SQLAlchemy | **safe** with `max_prepared_statements` | asyncpg's reset (`pg_advisory_unlock_all; CLOSE ALL; UNLISTEN *; RESET ALL`) is harmless. |
| goodreads_sync, instagram_poster | psycopg 3 | **safe** | |
| crowdsec, forgejo, ntfy, homebox, woodpecker, goldmane_edges (pgx v5), listmonk (sqlx, prepares at boot) | Go | **safe** with `max_prepared_statements` | Drivers from framework defaults, not read in source except goldmane. |
| prowlarr, technitium | .NET Npgsql | **safe** | |
| rybbit | postgres.js | **safe** with `max_prepared_statements` | |
| aiostreams | Node, own `distributed_locks` table | **probably safe** | Driver not confirmed (the image has no shell tools). |
| nextcloud, speedtest, freshrss, roundcube, shlink, tandoor, n8n | PHP and others | **unknown**, likely safe | Not checked. |
| reels worker | unknown | **unknown** | No local clone. |
| terraform_state | Terraform pg backend | **stays direct** | Session advisory locks are the state lock. Uses `postgresql-lb`. |
| backups (`postgresql-backup*`) | pg_dump, pg_dumpall | **stays direct** | Session `SET`s and one long snapshot transaction. They connect to `postgresql.dbaas`. |
| Vault database engine | | **stays direct** | `connection_url` is `postgresql.dbaas`. |
| ha_london, inbox | psycopg2 (HA recorder), agent-api | **leave on postgresql-lb** | Outside the cluster. |

## 3. What exists today and how apps find the database

- No CNPG `Pooler` exists (`kubectl get poolers -A`: none). The one PgBouncer is `authentik/pgbouncer` (3 pods, `edoburu/pgbouncer:v1.26.1-p0`, session mode, `default_pool_size` 20, `reserve_pool_size` 5), pointing at `postgresql.dbaas`.
- `config.tfvars` sets `postgresql_host = pg-cluster-rw.dbaas.svc.cluster.local`. CoreDNS (`stacks/technitium`) rewrites that name to `postgresql.dbaas`, a Service in `stacks/dbaas` that selects the primary of `var.pg_active_cluster`. `postgresql-lb` (10.0.20.200) selects the same pods for the devvm and London.
- 47 stacks pass `var.postgresql_host`. 17 of them do it through `modules/kubernetes/tanstack_app`, which builds one `DATABASE_URL` for the app, the `migrate` init container and the realtime listener. About 10 more references are literal names (authentik `pgbouncer.ini`, ebooks, health, linkwarden, uptime-kuma, vault, netsec's ClickHouse pull, nextcloud-todos `terragrunt.hcl`). Cloud Projects get `DATABASE_URL` from Cloud's reconciler, which Cloud owns.
- CNPG 1.30.2 `Pooler`: one Deployment per Pooler, `poolMode` per Pooler, only a `*` database entry (every database and user through one pooler, one pool per database/user pair), auth through `auth_query` as `cnpg_pooler_pgbouncer` with a TLS client certificate, Service named after the Pooler on port 5432. `max_prepared_statements`, `max_db_connections`, `max_user_connections`, `server_idle_timeout`, `server_lifetime`, `track_extra_parameters` are all settable.

How many places change:

| Way in | One change moves | Must move to a direct name first |
|---|---|---|
| Pooler takes over `postgresql` (Service selector to the pooler pods) | every in-cluster client of both names, 47+ stacks, at once | backups and Vault (2 stacks), authentik's PgBouncer, the tanstack_app migrate and `LISTEN` paths (module + app-kit), Prisma migrations (linkwarden, langfuse, affine), grafana, dawarich, and the code fixes in wrongmove, wealth, tatkovagradina, tripit. About 12 stacks, app-kit and 4 app repos, all before the flip. |
| New host, apps opt in | tanstack_app: 1 change for 17 stacks; then each of about 30 other stacks on its own; Cloud's reconciler for Projects | nothing; direct users stay where they are |

## 4. Server connections and memory

- Pools are per database/user pair **per pooler pod**, and an idle server connection lives `server_idle_timeout` (600 s by default). 48 pairs are connected now, and most apps touch their pool every 2-30 s (pg-boss polls, the realtime 30 s ping NOTIFY goes through the pool). So the floor is about one server connection per pair per pod that its clients reach.
- Transaction pool: about 50 with one pooler pod and a short idle timeout, up to about 100 with two pods at the default. Concurrency on top is small: busiest pairs in 10 minutes were aiostreams 4, tv 3, forgejo 3, wrongmove 2.
- Sessions that stay direct or session-mode: about 30-40 (21 app-kit and Cloud-project `LISTEN`s, authentik's direct alias about 6-9, tripit's listener, terraform_state, inbox, ha_london, backups, the metrics exporter; migrations come and go).
- Total about 85-140, against 261-281 now and 328 at the 7-day peak.
- Memory: authentik's 52 backends average about 9-11 MiB; falling to about 12 frees about 0.35-0.45 GiB. The other ~220 average about 3.2 MiB; falling to 75-125 frees about 0.3-0.45 GiB. Page tables are about 0.7 MiB per backend: another 0.1 GiB. **About 0.7-1.0 GiB in all**, from 1.1 GiB of backend memory.

## 5. Open design choices and the facts each depends on

1. **Take over `postgresql` or add a new host.** Takeover is one switch but needs the direct-path work in section 3 done first, and its blast radius is every app at once. A new host lets apps move one by one; tanstack_app covers 17 stacks in one edit.
2. **One transaction Pooler plus direct for the rest, or a second session-mode Pooler.** About 30-40 sessions need session semantics. Through a session Pooler they still hold one server connection each, so it saves nothing; direct is simpler.
3. **How the app-kit apps reach the direct path.** A second URL (for example a direct `DATABASE_URL` for `migrate` and the realtime listener) in `@viktorbarzin/pg`, `@viktorbarzin/realtime` and tanstack_app; the same in Cloud's reconciler for Projects.
4. **Authentik: into the shared pooler or its own.** The installed 2026.11.1 supports the transaction-mode setup. It is the single biggest memory win, and it is the sign-in path for everything. The 12-26 challenger review recommended its own 3-pod Pooler (memory #22301).
5. **Pooler pods and timeouts.** Every extra pod can add a server connection per pair; `server_idle_timeout` trades reconnects for fewer idle servers. Two pods for drains, with a lower idle timeout, is the likely middle.
6. **Password rotation.** With `auth_query`, server logins reuse the client's SCRAM keys. The 12-26 challenger review asked for client `maxLifetime` under 600 s so clients re-authenticate after the Tuesday rotation (memory #22301). Static-password roles (ha_london, inbox) are unaffected.
7. **Per-role caps.** Postgres role limits will count pooler server connections, not app clients. Decide whether `max_user_connections` or `max_db_connections` replaces them (Cloud Project roles are 5 each).
8. **Prepared statements.** Keep Bun and the Go drivers on named statements with `max_prepared_statements`, or set `prepare: false` in app-kit. The cost of the first is the shared-statement error after migrations, most often in wrongmove, which migrates many times a night.
9. **The trigger.** The 12-26 plan builds a pooler only below 60 free slots; today there are 69 at the peak. Viktor's new ask is about memory, so this needs his explicit go on that basis.

## Files

- `/tmp/node-iops/pooler/act1.txt`, `act-queries.txt`, `lastq.txt`: pg_stat_activity snapshots.
- `/tmp/node-iops/pooler/clients-mapped.txt`: database, user, count and LISTEN count per client pod and image.
- `/tmp/node-iops/pooler/sample.txt`, `sample-stats.txt`: 2,400 samples at 0.25 s, 20:39-20:49 UTC. `scripts/sample_stats.py` reads them.
- `/tmp/node-iops/pooler/peak-*.txt`, `daily-peaks.txt`: Prometheus peaks.
- `/tmp/node-iops/pooler/scan-own.txt`, `scripts/scan.sh`: session-feature grep over the app repos.
- `/tmp/node-iops/pooler/docs/`: CNPG 1.30.2 pooling doc and PgBouncer feature and config pages.
