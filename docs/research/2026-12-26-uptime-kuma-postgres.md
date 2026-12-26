# Uptime Kuma on Postgres: research

Date: 2026-12-26. Scope: can `louislam/uptime-kuma:2.5.13-slim` move from the shared `mysql.dbaas` to the shared CNPG Postgres 18, so that MySQL can shut down. Read-only: nothing live or in the repo changed.

Labels: **[sourced]** links to a primary source. **[measured]** I counted it myself in the v2.5.13 source (commit `949f45d0`, cloned to `/tmp/ukpg-37Tz/src`) or in this repo. **[inferred]** is my judgement.

## Answer

Postgres is not supported upstream, and nothing will change that soon. The upstream PR was closed in December 2025, and the maintainers do not plan to lead the work. No maintained fork exists. Adding support ourselves is size **L**. Most of the work is in Kuma's own ORM, `redbean-node`, which has no Postgres branch, plus about 60 raw-SQL fixes. The cheapest ways to take Kuma off the shared MySQL are embedded MariaDB or SQLite on a block PVC, not Postgres.

## 1. Upstream status

| Item | State | Date | Source |
|---|---|---|---|
| Issue #959 "Postgres support" | open, 45 comments, labels `feature-request`, `A:core`, no milestone | opened 2021-11-25, last comment 2026-11-23 | https://github.com/louislam/uptime-kuma/issues/959 [sourced] |
| PR #3748 "Add Postgres support" (+149/-7, 4 files) | closed unmerged by collaborator CommanderStorm | 2025-12-23 | https://github.com/louislam/uptime-kuma/pull/3748 [sourced] |
| Issue #5674, author offered PG via redbean-node | closed | 2025-03-07 | https://github.com/louislam/uptime-kuma/issues/5674 [sourced] |
| redbean-node PR #12 "feat: pg support" (+4006/-2707) | closed unmerged, never reviewed | 2025-03-08 | https://github.com/louislam/redbean-node/pull/12 [sourced] |
| Issue #7908 "Support PostgreSQL (TimescaleDB)" | closed by owner: "Focus on #959" | 2026-11-09 | https://github.com/louislam/uptime-kuma/issues/7908#issuecomment-6748530056 [sourced] |

What the maintainers said:

- Owner louislam, 2023-12-28: "I am honestly not familiar with PostgreSQL, it maybe increases the difficulty for me to maintain this project in the future. So I would expected this pr will be in v3 or v4." He also prefers "not to change the query, because it is hard to review if there are too many changes." https://github.com/louislam/uptime-kuma/pull/3748#issuecomment-1871465660 [sourced]
- CommanderStorm, closing #3748 on 2025-12-23: Postgres "would require significantly more work than just adjusting the initial entry point and would likely involve rewriting parts of the database queries. While these changes should be introduced incrementally, a PR of this scope (adding PG support) can only come much later in that process. At the moment, I don't have the engineering capacity to push this forward." https://github.com/louislam/uptime-kuma/pull/3748#issuecomment-3687567781 [sourced]
- CommanderStorm, 2025-12-25: "This isn't something we can take on as a maintainer-led effort right now, but if [...] you're willing to put time into it, I'd be glad to mentor you along the way." He also says test coverage is not yet strong enough to merge it. https://github.com/louislam/uptime-kuma/issues/959#issuecomment-3691698143 [sourced]

Roadmap: v3 is in beta (3.0.0-beta.1 on 2026-11-17, beta.4 on 2026-12-01). Its notes list no Postgres work. v3 adds a second database layer, Better Auth, with its own MariaDB settings (#7865, #8277, #8304), and moves SQLite to better-sqlite (#7568). https://github.com/louislam/uptime-kuma/releases/tag/3.0.0-beta.1 [sourced]. Each new layer is one more place that a Postgres patch has to cover. [inferred]

Verdict: upstream would accept Postgres only as a series of small PRs from a contributor who owns the work, after test coverage improves. Nothing is planned for 2.x or 3.0. [sourced + inferred]

## 2. Forks

The upstream repo has 8,994 forks (95,938 stars). I searched GitHub repos (including forks) and code. These are all the forks I found with Postgres work:

| Fork | Stars | Last commit | Distance from upstream | Image | Notes |
|---|---|---|---|---|---|
| [Ebbanomre/uptime-kuma2.4.0-postgressql](https://github.com/Ebbanomre/uptime-kuma2.4.0-postgressql) | 0 | 2026-07-02 | 8 ahead, 468 behind master, 174 behind tag 2.5.13 | `ebbanomre/uptimekuma-postgress:latest` on Docker Hub, updated 2026-07-01, 1,142 pulls | Based on 2.4.0. Rewrites files at build time with `patch-postgres.js` (string replacement on anchors). One author, README in Spanish, one `latest` tag. |
| [rainbend/uptime-kuma](https://github.com/rainbend/uptime-kuma) + [rainbend/redbean-node](https://github.com/rainbend/redbean-node) | 0 | 2025-05 / 2025-04 | stale for 19 months | none found | The redbean-node PG patch from PR #12 is here. The Kuma side was never published. |
| [harryzcy/uptime-kuma](https://github.com/harryzcy/uptime-kuma) | 0 | 2026-12-24 | tracks upstream master | none | Author of PR #3748. Default branch is plain upstream, with no PG branch. |
| [trogper/uptime-kuma](https://github.com/trogper/uptime-kuma) | 3 | 2021-12 | 4 years stale | none | MySQL proof of concept from before 2.0. |
| [seymuralye/uptime-kuma](https://github.com/seymuralye/uptime-kuma) | 0 | 2024-12-09 | not a fork, 3 commits (README + Dockerfile) | none | Not a real implementation. |

[measured via GitHub API, 2026-12-26]. None of them is maintained in a way I would run. The only recent one has one author, sits 174 commits behind our version, and patches source files at build time. [inferred]

## 3. Doing it ourselves

### What I counted in v2.5.13 [measured]

| Area | Count | What breaks on Postgres |
|---|---|---|
| ORM `redbean-node` 0.3.x (`R.*` everywhere) | 1 library | No PG branch. `normalizeRaw` unwraps only the MySQL result shape, so on `pg` `R.getAll` gets `{rows: ...}` instead of an array. `storeCore` does `insert(obj)` and reads `result[0]` as the new id, but pg returns nothing without `.returning("id")`, so every new bean gets `id = undefined`. Error normalisation only knows sqlite, mysql and mssql. (`lib/redbean-node.ts` lines 196-199, 513-521, 773-779) |
| `server/database.js` connection setup | 1 file, 1,018 lines | Branches only for `sqlite`, `mariadb` and `embedded-mariadb`. Needs a `postgres` client, a create-database step, and pool config. `setup-database.js` restricts `UPTIME_KUMA_DB_TYPE` to the supported list. |
| `Database.sqlHourOffset()` | 1 helper, 7 call sites | The else branch is `DATE_ADD(UTC_TIMESTAMP(), INTERVAL ? HOUR)`, which is MySQL only. Heartbeat retention (`clear-old-data.js`) uses it. |
| Raw SQL call sites (`R.exec/getAll/getRow/getCell/getCol/find/findOne/count`, `.raw`) | 180 in 27 of 210 server files | Most are portable. The next three rows are the ones that are not. |
| Backtick identifiers (`` `key` ``, `` `value` ``, `` `type` ``, `` `default` ``, `` `user` ``) | 20 sites in 12 files (inside SQL strings; grep hits 26 in 16 including comments) | Syntax error in PG, which quotes with `"..."`. |
| Boolean column compared with `0`/`1` (`active = 1`, `important = 1`, `public = 1`, `pin = 1`) | 27 sites in 11 files | knex `table.boolean` becomes real `boolean` in PG, so `boolean = integer` is an error. Writes such as `SET active = 0` fail the same way. |
| `user` / `group` table names, which are reserved in PG | 9 raw sites in 5 files | Raw SQL must quote them. Schema-builder calls are quoted by knex. |
| `knex_init_db.js` (base schema for non-SQLite, 24 tables) | 611 lines, 4 `.collate("utf8_general_ci")`, 1 `text(..., "longtext")` | PG has no `utf8_general_ci` collation. The `user.username` and `status_page.slug` uniqueness would also become case-sensitive, a behaviour change. |
| `db/knex_migrations/` | 57 migrations: 1 with raw SQL (`DROP INDEX IF EXISTS`, portable), 5 with dialect branches, 14 using `.alter()`, 3 using `enum` | `.alter()` type changes on PG can need `USING` casts. Enum to string alters behave differently per dialect (upstream already hit this on SQLite in #7727). |
| SQLite-only legacy path (`db/old_migrations/`, 55 files) | not used by the MariaDB/PG path | No work. |
| Driver | `pg ~8.11.6` already in `package.json` (used by the Postgres monitor type) | No new dependency. |

Unknowns I did not measure [inferred]: result typing differences that reach the frontend. On pg, `COUNT(*)` and `bigint` come back as strings and booleans as `true`/`false` where mysql2's `typeCast` gives numbers. Any `=== 1` check in the Vue code would then silently fail. Only a full test run on PG finds these. Upstream's own words agree: "The bugs that you encounter with a new DB are very subtle as you can see by the bugs that we have fixed in v2.1, regarding Mariadb support." [sourced, #959 comment above]

### Effort [inferred]

**L.** Roughly: redbean-node PG branch (S, about 30-50 lines, but it means forking a second library). database.js, setup and `sqlHourOffset` (S). About 60 raw-SQL edits. These must stay valid on SQLite and MariaDB too if we upstream them; the portable fix is to rewrite them with the knex builder, which louislam said he prefers not to review in bulk (M). Schema, collation and `alter()` checks across 57 migrations (M). Then data copy from MariaDB (92 MB, 28 tables, with pgloader or a dump and transform, S) and enough testing to trust monitoring on it, because there is no upstream CI for PG (M-L). Two to four focused weeks, before v3.

### Carrying a fork vs upstreaming [inferred, cadence sourced]

- **Carrying a fork patch**: upstream shipped 8 patch releases (2.5.6 to 2.5.13) between 2026-10-09 and 2026-12-01 [sourced: releases page]. Most releases add a migration or touch raw SQL, and each one needs a rebase, a PG test run and our own image build. A wrong rebase silently breaks the monitoring that should catch outages. We also give up Renovate/Keel-style straight upgrades, and v3 (Better Auth, better-sqlite, Node 26) arrives as a large rebase soon. Ongoing cost: a few hours per release, forever.
- **Upstreaming**: CommanderStorm offered mentoring, with conditions: small incremental PRs and better test coverage first. Realistic timeline: months of PR review, landing in 3.x at the earliest. The data store would stay on MySQL for that whole time.

## 4. Alternatives

| Option | Effort | What changes | What we lose |
|---|---|---|---|
| **Embedded MariaDB** (`UPTIME_KUMA_DB_TYPE=embedded-mariadb`) on a block PVC | S | Switch from `-slim` to the full image: the slim base has no `mariadb-server`, while the full base installs it and sets `UPTIME_KUMA_ENABLE_EMBEDDED_MARIADB=1` (`docker/debian-base.dockerfile` lines 68-74) [measured]. Move data with `mysqldump` into the same engine family. | Bigger image (Chromium + MariaDB). One block PVC again. MariaDB backups now run in Kuma's pod instead of the dbaas CronJob. Upstream supports this mode officially. |
| **SQLite** on a block PVC | S-M | ~3,140 heartbeats/h (~0.9/s) plus about 3 stat-row updates each, so ~3-4 row writes/s on a 92 MB file (memories #446, #20126) [sourced from our records]. SQLite in WAL with `synchronous=NORMAL`, which Kuma sets, handles that. Needs a block PVC, not NFS: "File Systems like NFS [...] are NOT supported" (README line 52) [sourced]. | MariaDB to SQLite migration "is not officially supported", per CommanderStorm on 2026-02-03 (https://github.com/louislam/uptime-kuma/issues/6074#issuecomment-3843102247) [sourced]. Options: a community script, or start fresh and let the two sync CronJobs rebuild about 230 monitors. Hand-made monitors and history would be lost or need a manual copy. Reverses ADR-0001 decision 3 and the 2026-11-09 move to `emptyDir`. Upstream says SQLite slows down at 500-800 monitors (#959, 2024-01-17); we have about 230. |
| **Replace with Gatus** (v5.38.0, 13.2k stars, active 2026-12) | M-L | Native `storage.type: postgres` (Gatus README, via context7 `/twin/gatus`) [sourced]. Config is YAML, which we could generate from the same ingress annotations (`uptime.viktorbarzin.me/*`, used in 35 files outside the stack) [measured]. | Gatus has no UI for adding monitors, so the ~80 hand-made monitors need porting. Push monitors would need Gatus external endpoints. We would rewrite both monitor-sync CronJobs, which use `uptime-kuma-api`, and the status-page pusher in `stacks/status-page` (disabled since 2026-05-26, but written against the Kuma API). Gatus stores N results per endpoint (default 100) instead of 30 days of heartbeats. Kuma's maintenance windows and notification set would need re-mapping. [inferred] |

Also note: phpIPAM is the second MySQL blocker and is MySQL/MariaDB only (memory #22299). Fixing Uptime Kuma alone does not let MySQL shut down. [sourced from our records]

## Recommendation

Do not build Postgres support for Uptime Kuma. Upstream closed the only PR a year ago and will not lead the work. No fork is maintained. A homegrown patch is about two to four weeks of work across Kuma and its ORM, then a rebase on every patch release and a large one for v3, all on the system that is supposed to tell us when other things break. To get Kuma off the shared MySQL, move it to embedded MariaDB on its own block PVC: the full image already supports it, the data moves with a plain `mysqldump`, and nothing has to be rebuilt. SQLite is the fallback if we accept a fresh start for history and hand-made monitors. Consider Gatus only if we want to drop Kuma for other reasons, because it costs the sync jobs, the status page and every hand-made monitor. Whichever we pick, the MySQL shutdown still depends on a separate answer for phpIPAM, so that decision should come first.
