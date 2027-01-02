---
status: done
plan: true
---

# Seven apps move from MySQL to Postgres, and MySQL shrinks

The shared MySQL reserves 4 GiB of memory, and seven of its nine apps also run on Postgres. After this plan, MySQL keeps only Uptime Kuma and phpIPAM, and the two database servers together reserve 896 MiB less.

<details><summary>Summary</summary>
Postgres gets more cache first. Then each app gets its own Postgres database and a timed practice copy. Then the app stops, its data moves, and it starts on Postgres. A switch is undone only until its checks pass; after that we fix forward.
</details>

## Order

Small apps go first and prove the pattern. Nextcloud goes last, after Postgres has more disk.

| # | App | Copy method | Outage | Lost |
|---|---|---|---|---|
| 0 | Postgres | set `primaryUpdateMethod: switchover`, then one rolling restart: `shared_buffers` 2 to 3 GB, `max_connections` 350 to 400, memory 3328Mi/5Gi to 4352Mi/7Gi | seconds | nothing |
| 1 | Roundcube | Roundcube creates its schema; DuckDB copies the rows; create `rcguard` by hand | 2-5 min | nothing |
| 2 | Speedtest | `artisan migrate`; DuckDB copies the rows; run just after an hourly test | about 5 min | nothing |
| 3 | Shlink | the Shlink installer creates the schema; DuckDB copies the rows, with the 2 API keys | 3-5 min | nothing |
| 4 | FreshRSS | `cli/db-backup.php`; config switch; `cli/db-restore.php` | 5-10 min | nothing |
| 5 | Grafana | the 9 database-only items go into code; Grafana starts fresh on Postgres; force the folder-permission step | 2-5 min | alert history, version history, 9 short links, public dashboard URL |
| 6 | Forgejo | `forgejo migrate` builds the Postgres schema; DuckDB copies the rows; `forgejo doctor check --all`. (`forgejo dump --database postgres` does not load: Forgejo 17 declares foreign keys inside CREATE TABLE and the dump creates tables in alphabetical order.) | about 5 min, measured in practice | nothing |
| 7 | Nextcloud | grow the Postgres volume to 80Gi; prune `oc_activity` and `oc_calendarchanges` in batches first; a stand-in `nextcloud.MD5()` function on MySQL (MySQL 26 removed the builtin, and convert-type runs migration data steps on the source); `occ db:convert-type -n --clear-schema --chunk-size 10000 pgsql`, then `occ maintenance:mode --on` at once. The MySQL schema stays writable, because convert-type writes to it; maintenance mode stops the app's writes. | 1h-2h30 | Activity history |
| 8 | MySQL | buffer pool 2 GB to 256 MB and memory 4Gi/6Gi to 1Gi/2Gi: done 2026-12-26. Schemas, users and Vault roles dropped: done 2026-12-27 (below). Memory request 1Gi to 1152Mi, the peak after the 2026-12-26 restart plus 20%: done 2027-01-02 | seconds | nothing; final dumps archived |

## Steps for each app

The same steps run for every app. Each step has a gate.

| Step | What happens | Gate |
|---|---|---|
| Prepare | apply `dbaas` (database, role, connection limit), then `vault` (static role), then the app stack (ExternalSecret). Move the app's DB settings into Terraform-managed env, still pointing at MySQL | role logs in; app unchanged |
| Practice | copy into the real, empty target database while the app runs on MySQL; time it | row count matches for every table; sequences at max(id) |
| Stop | maintenance mode (Nextcloud, FreshRSS) or scale to 0; save the app's config file; set the MySQL schema `READ ONLY` | only the copy connects as the app user |
| Copy | clear the target; copy again | the Practice gate again; Forgejo also `version` 305 and `forgejo_version` 44 |
| Switch | Terraform points the app at Postgres; apply; commit | pod Ready |
| Verify | a person's check in the app's own UI or client | check passes |
| Undo | before Verify passes only: set the env back to MySQL, restore the saved config file, unset `READ ONLY`, apply | app back on MySQL |

After Verify passes, the MySQL schema stays read-only for 7 days as a data copy. Rolling back then means a reverse copy, not a switch.

## Step 8 clean-up, done 2026-12-27

Viktor brought the drops forward from 2027-01-02. No app connected as any of the seven users, and each app's live config pointed at Postgres.

| What | Result |
|---|---|
| Final dumps | `/srv/nfs/mysql-backup/archive/<schema>_final_2026-12-27.sql.gz` on the PVE host for nextcloud (139 MB), forgejo (24 MB), freshrss (9.7 MB), grafana (2.7 MB), speedtest (1.8 MB), shlink (1.2 MB), roundcubemail (87 KB), resume and technitium (empty). Table counts match the live schemas |
| Dropped | the 7 frozen schemas, plus `resume` and `technitium` (no tables, no user); users forgejo, freshrss, grafana, nextcloud, roundcubemail, shlink, speedtest |
| Terraform | Vault roles `mysql-grafana`, `mysql-nextcloud`, `mysql-shlink`, `mysql-speedtest`; the `mysql_static_user` provisioner in `dbaas` (forgejo, roundcubemail, freshrss); the MySQL ExternalSecrets in `speedtest`, `url`, `forgejo` and `mailserver`, and Forgejo's MySQL branch |
| Host | the `per-db/` folders of all 17 schemas dropped on 2026-12-26 and 2026-12-27: 11.4 GB |
| Undo files | FreshRSS `data/config.php.pre-pg-2026-12-26` and `data/users/viktor/backup.sqlite`; Nextcloud `config/config.php.pre-pg-2026-12-26` and `data/convert-pg-2026-12-26.log` |

MySQL now holds `uptimekuma`, `phpipam` and `verify_probe`. A restore of a dropped schema loads its archive file into MySQL; the apps no longer read MySQL.

## Rules for the outages

| Rule | Why |
|---|---|
| Outages run 07:00 to 23:00 UTC, never Tuesday 10:00 to 11:45 | nightly chain from 00:00, kured 02:00 to 06:00, password rotation on Tuesday |
| One app at a time; take `presence claim postgres:pg-cluster-v18` for step 0 and before each copy | another session tunes Postgres connections |
| Forgejo: apply its switch locally from the main checkout, push afterwards | Forgejo hosts the repo and CI |
| Nextcloud: suspend `nextcloud-watchdog` through Terraform for the window | it turns maintenance mode off after 30 min |
| Before the Nextcloud copy: Postgres free disk at least 3 times the Nextcloud schema size | WAL kept for the replica has no cap |
| DuckDB runs in a short-lived pod in the app's namespace, as the app's own roles, loading tables in foreign-key order | no superuser, no port-forwards |

## Connections and passwords

| App | Role limit | Rotation (Tue) | How the password reaches the app |
|---|---|---|---|
| Nextcloud | 32 | 10:14 | `NC_dbpassword` in `extraEnv` from the Secret, which reaches the web and cron containers; the `MYSQL_PASSWORD` sync hook goes |
| Forgejo | 30 (pool 25) | 10:09 | `FORGEJO__database__*` env from the Secret; restart of about 80 s each Tuesday |
| Grafana | 8 (pool 5) | 10:02 | env from the Secret |
| Shlink | 12 | 10:24 | env from the Secret; reloader restarts it |
| Speedtest | 5 | 10:16 | env from the Secret; reloader restarts it |
| FreshRSS | 5 | 10:11 | init container runs `cli/reconfigure.php` as uid 33 |
| Roundcube | 5 | 10:22 | env from the Secret; reloader restarts it |

Kyverno `wait-for` annotations change from `mysql.dbaas:3306` to `pg-cluster-rw.dbaas:5432`. The new limits add up to 97 against 50 new slots; the 7-day peak is 327 of 347 today, and these apps used at most 28 on MySQL.

## Memory

| | Reserved before | Reserved after |
|---|---|---|
| MySQL | 4096 Mi | 1152 Mi since 2027-01-02 (1024 Mi from 2026-12-26) |
| Postgres, 2 instances | 6656 Mi | 8704 Mi |
| Total | 10752 Mi | 9856 Mi |

Step 8 measured the MySQL peak from the restart at 16:43 UTC on 2026-12-26 to 2027-01-02, not over a plain 7-day window, which still held the old 3.2 GiB working set. The peak was 928 MiB. It held from 20:00 UTC on 2026-12-27, the evening of the final dumps and drops, to a restart on 2026-12-28; the other days peaked at 610-680 MiB. Peak plus 20% is 1114 MiB, so the request went up 128 Mi from the 1Gi set on 2026-12-26.

Real memory use stays about the same: Postgres needs the cache that MySQL gives up. The Nextcloud practice copy also tests the iOS media-timeline query on Postgres.
