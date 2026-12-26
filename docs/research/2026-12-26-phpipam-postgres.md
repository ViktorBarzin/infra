# phpIPAM on Postgres: research (2026-12-26)

Question: can phpIPAM move off the shared dbaas MySQL (26.10) onto the shared CNPG Postgres 18, so that MySQL can be shut down? If not, what is the cheapest path in RAM and effort?

Tags: **[measured]** = I ran it or read it from the live system or the v1.9.3 source. **[sourced]** = a linked primary source says so. **[inferred]** = my estimate.

## Answer

phpIPAM does not support Postgres, upstream has said it will not, and no fork adds it. A port of our own is large and costs work at every upstream release. A per-app MariaDB for phpIPAM idles at about 94 MiB, against the 4 GiB the shared MySQL requests today.

## 1. Upstream issues and maintainer statements

| Issue | Opened | State | What the maintainers said |
|---|---|---|---|
| [#205 Please add PostgreSQL support](https://github.com/phpipam/phpipam/issues/205) | 2015-11-20 | closed 2015-12-07 | Owner `phpipam`: "Will add to 1.3. I guess all queries will have to be changed?", then "Added to roadmap for 1.3". It did not ship in 1.3 (a user's 2017-06-16 comment links the [1.3 release notes](https://phpipam.net/news/phpipam-v1-3-released/)). [sourced] |
| [#367 sqlite db support](https://github.com/phpipam/phpipam/issues/367) | 2016-02-16 | closed 2016-04-01 | Owner: "no plans. Maybe postgres." [sourced] |
| [#1232 Database Support](https://github.com/phpipam/phpipam/issues/1232) | 2017-06-19 | closed 2018-10-18 as a duplicate of #2259 | No maintainer reply. [sourced] |
| [#2259 PostgreSQL / Oracle DB Support](https://github.com/phpipam/phpipam/issues/2259) | 2018-10-18 | closed 2021-06-03 | Collaborator GaryAllan, 2021-06-03: "Supporting multiple databases means using the lowest supported feature-set across both ... Good luck with testing and keeping both code-paths in sync over time. The only practical method of migrating to Postgres I can think of would be to cease development of phpIPAM and provide a migration path to a phpIPAM successor." [sourced] |
| [#2757 Support and/or switch to PostgreSQL](https://github.com/phpipam/phpipam/issues/2757) | 2019-10-03 | closed 2021-06-03 as a duplicate of #2259 | [sourced] |
| [#3219 file-based zeroconf database like sqlite](https://github.com/phpipam/phpipam/issues/3219) | 2020-12-01 | open, marked stale 2026-12-11 | No maintainer reply. [sourced] |

A GitHub search of the repo for "postgres", "postgresql" and "pgsql" finds no pull request that adds Postgres. [measured, 2026-12-26] The repo does not use Discussions for this topic: a GraphQL discussion search for "postgres" returned nothing. [measured]

Upstream is active: 2,845 stars, last push 2026-12-20, 6 releases from 1.9.0 (2026-11-02) to 1.9.5 (2026-12-20), 10 releases in the last 12 months. [measured, `gh release list`] We run 1.9.3. 1.9.4 and 1.9.5 add 8 lines of schema upgrades, and the 2026-12-18 commit "Security: Revoke and refuse API tokens for disabled accounts" is after our version. [measured, GitHub compare v1.9.3...v1.9.5]

## 2. Forks with Postgres

None. A GitHub repo search for "phpipam" sorted by stars (top 40) and for "phpipam postgres" / "phpipam postgresql" shows no fork that changes the database. The top results are Docker images, API clients, Terraform and Ansible modules. [measured, 2026-12-26]

The closest is [jasoncheng7115/jt-ipam](https://github.com/jasoncheng7115/jt-ipam): 144 stars, created 2026-05-27, last push 2026-12-25, AGPL-3.0, Python. It is a separate application "with an operation flow familiar to phpIPAM users", not a fork. It runs on PostgreSQL 16 with pgvector and Redis, and its README gives a minimum of 2 vCPU and 4 GB RAM. One maintainer, 7 months old. [sourced, README]

## 3. Porting phpIPAM 1.9.3 to Postgres ourselves

Scope of the scan: 692 first-party PHP files, 119,100 lines, from a clean clone of the `v1.9.3` tag in `/tmp/phpipam-src.cnSD/src`, excluding vendored libraries (PEAR, adLDAP, php-excel-reader), locale files and `functions/upgrade_queries/`. Counts are from grep; I did not run any phpIPAM code. [measured]

### Database layer

`functions/classes/class.PDO.php` (1,432 lines) is a thin PDO wrapper, not an abstraction layer. [measured]
- The DSN is hard-coded `mysql:host=...` (lines 1339, 1342), with MySQL-only PDO attributes for SSL and multi-statements.
- Every generated statement quotes identifiers with backticks: `insertObject`, `updateObject`, `getObjects`, `findObjects`, `deleteObject` and the rest. `escape()` strips backticks, so the quoting style is built into the class.
- `insertObject(..., $replace = true)` emits `REPLACE INTO` (line 757).
- `getColumnInfo` and `getForeignKeyInfo` read MySQL `information_schema` with MySQL column names; `getFieldInfo` runs `SHOW FIELDS FROM`.
- `emulate_cte_query` uses `INSERT IGNORE` and `TRUNCATE` on temporary tables for old MySQL without recursive CTEs.

About 217 call sites pass raw SQL through `runQuery`, `getObjectsQuery`, `getObjectQuery`, `query` or `prepare` (32 files), and about 327 SQL statement strings live in 100 files. [measured]

### MySQL-specific SQL, counted

| Pattern | Count | Notes |
|---|---|---|
| Lines with backtick-quoted identifiers | 387 lines in 41 files | Postgres needs `"..."`. [measured] |
| camelCase identifiers | 105 columns, 20 tables in `SCHEMA.sql` | Postgres folds unquoted names to lower case. About 39 SQL lines use camelCase names without quotes (for example `subnets.masterSubnetId` in the recursive CTE in `class.Subnets.php:1276`). Each one breaks, or every table must be created with quoted names and every query quoted. [measured] |
| Runtime DDL for custom fields | 12 `ALTER TABLE` sites in `class.Admin.php`, `class.Tools.php`, `merge_databases.php` | `CHANGE COLUMN`, `MODIFY COLUMN ... AFTER`, inline `COMMENT`, `ADD INDEX`, `DROP INDEX`. Field metadata is read back with `SHOW FULL COLUMNS` and `SHOW INDEX` (`class.Tools.php:798, 911, 1604`). [measured] We use this: the live database has 6 custom columns, `Vendor`, `Model` and `OS` on `devices` and `ipaddresses`. [measured, live `information_schema` diffed against `SCHEMA.sql`] |
| `LPAD(x,39,0)` and `CAST(x AS UNSIGNED)` on IP columns | 20 lines in 3 files | IPs are decimal strings in `varchar`; sorting and range search depend on these. Postgres needs `lpad(..., 39, '0')` and `::numeric`. [measured] |
| `INET_NTOA` / `INET_ATON` | 4 | Changelog search, BGP mapping search, PowerDNS, Kea DHCP. [measured] |
| `DATE_SUB(NOW(), INTERVAL n ...)` | 3 | Login throttling, OpenStreetMap cache. [measured] |
| `IF(...)` | 2 | [measured] |
| `REPLACE INTO` / `INSERT IGNORE` | 1 / 2 | [measured] |
| `LIMIT x, y` | 2 | Only in `merge_databases.php`. [measured] |
| `ON DUPLICATE KEY`, `IFNULL`, `GROUP_CONCAT`, `REGEXP`, `FOUND_ROWS` | 0 | [measured] |
| `information_schema` queries | 3 | One uses a double-quoted string literal (`class.Tools.php:1376`), which Postgres reads as an identifier. [measured] |
| `LIKE` in SQL | 52 lines | MySQL's default collation compares case-insensitively; Postgres `LIKE` does not, so search results change unless each becomes `ILIKE` or the columns use `citext`. [measured count, inferred effect] |
| mysqldump export | `public/app/admin/import-export/generate-mysql.php` | Shells out to `mysqldump`. [measured] |

### Schema and upgrades

`db/SCHEMA.sql`: 48 tables, 43 `AUTO_INCREMENT`, 48 `ENGINE=`, 31 `enum(...)`, 91 `unsigned`, 13 `ON UPDATE CURRENT_TIMESTAMP` columns (each needs a trigger in Postgres), 20 seed `INSERT`s. [measured]

Upgrades run MySQL DDL from `functions/upgrade_queries/upgrade_queries_1.2.php` to `_1.9.php`, 1,248 lines. Every release that changes the schema adds more; 1.9.4 and 1.9.5 did. [measured]

### Effort

- **Port: L.** [inferred] A version that works for our usage (subnets, addresses, devices, locations, the API, custom fields, the scan cron) needs the PDO class reworked for Postgres quoting, a Postgres schema with triggers and sequences, custom fields rebuilt on `information_schema` plus `pg_description`, every camelCase reference audited, and `LIKE` semantics decided. I estimate 2 to 4 weeks of focused work, with most of the risk in custom fields and in queries that fail only on pages nobody opens during testing.
- **Carry cost: high.** [inferred from measured churn] Upstream released weekly in November and December 2026. v1.9.3 to v1.9.5 changed 11 files that hold SQL (the PDO class, the large model classes, the API controllers, the schema and upgrade files) in 25 commits. Each release means a rebase over SQL-heavy files and a hand translation of its schema upgrade, roughly half a day to two days per release, and security fixes arrive late. Upstream will not take the change (GaryAllan, #2259), so the fork never ends.
- Our own direct-SQL clients would also change: `phpipam-import` (PyMySQL writes), `infra-map` (Bun SQL reads as `phpipam_read`), and the topology page `stacks/phpipam/files/topology/data.php` (PDO with `IF()` and `CONCAT`). [measured, grep of `stacks/`]

## 4. Alternatives

RAM today: `phpipam-web` uses 39 MiB (request 64Mi, limit 256Mi). The shared MySQL requests 4Gi, limits 6Gi, uses 3,041 MiB, with a 2 GiB buffer pool; phpIPAM's schema in it is 1.5 MB. [measured, `kubectl top` and `information_schema`, 2026-12-26]

| Option | RAM (app + DB) | Work | Notes |
|---|---|---|---|
| phpIPAM on its own MariaDB 11.8 | about 39 MiB + about 94 MiB | S | MariaDB 11.8 idles at 91 MiB with defaults and 94 MiB with `innodb_buffer_pool_size=32M`, `performance_schema=OFF` and 8,000 rows loaded. [measured, throwaway local containers] phpIPAM supports MariaDB upstream. Our three SQL clients need only a host change. A 128Mi request is enough. [inferred] |
| phpIPAM on SQLite | n/a | n/a | Not supported: #367 "no plans", #3219 open with no maintainer reply. [sourced] |
| NetBox 4.7 on the shared Postgres | NetBox app 300 MiB to 1.4 GiB idle by third-party measurement, plus a worker of about 200 to 300 MiB; Redis already shared | M to L | Docs require PostgreSQL 15+ and Redis 6+, no RAM figure ([install docs](https://netboxlabs.com/docs/netbox/installation/)). [sourced] RAM figures: [SelfHost Atlas](https://selfhostatlas.com/self-host/netbox) measured 1,361 MB idle for the whole stack (v4.7.6, Nov 2026); [selfhosting.sh](https://selfhosting.sh/apps/netbox/) estimates NetBox about 300 MB and the worker about 200 MB. [sourced, third party] Moving means rewriting `phpipam-import`, `infra-map` and the topology page against the NetBox API, migrating the data ([ipam-migrator](https://github.com/Callum027/ipam-migrator) last pushed 2022-01-19), and swapping the phpIPAM MCP for [netbox-mcp-server](https://github.com/netboxlabs/netbox-mcp-server), which is read-only by default. [sourced] |
| Nautobot | more than NetBox | L | A NetBox fork with Celery worker and beat; same rework. [inferred] |
| NIPAP | small | L | Postgres-native ([SpriteLink/NIPAP](https://github.com/SpriteLink/NIPAP), 591 stars, last release v0.32.7 tagged 2025-01-22), but it needs the `ip4r` extension, and our CNPG image does not ship it (`pg_available_extensions` has `vector`, `citext`, `pg_trgm`, no `ip4r`). [measured] |
| jt-ipam | 4 GB minimum by its README | L | Needs pgvector (our image has it) and Redis; one maintainer, 7 months old. [sourced] |

### Side finding: NetBox is already deployed here, and broken

`stacks/netbox` runs `netboxcommunity/netbox:v4.7.6` with `DB_HOST = var.postgresql_host`, scale-to-zero through Sablier, memory limit 256Mi, parked since a 2026-03-14 OOM per the comment in `main.tf`. [measured] The `netbox` role exists on the PG 18 cluster, but the `netbox` database does not (checked on the primary, `pg-cluster-v18-2`). [measured] So NetBox would fail on its next wake and holds no data today. [inferred] If NetBox were chosen, it would start empty; if not, the stack is a candidate for removal.

## Recommendation

Keep phpIPAM and move it from the shared MySQL to its own small MariaDB 11.8 StatefulSet in the `phpipam` namespace (128Mi request, 32 MiB buffer pool), which measured at about 94 MiB idle. This frees the shared MySQL's 4 GiB request once the other tenants and Uptime Kuma also move, keeps upstream upgrades and security fixes a plain image bump, and changes only a hostname for `phpipam-import`, `infra-map` and the topology page. Porting phpIPAM to Postgres is a large job that upstream has refused to take, so we would carry a fork against weekly releases forever. NetBox would put the data on Postgres, but it costs more RAM than phpIPAM plus MariaDB combined and needs a rewrite of our import, reader, topology page and MCP. [inferred from the measurements above]
