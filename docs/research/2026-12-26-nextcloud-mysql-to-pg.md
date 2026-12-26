# Nextcloud: moving from the shared MySQL to the shared Postgres

Research for the MySQL retirement plan, 2026-12-26. Read-only: nothing on the
live systems, in Terraform, in Vault or in git was changed.

Tags: **[measured]** read on the live cluster on 2026-12-26 between 12:20 and
13:15 UTC; **[sourced]** read in upstream code, docs or issues (links at the
end); **[inferred]** my reasoning from those, not tested.

Live state at the time [measured]: Nextcloud 35.0.3.2 (`occ status`), PHP
8.5.13 with `pdo_pgsql` loaded, one pod `nextcloud-cbfd95f56-rn672` (containers
`nextcloud` and `nextcloud-cron`, Recreate strategy) on k8s-node2; MySQL
26.10.0 on k8s-node5, up 5.2 h; Postgres primary `pg-cluster-v18-2` on
k8s-node4.

## Summary

- The supported path is `occ db:convert-type pgsql`. It works from this MySQL
  because it reads the source through Nextcloud's own running connection, and
  NC 35 supports Postgres 14 to 18. It has no blocker here.
- 99% of `oc_activity` (2.89 M of 2.91 M rows) is calendar churn from the
  Google Calendar import and from three deleted calendars. Pruning it, and
  shortening sync-token retention, cuts the rows to copy from about 6.0 M to
  about 2.6 M.
- Downtime estimate: **1 h 10 m to 2 h 30 m with pruning, 2 h 20 m to 5 h 30 m
  without** [inferred]. A rehearsal against a restored copy would fix the real
  number.
- Main trap: the config.php password-sync hook reads `MYSQL_PASSWORD`. After
  the switch the chart sets `POSTGRES_PASSWORD`, so the hook would skip, and
  the first Tuesday rotation would take Nextcloud down.
- Postgres has 11 GB free on its volume. Nextcloud's hot set is about
  0.6 to 0.9 GB, against a `shared_buffers` that dawarich already fills.

## 1. Migration path: `occ db:convert-type`

### What the command does in NC 35.0.3

I read `core/Command/Db/ConvertType.php` in the running image (471 lines)
[measured]:

1. `readPassword`. The help text says the password comes from `--password`,
   or from stdin, or from a prompt. Stdin keeps it out of the process list.
2. The source is `Server::get(Connection::class)`, the connection Nextcloud
   already uses. It does not open a new MySQL login, so MySQL 26's
   `caching_sha2_password` plugin is no concern: the live app already
   authenticates with it (`mysql.user`: `nextcloud@%`, `caching_sha2_password`)
   [measured].
3. `--clear-schema` drops every `oc_` table in the target first. Use it on
   every re-run after a failure.
4. `createSchema` runs each enabled app's migrations on the target up to the
   source's current migration, so the target gets the NC 35 schema with its
   indexes from Nextcloud, not a translated MySQL schema. `--all-apps` uses
   every app in the app folders, disabled ones included.
5. Tables in the source that the target does not have are listed. With `-n`
   the command continues without asking.
6. `convertDB` sets `maintenance => true` in config.php, copies every table,
   then for `pgsql` runs `PgSqlTools::resynchronizeDatabaseSequences`, then
   `saveDBInfo` writes `dbtype`, `dbname`, `dbhost`, `dbuser` and `dbpassword`
   into config.php, and turns maintenance off. If an exception is thrown,
   maintenance goes off and config.php keeps the MySQL settings, so the app
   comes back on MySQL.
7. `copyTable`: `SELECT *` ordered by primary key, `LIMIT chunk OFFSET n`
   (default chunk 1000), one transaction per chunk on the target, and **one
   `INSERT` statement per row**. This per-row round trip sets the speed.

The command does not write to the source database [inferred from the code
above: it only reads `oc_migrations` and table data from it].

### Postgres 18 support

- NC 35's own setup check (`apps/settings/lib/SetupChecks/SupportedDatabase.php`
  in the image) has `MIN_POSTGRES = 14`, `MAX_POSTGRES = 18` [measured].
- The same file has `MAX_MYSQL = 9.7`, so the current MySQL 26.10.0 is already
  outside Nextcloud's supported range and earns a setup warning [measured].
- The admin manual's system requirements on master list PostgreSQL 15, 16, 17,
  18 (recommended) and 19 [sourced].

### Known issues and how each applies here

| issue | applies? |
|---|---|
| Sequences are not resynchronised when the tables are in a schema other than `public` (server #67495, open, unfixed, also #56128, #36789). Every sequence stays at 1 and the first insert fails with a duplicate key. | Not if the database is set up the usual way [inferred]: `app_databases` creates database `nextcloud` owned by role `nextcloud`, tables land in `public`, and no `search_path` is set. Do not use the `nextcloud_todos` pattern (own schema and `search_path`). Check afterwards that each `oc_*_id_seq` is at or above `MAX(id)`. |
| `syntax error at or near ")"` in `SELECT setval('nextcloud.oc_..._seq', (SELECT MAX() FROM ))` (server #58063, NC 32). Closed after the reporter set up schema and privileges as the manual says. | Same cause as the row above; same answer [sourced]. |
| Very slow copy: about 110 to 220 rows/s at the default chunk size, about 840 rows/s at `--chunk-size 10000` (forum thread 171377, NC 27, PG 15, a 219 M row filecache). | Yes. Use `--chunk-size 10000`. See section 4. |
| `value too long for type character varying(250)` on `oc_filecache.name` (server #22882, 2020). | No [measured]: the longest name is 195 characters. No name holds a NUL byte, which Postgres would refuse. |
| `oc_properties.propertyvalue` had the wrong column type after a MySQL to pgsql conversion (server #37754, 2023). | Unknown. `occ db:schema:check` (new in this version) after the copy shows any column that differs from what NC 35 expects. |
| Collation duplicates (Postgres to MySQL direction, forum 207552). | No [inferred]: every Nextcloud table here is `utf8mb4_bin` [measured], already byte-exact like Postgres, so no unique key can collide in Postgres that did not collide in MySQL. |

### `--all-apps`: leave it off

Seven apps are installed but disabled: circles, contactsinteraction,
onlyoffice, photos, richdocuments, richdocumentscode, twofactor_totp
[measured]. Their tables hold 36 rows in total: 4 each in three `oc_circles_*`
tables and 24 in `oc_onlyoffice_filekey` (estimates) [measured]. Without
`--all-apps` those tables are not copied. With it, the command loads every app
folder, and `custom_apps/richdocumentscode` has no `appinfo/info.xml`
[measured], which I expect to break the run [inferred]. Copy without
`--all-apps` and accept the loss of those rows; an app enabled later creates
its tables again through its migrations [inferred].

### Command shape

```sh
# inside the nextcloud container, as www-data, after maintenance is on
printf '%s' "$POSTGRES_PASSWORD_FOR_RUN" | php occ db:convert-type -n \
  --clear-schema --chunk-size 10000 --port 5432 \
  pgsql nextcloud pg-cluster-rw.dbaas.svc.cluster.local nextcloud
```

Run it detached (`setsid nohup ... > /var/www/html/data/convert-<ts>.log`) or
as a one-off Job on the same image and PVC. A `kubectl exec` session that drops
after an hour would kill the run [inferred].

## 2. Table sizes and what can be pruned first

### The 15 largest tables

From `information_schema.tables` (size; rows are InnoDB estimates) and
`COUNT(*)` where shown [measured]. The schema is 158 tables, 3,460 MB.

| table | rows | data MB | index MB | total MB |
|---|---:|---:|---:|---:|
| oc_activity | 2,907,502 (exact) | 1,319 | 386 | 1,705 |
| oc_filecache | 2,113,219 (exact) | 513 | 1,108 | 1,621 |
| oc_calendarchanges | 581,258 (exact) | 54 | 19 | 73 |
| oc_job_runs | 331,177 (exact) | 18 | 6 | 24 |
| oc_calendarobjects_props | 17,339 | 3 | 7 | 9 |
| oc_previews | 19,537 | 4 | 3 | 7 |
| oc_calendarobjects | 4,262 | 6 | 1 | 7 |
| oc_filecache_extended | 15,356 | 2 | 1 | 2 |
| oc_cards | 153 | 2 | 0 | 2 |
| oc_files_metadata | 2,900 | 2 | 0 | 2 |
| oc_files_versions | 5,474 | 1 | 0 | 1 |
| oc_files_metadata_index | 3,000 | 0 | 0 | 1 |
| oc_cards_properties | 745 | 0 | 0 | 0 |
| oc_share | 170 | 0 | 0 | 0 |
| oc_calendar_reminders | 369 | 0 | 0 | 0 |

All rows together: about 6.0 M (5.46 M by the estimates, about 5.93 M for the
four exact tables) [measured].

### oc_activity: prune, low cost

- 2,891,036 of 2,907,502 rows are `app=dav, type=calendar_event`, and almost
  all are `object_add_event_self` (1,446,047) or `object_delete_event_self`
  (1,443,963) for user admin [measured]. That is a delete-and-re-add on every
  sync.
- By calendar [measured]: calendar 45 "vbarzin@abv.bg (Google Calendar
  import)" 894,012; 44 "ancaelena98@gmail.com (Google Calendar import)"
  506,423; 46 "Formula 1 (Google Calendar import)" 333,629; and calendars 29,
  34 and 28, which no longer exist, 802,026 + 186,523 + 162,773 = 1,151,322.
  The import calendars come from the `google_synchronization` app.
- By month [measured]: about 830 to 860 k a month July to September 2026,
  327 k in October, then 214 in November and 513 in December. The churn has
  stopped writing activity rows; this is a backlog.
- `activity_expire_days` is not set, so the default 365 applies [measured,
  default sourced], and `ExpireActivities` last ran 2026-12-25 15:47
  [measured]. Without action the backlog stays until July to October 2027.
- `oc_activity_mq` (queued email digests) is empty [measured].
- **Cost of pruning**: the admin's activity stream loses these "you created /
  deleted event X" entries. No feature reads them back [inferred].
- **How**: either set `activity_expire_days` to a short value and let the
  daily job run, or a targeted
  `DELETE FROM oc_activity WHERE app='dav' AND type='calendar_event' AND object_id IN (28,29,34,44,45,46)`
  on MySQL before the window. Either is a write to the live MySQL and belongs
  in the plan, not this research. Saves about 2.89 M rows and 1.7 GB.

### oc_calendarchanges: shorten retention, low cost

- 503,294 rows for calendar 8 and 38,774 each for calendars 6 and 7, all
  `calendartype=1`, which is subscriptions [measured]. Subscription 8 is
  `https://tripit.viktorbarzin.me/api/calendar/...` with refresh `PT1H`;
  6 and 7 are Google iCal feeds [measured]. Calendar 8's rows run from
  2026-10-27 onwards, about 8,400 a day, so about 350 changes an hour, which
  matches one rewrite of the whole feed on every hourly refresh [inferred].
- `PruneOutdatedSyncTokensJob` deletes rows that are both outside the last
  `totalNumberOfSyncTokensToKeep` (default 10,000) ids and older than
  `syncTokensRetentionDays` (default 60, minimum 7) [sourced: the code in the
  image]. Neither is set here [measured], so 60 days of churn stays.
- **Cost of pruning**: a client that holds a sync token older than the cut does
  one full resync of that calendar [sourced: calendar admin docs, "Sync
  tokens"]. `occ config:app:set dav syncTokensRetentionDays --value=7`, then
  run the job; about 75 k rows would remain [inferred].
- The churn itself continues on Postgres after the move. A stable feed from
  tripit, or a longer refresh, would remove that load at the source; out of
  scope here.

### oc_filecache: copy it, do not truncate

- 2,088,406 of 2,113,219 rows belong to the three local external storages:
  `/mnt/pve-nfs/` 1,654,804, `/mnt/pve-nfs-ssd/` 323,331,
  `/mnt/pve-nfs/anca-elements/` 110,271 [measured].
- No share, no `oc_files_metadata` row and no favourite points at those
  storages; 19,125 `oc_previews` rows do [measured].
- Truncating them would force a rescan of about 2.09 M NFS entries, give every
  file a new fileid, orphan the 19 k preview rows and their files, and leave the
  iOS app's media timeline incomplete until the scan ends [inferred]. Copying
  them costs about 40 minutes at 840 rows/s [inferred]. Copy.
- fileid is already `bigint` on MySQL (max 2,254,064) [measured], and the
  Postgres schema is created by NC 35's migrations, so
  `db:convert-filecache-bigint` should report nothing to do [inferred].

### Others

- `oc_job_runs` (331 k rows, a core table new since the 2026-10-15 MySQL
  move): I did not confirm what reads it or whether Nextcloud prunes it. Copy
  it; 331 k rows is about 7 minutes [inferred].
- `oc_previews`, calendar objects and cards are small; copy.

## 3. How database settings reach Nextcloud, and what changes

### Today

| layer | what it holds | source |
|---|---|---|
| `config/config.php` on PVC `nextcloud-data-encrypted` | `dbtype=mysql`, `dbhost=mysql.dbaas.svc.cluster.local`, `dbname=nextcloud`, `dbuser=nextcloud`, `dbpassword` | [measured] via `occ config:system:get`; no `dbtableprefix`, `dbport` or `dbdriveroptions` set, so the prefix is the default `oc_` |
| Helm `externalDatabase` (`stacks/nextcloud/chart_values.yaml`) | `type: mysql`, `host: ${mysql_host}`, `existingSecret nextcloud-db-creds` | becomes env `MYSQL_HOST`, `MYSQL_DATABASE`, `MYSQL_USER`, `MYSQL_PASSWORD` [measured on the Deployment]. The image's entrypoint reads them only on first install [sourced: `/entrypoint.sh`, memory #546] |
| `nextcloud.configs.zzz-mysql.config.php` | `mysql.utf8mb4 => true` | chart_values.yaml |
| ExternalSecret `nextcloud-db-creds` (`stacks/nextcloud/main.tf`, `db_external_secret`) | `DB_PASSWORD` from `static-creds/mysql-nextcloud`, `db-username = nextcloud` | Vault static role `mysql-nextcloud` in `stacks/vault/main.tf`, Tuesday 10:14, `RETAIN CURRENT PASSWORD` |
| Hook ConfigMap `nextcloud-db-password-sync` (`main.tf` around line 398) | `before-starting` hook: if `$MYSQL_PASSWORD` differs from `dbpassword` in config.php, a PHP regex rewrites it | runs on every container start |
| Pod annotations | `secret.reloader.stakater.com/reload: nextcloud-db-creds,nextcloud-redis`; `dependency.kyverno.io/wait-for: "mysql.dbaas:3306,redis-master.redis:6379"` (chart_values.yaml line 171) | [measured] |

The MySQL user `nextcloud` is not declared in `stacks/dbaas` [measured: no
match]; it predates the Terraform users.

### What changes

| file | change |
|---|---|
| `stacks/dbaas/modules/dbaas/app_databases.tf` | add `nextcloud = { connection_limit = 32 }`. Apache `MaxRequestWorkers` is 30 (`main.tf` line 218) plus the cron container. Today the MySQL user shows 0 current connections and 2,113 in 5.2 h [measured]. The limit counts against the tight connection budget in `docs/agents/databases.md`. No role or database named `nextcloud` exists on Postgres today [measured]. |
| `stacks/vault/app_db_roles.tf` | `nextcloud = { username = "nextcloud", rotation_schedule = "14 10 * * TUE", rotation_window = 3600 }`, taking over the 10:14 slot when `mysql-nextcloud` goes. |
| `stacks/nextcloud/main.tf` | `db_external_secret` remoteRef to `static-creds/pg-nextcloud`; variable `postgresql_host` instead of `mysql_host` in the `templatefile` call (`config.tfvars` already defines it); the hook (see below); the upgrade comment at the top (mysqldump and MySQL PVC snapshot become a `pg_dump -Fc` of `nextcloud`). |
| `stacks/nextcloud/chart_values.yaml` | `externalDatabase.type: postgresql` (the chart wants `postgresql`, not `pgsql`; chart 9.4.6 `_helpers.tpl` then sets `POSTGRES_HOST/DB/USER/PASSWORD`) [sourced]; `host: ${postgresql_host}`; delete `zzz-mysql.config.php`; wait-for annotation to `pg-cluster-rw.dbaas:5432,redis-master.redis:6379`. |
| `config.php` on the PVC | written by `convert-type` itself (`saveDBInfo`). No hand edit. |
| `stacks/dbaas/modules/dbaas/main.tf` | the `sort_buffer_size` comment is about Nextcloud's media query; revisit once Nextcloud has left MySQL. |
| After the soak | remove `vault_database_secret_backend_static_role.mysql_nextcloud`, drop the MySQL schema and user. |
| Docs | `docs/agents/databases.md`, `docs/architecture/databases.md`, `docs/agents/service-notes.md`, `.claude/reference/service-catalog.md`, `docs/runbooks/restore-mysql.md` and `mysql-major-upgrade.md` where they name Nextcloud. |

### How the rotating password reaches config.php

The trap [inferred from the code]: the hook tests `$MYSQL_PASSWORD`. With
`type: postgresql` the chart no longer sets that variable, so the hook prints
"MYSQL_PASSWORD not set, skipping" and config.php keeps the password
`convert-type` wrote. MySQL's dual password hides this kind of gap until the
following rotation; Postgres has no dual password
(`docs/runbooks/db-credential-rotation.md`), so Nextcloud would fail at the
first Tuesday rotation after the move.

How Nextcloud reads config [sourced: `lib/private/Config.php` in the image]:
`config.php` is read first, then every `*.config.php` in natural order, each
merged over the last; `NC_<key>` environment variables override all files.
The files are re-read with `opcache_invalidate` on each request.
`writeData` writes the whole merged config back into config.php whenever
Nextcloud saves a setting.

Three ways to get the rotated password in:

| option | restart on rotation? | gap per rotation |
|---|---|---|
| A. Keep the hook; test `POSTGRES_PASSWORD` instead of `MYSQL_PASSWORD`. | yes, Reloader | the pod's startup, about 87 s [measured: the 11:34:36 container start to Ready at 11:36:03] |
| B. Env `NC_dbpassword` from the secret; delete the hook. | yes, Reloader | same as A |
| C. Mount the secret as a file and add `zzz-db.config.php` with `'dbpassword' => trim(file_get_contents('/run/nextcloud-db/password'))`; drop `nextcloud-db-creds` from the Reloader annotation; delete the hook. | no | the kubelet's refresh of the mounted secret after ESO updates it, up to about a minute [inferred]; new requests fail in that time, running ones continue |

I recommend **C**: it matches how ADR-0001 apps read the password (a mounted
file read on each new connection, per the rotation runbook), and a Tuesday
rotation no longer restarts the pod and cuts uploads in flight. B is the
smallest change if a restart is acceptable. Either way, the stale copy that
`writeData` leaves in config.php does no harm, because the later file or env
wins [inferred].

## 4. Downtime estimate and the window

### Throughput

- Published: about 840 rows/s with `--chunk-size 10000`, and 110 to 220
  rows/s at the default chunk size, NC 27 to PG 15, with low CPU on both sides
  [sourced: forum 171377]. A pgloader copy of a 6.4 M row filecache took about
  25 minutes, about 4,300 rows/s [sourced: forum 125284].
- Here: TCP connect from the Nextcloud pod to `pg-cluster-rw` is p50 1.5 ms,
  p90 4.1 ms (50 tries); to MySQL p50 2.3 ms, p90 5.2 ms [measured]. One row
  costs at least one round trip, two with server-side prepares, which
  `pdo_pgsql` uses here because Nextcloud sets no emulation for pgsql
  [sourced: `ConnectionFactory.php` in the image; round-trip count
  inferred]. That gives about 330 to 840 rows/s [inferred].
- The source side: `LIMIT/OFFSET` paging rereads the skipped rows on each
  chunk. With chunk 1000, `oc_activity` alone would walk about 4.2 billion
  rows; with 10,000, about 420 million, which takes minutes [inferred]. Hence
  `--chunk-size 10000`. PHP memory is 512M; 10,000 activity rows are about
  5 MB [inferred].

### Estimate [inferred]

| scenario | rows | copy at 840 rows/s | copy at 330 rows/s | plus fixed steps | total |
|---|---:|---:|---:|---:|---:|
| prune activity and sync tokens first | about 2.6 M | 52 min | 2 h 10 m | 15 to 25 min | **1 h 10 m to 2 h 30 m** |
| copy everything | about 6.0 M | 2 h | 5 h | 15 to 25 min | **2 h 20 m to 5 h 30 m** |

The fixed steps are maintenance on, schema creation, the sequence resync,
the post checks below, the Terraform apply and one pod start (87 s).

A rehearsal pins the real number: restore last night's per-db dump of
`nextcloud` (`/backup/per-db/nextcloud/`) into a scratch MySQL, start a
scratch pod on the same image with a copy of config.php pointed at it, and
run `convert-type` into a scratch Postgres database. `convert-type` puts the
instance it runs from into maintenance mode, so a rehearsal against the live
instance would itself be downtime [sourced: the code].

### Steps in the window

1. Outside Tuesday 10:00 to 11:00 UTC, so no rotation fires mid-copy; a change
   to `nextcloud-db-creds` or `nextcloud-redis` makes Reloader restart the pod
   and kill the run.
2. Suspend CronJob `nextcloud-watchdog`. It clears maintenance mode after 30
   minutes (`MAINT_GRACE_MIN=30`) and can restart the Deployment
   [measured in `main.tf`].
3. `occ maintenance:mode --on`. Copy config.php to
   `config.php.pre-pg-<date>` on the PVC.
4. On MySQL: `ALTER DATABASE nextcloud READ ONLY = 1`. Writes to the schema
   then fail for everyone, root included, and reads continue [sourced: MySQL
   9.7 manual; I did not find the 26 page, the option exists since 8.0.22].
   That pins the source for the copy and for rollback.
5. Run `convert-type` (section 1), detached, logging to the PVC.
6. Apply the Terraform change (section 3) so the pod restarts with Postgres
   env and the new password path.
7. Post checks, then maintenance off, then resume the watchdog.

### What to verify afterwards

| check | expect |
|---|---|
| `occ status`, `occ db:info` | installed, not in maintenance, Postgres 18.6 |
| `occ db:schema:check` | no differences (covers #37754) |
| `occ db:add-missing-indices`, `db:add-missing-columns`, `db:add-missing-primary-keys` | nothing to add |
| `occ db:convert-filecache-bigint` | nothing to convert |
| sequences: for each `oc_*_id_seq`, `last_value >= MAX(id)` | true for every one (guards #67495) |
| row counts per table, MySQL against Postgres | equal, except tables of disabled apps |
| `occ setupchecks` | no database warning (today MySQL 26 is outside the 8.4 to 9.7 range) |
| `occ files:scan --all` | no change in file counts; run in the background after the window |
| web UI login, file listing on the three NFS mounts | works |
| CalDAV and CardDAV on a phone and on a desktop client: create, edit, delete an event and a contact | syncs both ways |
| iOS app: file browse, upload, the Photos media timeline | works; compare its load time with the MySQL baseline of 20 s for the media query |
| the subscriptions (tripit, Google iCal) | refresh within the hour, `oc_calendarchanges` grows |
| the `nextcloud-todos` service, which watches the Personal task list | still sees changes |
| one forced rotation of `pg-nextcloud` | Nextcloud keeps working through it |
| `DbAuthFailuresAfterRotation`, Uptime Kuma `/status.php` | quiet |

## 5. Postgres memory

### What Nextcloud holds in MySQL now

Read once from `information_schema.INNODB_BUFFER_PAGE` [measured]: the pool
is 131,072 pages (2,048 MB), 512 free. Nextcloud holds 116,620 pages,
**1,822 MB, 89% of the pool**: `oc_activity` 1,145 MB, `oc_filecache` 636 MB,
`oc_job_runs` 10 MB, all calendar tables about 13 MB. The next tenant is
forgejo at 44 MB; all other schemas together hold about 226 MB.

That figure overstates Nextcloud's working set. `performance_schema` shows full
scans of `oc_activity` during this uptime: one `SELECT SQL_NO_CACHE * FROM
oc_activity` (dump style, not from me) and my own research queries [measured].
The app's own reads of `oc_activity` are per-user and by time [inferred]. The
real hot set is about `oc_filecache` plus the small calendar tables,
**about 0.65 GB** [inferred].

### What that means for Postgres

- `shared_buffers` is 2 GB and already fully used, mostly by dawarich, whose
  working set alone is above 2 GB (`docs/agents/databases.md`) [sourced].
- In Postgres `oc_filecache` will be roughly 1.3 to 1.8 GB with indexes
  (wider row headers, no index prefix compression) [inferred]. The media
  timeline query reads about 780 k of its rows per call
  (`stacks/dbaas/modules/dbaas/main.tf`) [sourced].
- The primary's pod has a 5Gi limit with about 2.25 GB shmem and 1.06 to 1.27
  GB anon (databases.md), so about 1.5 GB is left for the page cache, where
  Nextcloud's pages would mostly live [inferred]. Expect more disk reads on
  the media timeline than on MySQL, where 636 MB of filecache stays resident.
- One likely gain: on MySQL that query spills 1.8 GB of temp files per call
  because the top-N priority queue is "not applicable" to the join. Postgres
  can bound a Sort under a Limit to a top-N heapsort that keeps only 1000 rows
  in memory [inferred]. Check it with `EXPLAIN (ANALYZE, BUFFERS)` after the
  move.
- Recommendation [inferred]: move with `shared_buffers` unchanged. After a
  week, read `pg_buffercache` grouped by database. If Nextcloud is being
  evicted, lower MySQL's `innodb_buffer_pool_size` from 2 GB to 512 MB (the
  remaining schemas use about 226 MB) and give that memory to Postgres:
  `shared_buffers` 3 GB and the pod limit 6Gi. That costs one rolling restart
  of Postgres and one restart of MySQL.

### Disk and WAL

- The primary's volume is 57 GB with 46 GB used, **11 GB free** (81%)
  [measured]. Postgres databases total 43 GB.
- Nextcloud adds about 1.5 to 2.5 GB pruned, 3.5 to 5 GB unpruned [inferred].
- The copy writes WAL for every row and every index entry, several GB in one
  go [inferred]. CNPG high-availability replication slots are on and
  `max_slot_wal_keep_size` is not set [measured], so if the replica lags, the
  primary keeps all of that WAL. Make sure there is space before the window:
  either pvc-autoresizer grows the volume first, or the volume is expanded.

## 6. Rollback

- `convert-type` never writes to MySQL, and the schema is set `READ ONLY` in
  step 4, so the MySQL copy stays exactly as it was at cutover [inferred from
  the code and the MySQL manual].
- Vault's rotation of `mysql-nextcloud` keeps working: `ALTER USER` writes the
  `mysql` system schema, not `nextcloud` [inferred]. The nightly `mysqldump`
  only reads, so it keeps working too. Keep the role, the user and the schema
  through the soak period.
- **If the copy fails**, `convertDB` turns maintenance off and config.php
  keeps the MySQL settings [sourced: the code]. Set
  `ALTER DATABASE nextcloud READ ONLY = 0`, resume the watchdog, and
  Nextcloud is back on MySQL. Re-run later with `--clear-schema`.
- **If problems appear after the switch**:
  1. maintenance on, watchdog suspended;
  2. revert the Terraform change (chart `type: mysql` and `host`, ExternalSecret
     back to `static-creds/mysql-nextcloud`, the hook), apply;
  3. restore `dbtype`, `dbhost`, `dbname`, `dbuser` from
     `config.php.pre-pg-<date>` (the hook sets `dbpassword` on the next start);
  4. `ALTER DATABASE nextcloud READ ONLY = 0`;
  5. restart, maintenance off, then `occ files:scan --all` so files uploaded
     during the Postgres period get rows again.
- What a rollback loses: database-only changes made while on Postgres
  (calendar events, contacts, shares, comments, settings). Within the first
  hours that is little. After that, the clean way back is a reverse
  `convert-type mysql` [inferred], and the target MySQL 26 is outside NC 35's
  supported range.
- Drop the MySQL schema and the user only after the soak, with a final
  `mysqldump` to the archive path that the 2026-12-26 cleanup used.

## Sources

- Nextcloud 35.0.3 code, read from the running image:
  `core/Command/Db/ConvertType.php`, `lib/private/Config.php`,
  `lib/private/DB/ConnectionFactory.php`, `lib/private/DB/PgSqlTools.php`,
  `apps/settings/lib/SetupChecks/SupportedDatabase.php`,
  `apps/dav/lib/BackgroundJob/PruneOutdatedSyncTokensJob.php`,
  `apps/dav/lib/CalDAV/CalDavBackend.php`, `/entrypoint.sh`.
- Nextcloud admin manual (nextcloud/documentation, via Context7):
  [db_conversion](https://github.com/nextcloud/documentation/blob/master/admin_manual/configuration_database/db_conversion.rst),
  [system_requirements](https://github.com/nextcloud/documentation/blob/master/admin_manual/installation/system_requirements.rst),
  [linux_database_configuration](https://github.com/nextcloud/documentation/blob/master/admin_manual/configuration_database/linux_database_configuration.rst),
  [activity_configuration](https://github.com/nextcloud/documentation/blob/master/admin_manual/configuration_server/activity_configuration.rst),
  [groupware/calendar](https://github.com/nextcloud/documentation/blob/master/admin_manual/groupware/calendar.rst).
- Nextcloud chart 9.4.6, `templates/_helpers.tpl` (pulled with `helm pull`).
- GitHub issues: [#67495](https://github.com/nextcloud/server/issues/67495),
  [#58063](https://github.com/nextcloud/server/issues/58063),
  [#22882](https://github.com/nextcloud/server/issues/22882),
  [#37754](https://github.com/nextcloud/server/issues/37754).
- Forum: [About db:convert-type performance](https://help.nextcloud.com/t/about-db-convert-type-perfomance/171377),
  [Return on experience, MySQL to PostgreSQL](https://help.nextcloud.com/t/return-on-experience-migration-from-mysql-to-postgresql/125284),
  [Postgres to MariaDB duplicates in oc_filecache](https://help.nextcloud.com/t/convert-postgres-to-maria-fails-with-duplicate-entries-in-oc-filecache/207552).
- MySQL 9.7 manual, [ALTER DATABASE](https://dev.mysql.com/doc/refman/9.7/en/alter-database.html).
- This repo: `stacks/nextcloud/{main.tf,chart_values.yaml}`,
  `stacks/vault/{main.tf,app_db_roles.tf}`,
  `stacks/dbaas/modules/dbaas/{main.tf,app_databases.tf}`,
  `docs/agents/databases.md`, `docs/runbooks/db-credential-rotation.md`.
