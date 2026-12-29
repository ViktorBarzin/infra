# Forgejo and Grafana: moving off MySQL onto CNPG Postgres 18

Research for the MySQL retirement plan, 2026-12-26. Read-only: nothing live was changed.

Tags: **[measured]** read from the live cluster or repo today; **[sourced]** from an upstream doc, issue or source file (linked); **[inferred]** my reasoning, not yet tested.

## Summary

| | Forgejo | Grafana |
|---|---|---|
| Running version | `codeberg.org/forgejo/forgejo:17.0.3` [measured] | `grafana/grafana:13.4.0`, chart 14.9.0 [measured] |
| MySQL schema | 131 tables, 277 MB, ~113,000 rows, Gitea version 305, `forgejo_version` 44 [measured] | 95 tables, 39 MB, ~5,900 rows [measured] |
| Recommended path | `forgejo dump --database postgres` (DB only) into a fresh CNPG database, then `forgejo doctor check --all` | Start fresh on Postgres, after moving the 9 DB-only items below into code |
| Planned downtime | 20 to 30 min [inferred], measurable beforehand with a no-downtime rehearsal | 2 to 5 min [inferred] |
| Rollback | Point back at MySQL; the MySQL schema stays untouched until sign-off | Point back at MySQL; same |

Two cross-cutting findings:

1. **Postgres connection headroom is thin.** `pg-cluster-v18` has `max_connections=350` and 321 backends open (303 idle) at 13:00 UTC today [measured]. Forgejo's pool cap is 25 and Grafana's default pool is unlimited [inferred, Grafana `max_open_conn` defaults to 0]. Set `connection_limit` on both new roles in `app_databases` (for example forgejo 30, grafana 10) and `max_open_conn` in `grafana.ini`, or raise `max_connections` first. This is the nearest thing to a blocker.
2. **Copy tools and MySQL 26 auth.** Both MySQL accounts use `caching_sha2_password` [measured]. pgloader v3 builds older than January 2025 fail with `QMYND:MYSQL-UNSUPPORTED-AUTHENTICATION`; pgloader v4 (JDBC) and v3 builds from January 2025 on work [sourced: [pgloader#782](https://github.com/dimitri/pgloader/issues/782), [mattermost#38768](https://github.com/mattermost/mattermost/pull/38768)]. The recommended Forgejo path does not need pgloader: Forgejo reads MySQL with its own Go driver, which already talks to MySQL 26 today [measured: 5 live connections]. The Grafana recommendation needs no copy tool at all.

## Forgejo

### How the DB config reaches Forgejo today

- **Connection settings live in `app.ini` on the PVC**, not in Terraform: `/data/gitea/conf/app.ini` `[database]` has `DB_TYPE = mysql`, `HOST = mysql.dbaas`, `NAME = forgejo`, `USER = forgejo`, `PASSWD = <static>`, `SSL_MODE = disable` [measured].
- **Only the pool comes from env** in `stacks/forgejo/main.tf:320-330`: `FORGEJO__database__MAX_OPEN_CONNS=25`, `MAX_IDLE_CONNS=10`, `CONN_MAX_LIFETIME=3600s` [measured]. The image's entrypoint writes `FORGEJO__section__KEY` env vars into `app.ini` at each start [inferred from the other `FORGEJO__*` vars in the same file landing in `app.ini`, for example `[git.timeout]`].
- The Forgejo MySQL password is not a Vault static role today [sourced: memory #7680; `stacks/vault/app_db_roles.tf` has no forgejo entry, measured].
- The comment at `main.tf:300-318` still lists codimd and wrongmove as MySQL neighbours; both were dropped today (infra `bfe4a5cd7`). Stale, fix it in the migration commit [measured].

Target shape [inferred]: `forgejo = { connection_limit = 30 }` in `app_databases`, a `pg-forgejo` Vault static role, an ExternalSecret from `vault-database`, and env vars `FORGEJO__database__DB_TYPE=postgres`, `HOST=pg-cluster-rw.dbaas.svc.cluster.local:5432`, `NAME=forgejo`, `USER=forgejo`, `PASSWD` from the secret, `SSL_MODE=disable`, `SCHEMA=` (empty). The deployment already has `reloader.stakater.com/auto = "true"`, so a weekly rotation restarts the pod and the entrypoint rewrites `PASSWD` in `app.ini` [measured annotation; restart behaviour inferred]. Each rotation is then a ~80 s Forgejo restart [measured: 17.0.0 upgrade pod-up time, memory #15622]; decide whether that is acceptable or keep a static password for Forgejo.

### Blast radius while Forgejo is down

| Consumer | Effect | Evidence |
|---|---|---|
| Git over HTTPS and SSH, every canonical repo incl. infra | No clone, fetch or push | [measured] ci-cd.md: Forgejo is the canonical source |
| Woodpecker | Cannot read pipelines, OAuth login fails; infra applies stall | [measured] `stacks/woodpecker/main.tf:218-310` |
| GitHub push-mirrors (65) | Nothing to mirror while down; no loss | [measured] `push_mirror` rows |
| npm registry, 13 `@viktorbarzin/*` packages | GHA builds of app-kit, app-template, cloud and their apps fail at `bun install` | [measured] `bunfig.toml` in app-template, app-kit/template, cloud; newest version 2026-12-23 |
| Debian apt repo (terminal-lobby 419 versions, ttyd-devvm, viu) | `apt update` on the devvm errors for that source | [measured] devvm `sources.list.d` |
| Container registry | **No running pod pulls from it.** One package (`viktor/infra`, 3 versions, newest 2026-06-14); registry frozen since 2026-06-13 (ADR-0002); containerd `hosts.toml` mirror is vestigial | [measured] all pod images; `package` table; `scripts/setup-forgejo-containerd-mirror.sh` |
| Forgejo issues | file-issue skill, issue-responder and the fixers it dispatches cannot read or write issues | [inferred] |
| Actions | 0 registered runners, 0 artifacts; runs are created and cancelled (4,150 cancelled) | [measured] |
| LFS | Not used: 0 `lfs_meta_object` rows | [measured] |

Schedule the window when no app release is in flight; the registry is not the concern it once was.

### Migration paths

**Path A (recommended): `forgejo dump --database postgres`, DB only.**

- The CLI flag exists: `--database, -d  Specify the database SQL syntax: sqlite3, mysql, postgres` [sourced: [Forgejo CLI docs](https://forgejo.org/docs/latest/admin/command-line/)].
- The dump is written by Forgejo's xorm fork (`code.forgejo.org/xorm/xorm v1.4.1` in Forgejo's `go.mod`) [sourced]. Upstream xorm v1 `DumpTables` converts each boolean column with `formatBool` for the target dialect, writes blobs as `'\x..'` hex for Postgres, and after each table emits `SELECT setval('<table>_id_seq', COALESCE((SELECT MAX(id) + 1 FROM <table>), 1), false);` [sourced: [xorm engine.go](https://gitea.com/xorm/xorm/src/branch/v1/engine.go), lines ~670 and ~845]. The fork carries the same code [inferred]. That `setval` hack hardcodes `<table>_id_seq`; it is correct here because every one of Forgejo's 118 auto-increment columns is named `id` [measured].
- Someone ran this path recently on **Forgejo 15 and `postgres:18-alpine`**, Sept 2026, and it worked after two fixes: import with `SET session_replication_role = 'replica'` (otherwise it "fails on referencing not yet existing tables"), and `SET ROLE forgejo` so the app role owns the tables [sourced: [pavelp.cz](https://www.pavelp.cz/posts/eng-migrating-forgejo-to-postgres/)]. An older MariaDB-to-Postgres write-up uses the same steps [sourced: [Erik Thauvin, 2024](https://erik.thauvin.net/blog/posts/9766/migrate-gitea-forgejo-from-mariadb-mysql-to-postgresql)].
- **Support level:** a Forgejo maintainer says "There is no guarantee that migrating from one database to another will work ... there are no tests (never has been) for that", and that the SQL export depends on XORM, which "does not offer any guarantee of convertibility" [sourced: [forgejo#5917](https://codeberg.org/forgejo/forgejo/issues/5917), closed without a fix]. Treat it as community-proven, not supported, and rehearse it.

Steps [inferred, to be rehearsed]:

1. Take the usual pre-change backups: `mysqldump --single-transaction forgejo`, and an LVM snapshot of `forgejo-data-encrypted` (24.9 GB used of 49 GB [measured]).
2. Scale Forgejo to 0. The PVC is RWO, so run the dump as a one-off pod with the same image and PVC: `forgejo dump --database postgres --skip-repository --skip-lfs-data --skip-attachment-data --skip-package-data --skip-index --skip-log --skip-custom-dir --skip-repo-archives --type tar -f /tmp/fj.tar`. The output holds `forgejo-db.sql` plus `app.ini`.
3. As `postgres` on `pg-cluster-rw`: `SET session_replication_role = 'replica'; SET ROLE forgejo; \i forgejo-db.sql` with `ON_ERROR_STOP=on`. If it hits `stack depth limit exceeded`, raise `max_stack_depth` for that session [sourced: #5917].
4. Compare `SELECT COUNT(*)` for all 131 tables on both sides (MySQL `table_rows` is an estimate, use `COUNT(*)`).
5. Switch the env vars to Postgres in Terraform, apply, start Forgejo. Run `forgejo doctor check --all` in the pod.
6. Verify (below), then commit.

**Path B (fallback): Forgejo-created schema plus data-only copy.**

Start Forgejo 17.0.3 once against the empty Postgres DB (or `forgejo migrate`) so it builds the native schema, then copy rows only. This is how a SQLite-to-Postgres move succeeded after a dump failed [sourced: [Sven Seeberg, 2025](https://sven-seeberg.de/wp/?p=1213)]. Tool options: pgloader v4 or a 2025+ v3 build with `data only, reset sequences` [sourced], or DuckDB with its `mysql` and `postgres` extensions attached and `INSERT INTO pg.t SELECT * FROM my.t` per table [sourced: [DuckDB multi-database post](https://duckdb.org/2024/01/26/multi-database-support-in-duckdb)]; DuckDB uses the MySQL C client, so it should accept `caching_sha2_password` [inferred, untested]. Path B needs you to: truncate the rows Forgejo seeds on first start, copy `version`/`forgejo_version` rows, map 114 `tinyint(1)` columns to `boolean` and 16 blob columns to `bytea` [measured counts], and `setval` 118 sequences yourself. More moving parts than A; keep it as the fallback if A's import fails.

### Pitfalls

| Pitfall | Status here |
|---|---|
| Sequences left at 1, duplicate keys on first insert | Handled by xorm's `setval` in Path A [sourced]; check `SELECT last_value` on `user_id_seq`, `repository_id_seq`, `action_id_seq` after import |
| Boolean columns as `NULL` in the dump (`keep_activity_private`) | Reported on older Gitea [sourced: [tobru.ch](https://www.tobru.ch/migrating-from-gitea-to-forgejo/)]; 0 NULL rows here [measured] |
| Case-sensitive collation | 121 tables are `utf8mb4_0900_as_cs` (case-sensitive), 10 are `ai_ci` [measured]. Postgres is case- and accent-sensitive, and Forgejo matches names through `lower_name` columns, so lookups behave the same [inferred]. The 10 `ai_ci` tables (abuse reports, federation, `action_user`, `forgejo_migration` and similar) are small or empty |
| Sort order | The CNPG cluster's databases use collation `C` [measured]; list ordering may change from MySQL's. Cosmetic [inferred] |
| LFS | Not in use [measured] |
| Actions tables | `action` 24k rows, `action_run_job` 6.9k, `action_run` 2.8k [measured]. Copied like any table; no runners to re-register |
| Encrypted columns (2FA secrets, mirror credentials) | Stay valid as long as `SECRET_KEY` in `app.ini` is unchanged [sourced: [Forgejo backup docs](https://forgejo.org/docs/latest/admin/setup/backup/)]. The PVC and `app.ini` are reused, so it is |
| Woodpecker OAuth grant counter | Lives in `oauth2_grant`; an exact copy keeps Woodpecker logged in [inferred from memory #15635] |
| `hook_task` (79 MB, webhook delivery logs back to 2026-12-19) | Largest table; could be pruned first to shorten the copy, not required [measured] |

### Downtime estimate

- Dump: ~113,000 rows / 228 MB of data, single-threaded xorm writer: 1 to 3 min [inferred].
- Import with per-row `INSERT`s: 2 to 5 min [inferred].
- Pod start: ~80 s, plus ~30 s endpoint propagation [measured, memory #15622].
- Row-count compare and smoke tests: ~10 min.
- **Total: 20 to 30 min of git, CI and npm outage** [inferred].

Measure it without downtime first: run step 2's dump with `kubectl exec` into the live pod writing to `/tmp` (reads MySQL, writes nothing to the DB), and import into a scratch database such as `forgejo_rehearsal` on CNPG. The snapshot is not write-consistent, which is fine for timing and for finding import errors. Drop the scratch DB afterwards.

### Verification after cutover

1. `forgejo doctor check --all` exits clean.
2. Row counts match per table.
3. Web login through Authentik OAuth, and a remember-me cookie survives (cookie names are pinned in env).
4. `git clone` and `git push` over HTTPS and over SSH (`git.viktorbarzin.me:22`) on a scratch repo; push-mirror to GitHub fires.
5. Woodpecker: a push to a repo starts a pipeline; Woodpecker UI login works.
6. `npm view @viktorbarzin/cloud --registry https://forgejo.viktorbarzin.me/api/packages/viktor/npm/` and an `apt update` on the devvm.
7. Registry: `crane ls forgejo.viktorbarzin.me/viktor/infra` returns the 3 tags (break-glass path only).
8. File a test issue and close it.
9. Forgejo logs free of `pq:` errors for 1 hour; Postgres backends for role `forgejo` stay under the role limit.

### Rollback

The MySQL `forgejo` schema and user stay untouched until sign-off. Rollback is reverting the env vars to MySQL and applying [inferred]. Writes made on Postgres after cutover (issues, PR comments, action runs, new branches recorded in the `branch` table) would be lost, while git data on the PVC keeps any pushes, so a late rollback needs `forgejo doctor check --all --fix` to resync branch rows [inferred]. Set a sign-off point, for example 48 hours, after which the MySQL schema is dumped to the archive and dropped.

## Grafana

### Config today

- `grafana.ini` `[database]` in `stacks/monitoring/modules/monitoring/grafana_chart_values.yaml:138-144`: `type: mysql`, `host: ${mysql_host}:3306`, password from `$__env{GF_DATABASE_PASSWORD}` [measured].
- Password from ExternalSecret `grafana-db-creds`, Vault `static-creds/mysql-grafana` (`grafana.tf:52-90`); pod restarts on rotation through the Reloader annotation [measured].
- 1 replica; liveness `/healthz` (no DB), readiness `/api/health` [measured].
- **Unified storage is live.** Dashboards and folders are read from the `resource` table, not the legacy `dashboard` table: `resource` has 41 dashboards and 11 folders, legacy `dashboard` has 37 and 10 and is stale [measured]. Any copy must carry `resource`, `resource_history` and related tables [sourced: [Grafana forum, 13.1.1](https://community.grafana.com/t/current-migration-documentation-for-sqllite-to-postgresql/164080)].

### What is in the DB and not in code

| Object | Count | From code? | Lost on a fresh start? |
|---|---|---|---|
| Dashboards | 41 | 37 by the sidecar (`managedBy: classic-file-provisioning`), **4 made in the UI** [measured] | The 4: "[OLD] iDRAC - Host Stats" (last edit 2025-12-08), "Kubernetes Nginx Ingress Prometheus NextGen" (2024-12-31), "Proxmox via Prometheus" (2026-02-28), "Traefik Official Standalone Dashboard" (2026-02-28) |
| Folders | 11 | 10 provisioned, **"Home Server" made in the UI** [measured] | Yes; it holds 2 of the UI dashboards and the alert rule |
| **Data source "Prometheus", uid `PBFA97CFB590B2093`** | 1 | **No.** No provisioning file or ConfigMap defines it; the chart's `datasources:` block is commented out [measured] | **Yes, and 23 provisioned dashboards reference this uid** [measured]. Must be provisioned before any fresh start |
| Other data sources | 10 | 8 provisioned by sidecar ConfigMaps [measured] | `prometheus-1` (empty URL) and `Technitium MySQL` (stale, MySQL is going away) would go; both look unused [inferred] |
| Alert rule | 1 ("High GPU Temperature", not provisioned) [measured] | No | Yes |
| Contact points and policy | 4 receivers: Alertmanager plus three Home Assistant webhooks; route to "[Home Assistant] Viktor" [measured] | No | Yes |
| Alert state-history annotations | 2,204 (since 2025-12-28), all from alerting, 0 manual [measured] | No | Yes, history only |
| Users | 7: admin, 5 people, 2 machine logins; 0 service accounts, 0 API keys, 0 teams [measured] | admin from secret; people auto-created by `auth.proxy` on next visit | Two people were promoted to org Admin by hand; they come back as Viewer [measured `org_user`] |
| Private-folder ACLs | 3 folders | Applied by `null_resource.grafana_admin_only_folder_acl` [measured] | Re-created only if that resource re-runs. Its triggers do not change on a DB switch, so a plain apply leaves "Finance (Personal)", "Security (Personal)" and "Finance (Anca)" readable by every Viewer until it is forced [inferred from `grafana.tf:203-224`] |
| Public dashboard | 1 (NVIDIA DCGM, provisioned dashboard) [measured] | No | Yes; a new share creates a new URL |
| Short URLs | 9 [measured] | No | Yes |
| Dashboard version history | 471 history rows [measured] | No | Yes |
| Preferences, user storage | 1, 4 [measured] | No | Yes, minor |
| Library panels, playlists, snapshots, correlations, plugin settings | 0 each [measured] | | Nothing |

### Option (a): copy the data into a schema Grafana created

How [sourced: Grafana forum thread above]: start Grafana 13.4.0 once on an empty Postgres DB so it builds the schema, `pg_dump --schema-only`, recreate the DB from that file (drops the seeded `org` and admin rows that otherwise fail with `duplicate key value violates unique constraint "org_pkey"`), then load rows `data only, reset sequences`, then compare `SELECT resource, count(*) FROM resource GROUP BY resource` on both sides.

Tooling that works with MySQL 26 auth: pgloader v4 or a 2025+ v3 build [sourced]; DuckDB with `mysql` and `postgres` extensions [sourced for the feature, auth inferred].

Pitfalls specific to this DB:
- 43 `tinyint(1)` to `boolean` and 15 blob to `bytea` columns [measured]; the forum thread needed per-table fixes for `role`, `kv_store`, `alert_rule_state` and `signing_key` [sourced].
- Keep Postgres's own `migration_log`, `unifiedstorage_migration_log` and `resource_migration_log` instead of MySQL's, or Grafana's storage-mode resolution may misread them (log line "Resolved storage mode from migration log") [inferred].
- `secure_json_data` decrypts only with the same `data_keys` rows (205) and the same `secret_key` [inferred].
- The thread's author took more than 24 hours and called it undocumented; Grafana publishes no DB-type migration tool [sourced].

Downtime: 15 to 30 min if the rehearsal is clean [inferred].

### Option (b): fresh start on Postgres, gaps moved into code first

Before the switch, put into the repo:
1. The `Prometheus` data source with fixed uid `PBFA97CFB590B2093`, URL `http://prometheus-server` [measured values], as a sidecar ConfigMap.
2. The "High GPU Temperature" rule, the 4 contact points and the notification policy as alerting provisioning files; the Home Assistant webhook URLs go to Vault if they carry tokens.
3. Export the UI dashboards worth keeping (likely "Proxmox via Prometheus" and "Traefik Official Standalone") into `dashboards/`; drop "[OLD] iDRAC" and the 2024 nginx one.
4. Force `null_resource.grafana_admin_only_folder_acl` to re-run in the cutover apply (for example add a `db = "postgres"` trigger).
5. Re-grant org Admin to the two people (API call or `auth.proxy` role mapping).

Then lost for good: 2,204 alert-history annotations, 471 dashboard versions, 9 short URLs, the public-dashboard URL, 1 preference row, 4 user-storage rows.

Downtime: 2 to 5 min, a normal Grafana rollout plus provisioning [inferred].

### Recommendation: (b)

The state worth keeping is 9 small items, and moving them into code also closes a live risk: the main Prometheus data source behind 23 dashboards exists only in the database today. Option (a) carries Grafana 13's unified-storage internals through an unsupported, type-fragile copy to save history nobody reads.

Verification for (b): every provisioned dashboard loads with data (`/api/search` returns 39 or so; spot-check 3 that use `PBFA97CFB590B2093`); a Viewer account gets 403 on a "Finance (Personal)" dashboard; the GPU rule shows in Alerting with its contact point; Grafana logs free of `pq:` errors. Rollback: revert `grafana.ini` to MySQL and apply; the MySQL `grafana` schema stays until sign-off.

## Sources

- [Forgejo CLI reference](https://forgejo.org/docs/latest/admin/command-line/)
- [Forgejo backup docs](https://forgejo.org/docs/latest/admin/setup/backup/)
- [forgejo#5917, cross-DB migration not guaranteed](https://codeberg.org/forgejo/forgejo/issues/5917)
- [xorm v1 engine.go, DumpTables](https://gitea.com/xorm/xorm/src/branch/v1/engine.go)
- [Forgejo 15 MariaDB to Postgres 18, pavelp.cz](https://www.pavelp.cz/posts/eng-migrating-forgejo-to-postgres/)
- [Gitea/Forgejo MariaDB to Postgres, Erik Thauvin](https://erik.thauvin.net/blog/posts/9766/migrate-gitea-forgejo-from-mariadb-mysql-to-postgresql)
- [Gitea to Forgejo with `dump -d postgres`, tobru.ch](https://www.tobru.ch/migrating-from-gitea-to-forgejo/)
- [Forgejo SQLite to Postgres with pgloader data-only, Sven Seeberg](https://sven-seeberg.de/wp/?p=1213)
- [pgloader#782, caching_sha2_password](https://github.com/dimitri/pgloader/issues/782)
- [mattermost#38768, pgloader build date and caching_sha2](https://github.com/mattermost/mattermost/pull/38768)
- [Grafana 13.1.1 SQLite to Postgres, community thread](https://community.grafana.com/t/current-migration-documentation-for-sqllite-to-postgresql/164080)
- [DuckDB multi-database support](https://duckdb.org/2024/01/26/multi-database-support-in-duckdb)
