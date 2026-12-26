# Challenge B: the MySQL to Postgres plan

Blind challenge of `docs/plans/2026-12-26-mysql-to-postgres-plan.md` and its three research notes, 2026-12-26. Read-only: no live system, Terraform, Vault or git state changed. Live reads were taken between 13:17 and 13:40 UTC.

Tags: **[measured]** read live today; **[sourced]** from a repo file, doc or memory; **[inferred]** my reasoning, not tested.

## Ranked findings

| # | Severity | Finding |
|---|---|---|
| 1 | blocker | The generic "Practice" step, run for Nextcloud as written, is a live cutover |
| 2 | blocker | The generic rollback row does not move Nextcloud, Forgejo or FreshRSS back to MySQL |
| 3 | must-fix | Step 0 is a 1 to 4 minute write outage for every Postgres app, not "none (switchover)" |
| 4 | must-fix | +512 MiB of `shared_buffers` roughly breaks even, and the 99% hit-ratio gate trips by design |
| 5 | must-fix | Nextcloud's connection limit of 20 is below its 30 Apache workers |
| 6 | must-fix | The connection change collides with the audit's phase 4 and with the Cluster's last-writer-wins apply |
| 7 | must-fix | "Data kept: all" holds forward only; the 7-day rollback loses every write made on Postgres, and some silently |
| 8 | must-fix | pgferry: an unsigned binary from a 10-month-old, 19-star repo, run as the cluster superuser from a shared box |
| 9 | must-fix | Forgejo's own cutover and rollback cannot go through Forgejo, Woodpecker or `homelab work land` |
| 10 | must-fix | Disk and WAL: fine in the expected case, a full primary disk in the worst case; add a preflight |
| 11 | nice | Downtime numbers hold, with conditions the plan does not state |
| 12 | nice | READ ONLY may break `occ` or `forgejo dump` at start; rehearse with it set |
| 13 | nice | Weekly rotation restarts are a new recurring outage for six apps |
| 14 | nice | The memory saving is in requests; real RAM use barely moves |
| 15 | nice | Cloud decision D5 moves small third-party apps to Cloud, so three of these apps would move twice |
| 16 | nice | Small apps do not prove the Nextcloud or Forgejo copy tools |

## 1. "Practice" for Nextcloud is a live cutover (blocker)

**What breaks.** The plan's "Steps for each app" table says every app gets a Practice copy "into the empty target with the app still on MySQL". For Nextcloud the copy tool is `occ db:convert-type`, which sets `maintenance => true` in the config.php of the instance it runs from, copies, and on success writes `dbtype`, `dbhost`, `dbname`, `dbuser`, `dbpassword` into that config.php (`saveDBInfo`) and turns maintenance off. Run from the live pod, the Practice step puts Nextcloud in maintenance for one to two hours and then switches it to Postgres with none of the Terraform changes. On the next pod start the password hook copies `MYSQL_PASSWORD` into `dbpassword` while `dbtype` is `pgsql`, so Postgres refuses the login and Nextcloud is down.

**Evidence.** Nextcloud research, section 1 steps 6 and 7, and section 4: "a rehearsal against the live instance would itself be downtime" [sourced: `core/Command/Db/ConvertType.php` in the image]. The plan dropped that caveat.

**Fix.** Write the Nextcloud rehearsal as its own procedure: a scratch pod on the same image, its own copy of config.php in a separate config dir, Redis removed from that copy (it shares the live `instanceid`, so it would share cache keys and file locks), an empty `datadirectory` with `.ocdata`, reading the live MySQL and writing a scratch Postgres database. Unpinned source rows only cost exact row counts, which is fine for timing. Drop the scratch database straight after (see finding 10).

## 2. The rollback row does not roll back three apps (blocker)

**What breaks.** The plan's rollback is "revert the commit, unset READ ONLY, apply". Three apps keep their database settings in files on their own volumes, and the revert does not touch those files:

| App | File that stays on Postgres | Result of a plain revert |
|---|---|---|
| Nextcloud | config.php, written by `convert-type` | the hook writes the MySQL password into `dbpassword`, `dbtype` stays `pgsql`, login fails, outage [inferred] |
| Forgejo | `/data/gitea/conf/app.ini`: the entrypoint writes every `FORGEJO__*` env var into it, and the values stay after the env var goes | Forgejo stays on Postgres |
| FreshRSS | `data/config.php`, written by the new init container | FreshRSS stays on Postgres; the research says so (small-apps note, FreshRSS section 5) |

**Evidence.** Forgejo [measured]: `app.ini` lines 41 to 43 hold `MAX_OPEN_CONNS = 25`, `MAX_IDLE_CONNS = 10`, `CONN_MAX_LIFETIME = 3600s`. Those come only from env (`stacks/forgejo/main.tf:320-330`; the original app.ini set no `MAX_OPEN_CONNS`, per the comment at `main.tf:303`). So `DB_TYPE = postgres` will persist the same way.

**Fix.** One rollback recipe per app, rehearsed once on a small app. Forgejo: roll back by setting the env vars to explicit MySQL values (`DB_TYPE=mysql`, `HOST=mysql.dbaas:3306`, `NAME`, `USER`, `PASSWD` from `secret/viktor#mysql_forgejo_password`), not by removing them; take a copy of `app.ini` before cutover. Nextcloud: the research's five steps (restore `config.php.pre-pg-<date>`, then `files:scan --all`). FreshRSS: the init container writes the MySQL values back.

## 3. Step 0 is a cluster-wide write outage (must-fix)

**What breaks.** The plan lists step 0 as "none (switchover)". `pg-cluster-v18` runs `primaryUpdateMethod: restart` [measured on the live Cluster], so CNPG restarts the replica and then restarts the primary in place. `shared_buffers`, `max_connections` and the memory limit all need that restart. Every database on the cluster loses writes for the restart, about 60 of them, Authentik (sign-in for everything), `terraform_state`, Woodpecker and Cloud among them.

**Evidence.** Memory #19185: the `max_connections` 300 to 350 change on 2026-12-02 restarted the primary in place, "healthy by 02:28, ~4 min". Memory #19161: "1-3.5 min without writes for every app". The plan's own contingency (`shared_buffers` 3 GB after a week) is a second such restart, also missing from the outage table.

**Fix.** Put step 0 in a night window as a 1 to 4 minute outage of all Postgres apps, Viktor's call as on 2026-12-02. Settle the final `shared_buffers` now (finding 4) so there is one restart, not two. If a shorter cut matters, set `primaryUpdateMethod: switchover` for this change; that still drops every connection, and the 60/40/10 s primary lease means up to 10 s before the new primary takes over.

## 4. Postgres memory: +512 MiB is not enough, and the gate is wrong (must-fix)

**What breaks.** Live state of the primary `pg-cluster-v18-2` [measured, cgroup `memory.stat`]:

| | Now | After step 0 and the moves [inferred] |
|---|---|---|
| limit | 5368709120 (5 GiB) | 6 GiB (6.44 GB) |
| `memory.current` | 5365743616, at the limit | at the limit |
| shmem | 2.27 GB (`shared_buffers` 2 GB) | ~2.75 GB (2.5 GB) |
| anon | 1.56 GB for 302 backends, 5.2 MiB each | ~1.95 GB with the 75 new role-limit slots |
| page cache left | ~1.5 GB | ~1.7 GB |

`shared_buffers` is fully used: `dawarich` holds 153,928 buffers (1,203 MB, 58.7%), and client backends evicted 4.9 M buffers in the 5.4 h since the 07:53 restart, about 250 a second [measured, `pg_buffercache` and `pg_stat_io`]. Step 0 adds about 0.7 GB of cache in total (0.5 GB buffers, 0.2 GB page cache). Nextcloud brings an `oc_filecache` of 1.3 to 1.8 GB in Postgres, and the media timeline query reads about 780 k of its rows a call (research, section 5). The cache per tenant gets smaller, not larger.

The gate "if the hit ratio for `nextcloud` is below 99%, raise `shared_buffers` to 3 GB" trips by construction. `pg_stat_database` counts a page served from the OS page cache as a read. Today [measured]: dawarich 89.5%, wrongmove 96.8%, tv 98.7%, authentik 98.7%; only claude_memory and basket are above 99%. The 3 GB fallback at a 6 GiB limit leaves about 1.2 GB of page cache, so it moves cache from one layer to the other and costs another cluster restart.

Volume [sourced: `docs/architecture/storage.md:44`]: both Postgres instances and MySQL sit on one RAID1 of two 10K SAS disks with about 65,400 power-on hours each, so cache misses go to the same two spindles.

**Fix.** Measure before the cutover, not a week after: run the media timeline query with `EXPLAIN (ANALYZE, BUFFERS)` on the rehearsal copy in Postgres, cold and warm, and set a threshold against MySQL's 20 s. Then size once in step 0. My recommendation: `shared_buffers` 3 GB, limit 7Gi, request about 4352Mi. node4 has 3.5 GiB of free requests and node2 about 6 GiB [measured: 28,536 Mi and 26,031 Mi requested of ~31.2 GiB].

## 5. Nextcloud's connection limit is below its worker count (must-fix)

**What breaks.** The plan gives Nextcloud a role limit of 20. Apache runs `MaxRequestWorkers 30` (`stacks/nextcloud/main.tf:218`), plus the cron container and any `occ` run. Nextcloud opens one connection per request: the MySQL user `nextcloud` made 2,143 connections in 5.4 h and held 0 at the time of reading [measured, `performance_schema.users`]. Past 20 concurrent requests Postgres answers `too many connections for role "nextcloud"` and the client gets a 500, for example during an iOS photo backup burst. The research recommended 32.

**Other limits** [measured, `stacks/url/main.tf:269-275`]: Shlink runs 4 web and 2 task RoadRunner workers, 6 against a limit of 5. It held 0 connections between requests today, so it is likely fine, but the research's 8 costs nothing. Grafana's limit equals its pool (5), which leaves no slot for a CLI run; give it 8.

**Fix.** Nextcloud 32, or `MaxRequestWorkers` 18 with a reason. Shlink 8, Grafana 8.

## 6. Collision with the audit's phase 4 (must-fix)

**What breaks, part 1: the budget.** `docs/agents/databases.md` (connection ceiling section, updated in 4e45be5df today) already puts the table 78 over Cloud's `POSTGRES_CONNECTION_CEILING` of 68. This plan adds 75 slots of role limits (20 + 30 + 5 x 5) against 50 new slots, so the table goes about 103 over. Live: 302 client backends at 13:17 [measured]. Phase 4 of `docs/plans/2026-12-26-infra-audit-followups.md` (branch `wizard/infra-audit-followups`, commit 460e15f26) decides whether to build a pooler from "free Postgres slots at the 7-day peak", target at least 60. Raising `max_connections` and moving seven apps in that same week changes both sides of that measure.

**What breaks, part 2: the apply.** The Cluster is applied by `null_resource.pg_cluster_v18` as a `kubectl apply` of the whole spec from a heredoc (`stacks/dbaas/modules/dbaas/main.tf:1555-1740`). Phase 4's TCP keepalives are Postgres parameters in the same heredoc. Whichever session applies last sets every parameter. A keepalive apply from a checkout without step 0 puts `max_connections` back to 350, `shared_buffers` to 2 GB and the limit to 5Gi, restarts the cluster again, and leaves the new apps' roles with less room than the plan assumed.

**Fix.** Agree with the phase 4 session to land step 0 and the keepalives in one commit and one restart. `presence claim stack:dbaas` for the duration. Re-baseline the budget table in that commit, and give phase 4 the expected draw of the seven apps so it can subtract it.

## 7. The 7-day rollback loses data, some of it silently (must-fix)

**What breaks.** After the switch, writes go only to Postgres. A rollback within 7 days returns each app to its MySQL state at cutover, so "Data kept: all" is true for the forward path only. Per app:

| App | Lost on rollback |
|---|---|
| Forgejo | issues, comments, PRs, action runs; npm package versions (the blobs stay on the volume, the rows go, so GHA builds pinned to a new `@viktorbarzin/*` version fail; the newest was published 2026-12-23); access tokens and OAuth grants, so Woodpecker sign-in breaks [inferred from memory #15635]; `branch` rows need `doctor check --all --fix` |
| Nextcloud | calendar and contact edits, shares, comments; files uploaded on Postgres need `files:scan --all` over about 2.1 M NFS entries. CalDAV and CardDAV sync tokens go backwards: a phone holding a Postgres-era token above MySQL's `synctoken` gets an empty change set, so it neither sends nor receives the missing changes [inferred from the sync-collection logic, untested] |
| Speedtest, Shlink, FreshRSS | results, visits, fetched articles since cutover |
| Grafana | nothing extra; it starts fresh either way |

**Character data** holds up [measured]: no NUL bytes in Forgejo `hook_task`, `issue`, `comment`, `action`, Shlink `visits`, Roundcube `users.preferences`, or Nextcloud calendar, card, property and non-dav activity columns; no `\u0000` in speedtest JSON; `sql_mode` includes `NO_ZERO_DATE`; Roundcube's oldest date is 2025-10-18; Shlink's `short_code` is `utf8mb4_bin` and has 0 case-insensitive duplicates; Nextcloud is `utf8mb4_bin`; unsigned bigints are far below 2^63. A trap for whoever re-runs this: `INSTR(col, CHAR(0))` matches every row under the `0900_ai_ci` and `unicode_ci` collations (it returned 207,807 for Shlink visits); compare as binary, `LOCATE(x'00', CAST(col AS BINARY))`.

**Fix.** Give each app a rollback horizon, for example Forgejo 2 h and Nextcloud 24 h, after which the plan forward-fixes. Keep the READ ONLY schema for 7 days as an archive, not as a rollback promise. Add the Nextcloud loss of the 36 rows in disabled apps' tables (circles, onlyoffice) to "Data kept".

## 8. pgferry as written (must-fix)

**What breaks.** GitHub API [measured, 2 requests]: `Limetric/pgferry` was created 2026-02-22, has 19 stars and 1 fork, and the v6.1.0 release ships 6 bare binaries with no checksum file, signature or attestation. The plan runs it with the CNPG `postgres` superuser, which `data_only` needs for `ALTER TABLE ... DISABLE TRIGGER ALL` (small-apps research). That superuser reaches every database on the cluster. The run goes through `kubectl port-forward` on the shared devvm, where the forwarded port listens on 127.0.0.1 for every local user, and a long COPY through a port-forward can drop.

Correctness [sourced: pgferry `migration-pipeline.md`]: `data_only` disables all triggers, foreign-key triggers included, so the COPY runs with no FK check; re-enabling does not validate the loaded rows. If the process dies between disable and re-enable, the tables keep their FK checks off and nothing reports it.

**Fix.** The three pgferry apps hold about 50 MB (Shlink 25, speedtest 23, Roundcube 2 [measured]). Load them as each app's owner role, in FK order, with a short reviewed script: DuckDB with its `mysql` and `postgres` extensions, or `mysql --batch` into `psql \copy`. No superuser is needed when parents load before children. If FK order is awkward, `GRANT SET ON PARAMETER session_replication_role TO <app role>` (Postgres 15+) for the window, revoked after. If pgferry stays: build it from source at a pinned commit after reading it, run it as an in-cluster Job instead of through port-forwards, keep its config at mode 600, and after every run check that `SELECT tgrelid::regclass FROM pg_trigger WHERE tgenabled = 'D'` returns nothing and that an orphan query per FK returns 0.

## 9. Forgejo's cutover cannot land the normal way (must-fix)

**What breaks.** While Forgejo is down there is no `git push` to the canonical remote, no Woodpecker, and no `homelab work land`. The plan's "Switch: Terraform points the app at Postgres; apply; commit" and its rollback both assume the usual path. No stack depends on Forgejo for module sources [measured: no `git::` sources], so a local apply works.

**Fix.** Write it in: apply `stacks/forgejo` locally from the unlocked main checkout (`head -c 9 config.tfvars` is not `GITCRYPT`), push the commit once Forgejo answers, and the same for a rollback. Expect `forgejo-integrity-probe` (every 30 min) to alert.

## 10. Disk and WAL (must-fix, a preflight)

**Live** [measured]: both instances 57 GB with 11 GB free (81 to 82%), `pg_wal` 2.4 to 2.5 GB, one active physical HA slot with 0 bytes retained, replica async with about 21 ms lag, `max_slot_wal_keep_size = -1`, `max_wal_size` 4 GB, `wal_keep_size` 2 GB. Normal WAL is about 265 MB an hour (1,431 MB since 07:53). The autoresizer polls Prometheus every 10 minutes (`--interval=10m`), acts at 10% free (51.3 GB used) and adds 20%; it has grown these PVCs before (40Gi to 58Gi, `pre_capacity_bytes` annotation), and the storage class allows expansion.

**Expected case** [inferred]: the pruned Nextcloud copy adds 1.5 to 2.5 GB of tables and indexes and lifts `pg_wal` toward 4 to 6 GB, so use peaks at about 52 to 54 GB. That crosses the autoresizer threshold, which then has 10 to 20 minutes to act with 3 to 5 GB still free. It holds.

**Worst case.** No pruning (3.5 to 5 GB of data), the rehearsal copy still in place, and the replica down for part of the copy so the slot keeps all WAL: that passes 57 GB on the primary. A full primary disk stops every database on the cluster.

**Fix.** Preflight before the rehearsal and before the cutover: at least 12 GB free on both instances, replica streaming, autoresizer pod healthy. Drop the rehearsal database as soon as it is measured. Abort the copy if replica lag passes 1 GB. Consider `max_slot_wal_keep_size` (for example 10GB) in the same step-0 restart; memory #15688 recommended it before any logical slot.

## 11. Downtime numbers (nice)

**Nextcloud.** Re-derived [inferred]: pruned rows are about 2.6 M (filecache 2.11 M, job_runs about 0.35 M and growing about 4.4 k a day, calendarchanges about 75 k after the 7-day retention, the rest under 0.1 M). One row costs a Doctrine prepare and execute, so two round trips, plus an insert into a table with about a dozen indexes, two of them on random hashes: about 0.7 to 2 ms, so 500 to 1,400 rows a second, 31 to 87 minutes of copy, and 46 minutes to 1 h 50 with the fixed steps. The replica is async [measured: `synchronous_standby_names` empty, `sync_state` async], so it does not slow the copy. The plan's 1 h 10 to 2 h 30 is credible on three conditions the plan does not state:

- the pruning runs days before, in batches (a single `DELETE` of 2.89 M rows and 1.7 GB on the live MySQL holds locks on `oc_activity` for a long time);
- the window avoids Tuesday 10:00 to 11:00 UTC and the nightly chain, which started the dumps at about 00:00 UTC (it ran late today, 09:46 and 10:26);
- the run does not fail: `convert-type` has no resume, so a failure late in the run doubles the outage.

**Forgejo.** 277 MB and about 113 k rows [measured]. The PERC is write-back (`storage.md:44`), so per-statement commits are cheap, and 20 to 30 minutes holds. Load with `psql -1 -v ON_ERROR_STOP=1` so a failure leaves an empty target for a clean retry.

## 12. READ ONLY and the copy tools (nice)

`convert-type` boots Nextcloud through `occ`, and `forgejo dump` starts Forgejo's database engine. If either writes on start (app config, version rows), it fails against a READ ONLY schema in the middle of the window [inferred, untested]. Set READ ONLY on the rehearsal source for Nextcloud's scratch run; for Forgejo, write the fallback (unset READ ONLY and dump with the app scaled to 0, which pins the data anyway).

## 13. Weekly rotation restarts (nice)

Postgres has no dual password, so each Tuesday rotation restarts each app that reads the password at start: Forgejo (Recreate, about 80 s of git, CI and npm outage at 10:09), Speedtest, Shlink, Roundcube, Grafana and FreshRSS. Nextcloud's option C avoids the restart but has a gap of up to about a minute until the kubelet refreshes the mounted file. None of this is in the outage table. Decide per app; Forgejo is the one that matters.

## 14. Where the memory saving is (nice)

MySQL holds 3.19 GB anon with a 2.04 GiB pool [measured]; about 1.1 GB is outside the pool, so at 256 MB of pool expect about 0.8 to 1.2 GB, above the planned 768Mi request (the plan's "7-day peak plus 20%" rule fixes that). Both Postgres instances sit at their limit with page cache today, so +1 GiB of limit each fills too. Real RAM: MySQL -2 GB, Postgres +2 GB. The plan's 2.3 GiB saving is in requests, which is what scheduling uses, so it is real for N-1 headroom, but it arrives only at step 8, weeks after step 0 adds 1 GiB of requests.

## 15. Cloud D5 (nice)

`~/code/cloud/docs/build/full-migration/decisions.md` D5: "Platform services stay in infra ... Small third-party apps move (homebox, bambuddy, listmonk, apprise)." FreshRSS, Shlink and Speedtest fit that description, so they would move MySQL to infra Postgres and later to a Cloud Project. Ask Viktor whether they go straight to Cloud.

## 16. What the small apps prove (nice)

Roundcube, Speedtest and Shlink prove the Terraform, Vault static role, ExternalSecret and Reloader pattern. They do not prove `convert-type` or `forgejo dump`, which only their own rehearsals can. The order is still right; the plan should not count the small apps as evidence for the big two.

## Where the plan holds up

- Tables land in `public`: `app_databases` creates no schema [measured: `app_databases.tf` provisioner], and no schema named `nextcloud` would catch the cluster's `search_path = "$user", public`. Nextcloud's sequence bug #67495 does not apply.
- Character sets, NUL bytes, zero dates, JSON, collations and unsigned integers: see finding 7.
- Node requests fit the +512 MiB per instance (node4 89%, node2 81% of allocatable requested).
- Disk holds in the expected case; Forgejo's downtime estimate holds; Nextcloud's holds with the conditions in finding 11.
- The nightly dumps run: `mysql-backup` and `postgresql-backup` are suspended CronJobs by design and the Proxmox host's nightly chain starts them; both succeeded today.
- Grafana's fresh start with the 9 items moved into code first is the right call.
