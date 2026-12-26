# Moving FreshRSS, speedtest-tracker, Shlink and Roundcube from MySQL to Postgres

Research for the migration plan, 2026-12-26. Read-only: nothing live, in Terraform, in Vault or in git changed.

Source: `mysql-v26-0` in `dbaas` (MySQL 26.10.0). Target: CNPG `pg-cluster-v18` (Postgres 18.6, primary `pg-cluster-v18-2` when measured), reached at `pg-cluster-rw.dbaas.svc.cluster.local`.

Tags: **[measured]** read from the live cluster today, **[sourced]** from official docs, source code or issues (link given), **[inferred]** my reasoning, not checked.

## Summary

| app | official DB-type path | recommended copy | data worth keeping | empty start OK? | downtime |
|---|---|---|---|---|---|
| FreshRSS 1.31.0 | yes: `cli/db-backup.php` then `cli/db-restore.php` | the official path | 14 feeds, 3 categories, 28,950 entries (17 read, 0 starred) | yes, with an OPML export | 5-10 min |
| speedtest-tracker 1.15.3 | no (CSV export only, no importer) | pgferry, data only | 8,091 results, 58 settings, 3 users | no: a year of history and all settings would go | about 5 min |
| Shlink 5.2.1 | yes: `short-url:import shlink`, but no API keys | pgferry, data only; official import as fallback | 21 short URLs, 2 API keys, 103,889 visits | no: public short links would break | 3-5 min of redirect outage |
| Roundcube 1.7.7 | no | pgferry, data only, or start empty | 4 users, 4 identities, 4 collected addresses | yes | 2-5 min |

**One copy tool for every app with no official path: pgferry** (Limetric/pgferry v6.1.0, Apache-2.0, released 2026-07-13 [measured from the GitHub API]). It uses go-sql-driver/mysql v1.10.2 [sourced: [go.mod](https://github.com/Limetric/pgferry/blob/main/go.mod)], which supports `caching_sha2_password` [sourced: [driver README](https://github.com/go-sql-driver/mysql#authentication-plugin-system)]. It has a `data_only` mode for a schema the app created, `truncate_before_copy`, table filters, and it advances sequences after the copy [sourced: [pgferry migration pipeline](https://github.com/limetric/pgferry/blob/main/site/src/content/docs/reference/migration-pipeline.md)]. Not run against these databases; the plan must rehearse it.

**Main risk found:** the Postgres primary had 319 of 350 connections in use (308 idle) [measured]. These four apps add roughly 10-15 [inferred]. See "Blocking or risky" below.

## Facts that apply to all four

- All four MySQL users use `caching_sha2_password` at host `%` [measured: `mysql.user`]. The server offers TLS 1.2/1.3 with its own certificate, `require_secure_transport=OFF`, and `caching_sha2_password_auto_generate_rsa_keys=ON` [measured]. A client that speaks TLS can complete the full `caching_sha2_password` exchange [inferred from how the plugin works: the first login after a server start sends the password over TLS or RSA].
- MySQL `system_time_zone` is UTC and `time_zone` is SYSTEM [measured], so naive `DATETIME` values are UTC. Copying them into `timestamp` or `timestamptz` keeps them correct [inferred].
- None of `freshrss`, `speedtest`, `shlink`, `roundcubemail` exists as a Postgres database yet [measured], so all four names are free for `app_databases`.
- All four images ship `pdo_pgsql` [measured: `php -m` in each running pod].
- At the time of measurement MySQL held 1 connection for speedtest and 0 for shlink, freshrss and roundcubemail [measured: `information_schema.processlist`].

### Copy tools against MySQL 26 with caching_sha2_password

| tool | works with caching_sha2_password? | fits "app makes the schema, copy data only"? | verdict |
|---|---|---|---|
| **pgferry 6.1.0** | yes, go-sql-driver/mysql v1.10.2 lists the plugin [sourced] | yes: `data_only = true`, `truncate_before_copy = true`, `include_tables` / `exclude_tables`, `setval` on sequences found through `pg_get_serial_sequence` or the column's `DEFAULT nextval(...)` [sourced] | **recommended** |
| pgloader 3.6.9 (latest stable) | no. Issue [#782](https://github.com/dimitri/pgloader/issues/782) was closed on 2026-06-21 with the fix only in the v4 rewrite (JDBC) [sourced] | has data-only loading | no |
| pgloader v4 | maintainer says yes, through MySQL Connector/J [sourced: #782] | unknown | no: only a `v4-dev` pre-release JAR, Java 21 [sourced: [releases](https://github.com/dimitri/pgloader/releases)] |
| DuckDB `mysql` + `postgres` extensions | very likely: the extension statically links MariaDB Connector/C 3.4.11 with `CLIENT_PLUGIN_CACHING_SHA2_PASSWORD` built in and OpenSSL [sourced: [vcpkg portfile](https://github.com/duckdb/duckdb-mysql/blob/main/vcpkg_ports/libmariadb/portfile.cmake)]; `ssl_mode` defaults to `preferred` [sourced: [DuckDB MySQL docs](https://duckdb.org/docs/stable/core_extensions/mysql)] | yes, with `INSERT INTO pg.t SELECT * FROM my.t`, but table order, FK triggers and sequence resets are all hand-written SQL [inferred] | workable fallback |
| mysqldump into a throwaway MySQL 8.4 with `mysql_native_password=ON`, then pgloader 3.6.9 | yes, by avoiding the plugin | yes | last resort: two extra hops, and #782 reports pgloader 3.x failures even on 8.4 with native auth [sourced] |

pgferry details that matter here:

- `data_only` runs `ALTER TABLE ... DISABLE TRIGGER ALL` before COPY and checks first that it can [sourced: pgferry docs]. On a table with foreign keys that needs a **superuser** [sourced: [Postgres 18 ALTER TABLE](https://www.postgresql.org/docs/18/sql-altertable.html)]. Shlink, speedtest-tracker and Roundcube have foreign keys, so the target DSN must be the `postgres` superuser, not the app role.
- Type mapping is global per run. `tinyint1_as_boolean` must be **true** for Shlink and speedtest-tracker (Doctrine and Laravel make `boolean` columns in Postgres) and **false** for Roundcube (its Postgres schema uses `smallint` for `del`, `standard`, `html_signature`, `is_html`, `valid`) [measured: MySQL `tinyint(1)` columns listed below; inferred: target types from each app's schema]. If a type still mismatches, I expect pgx to refuse to encode it and fail the run rather than write bad values [inferred]; the rehearsal settles it.
- No container image is published; install options are Homebrew, a release binary, or `go build` [sourced: [README](https://github.com/Limetric/pgferry)]. A release binary in a user's own directory on the devvm, with `kubectl port-forward` to MySQL 3306 and `pg-cluster-rw` 5432, needs no machine-wide install [inferred]. Source DSN with `?tls=skip-verify` (the pattern pgferry's RDS guide uses [sourced]) so the first login takes the TLS path.
- Rehearse into the real, still-empty target databases before cutover day. `truncate_before_copy = true` makes the cutover run a clean repeat [inferred].

`tinyint(1)` and `json` columns in the three pgferry schemas [measured]:

- Shlink: `api_keys.enabled`, `orphan_visits_counts.potential_bot`, `short_url_visits_counts.potential_bot`, `short_urls.crawlable`, `short_urls.title_was_auto_resolved`, `short_urls.forward_query`, `visit_locations.is_empty`, `visits.potential_bot`; json `api_key_roles.meta`.
- speedtest: `results.scheduled`, `results.healthy`, `settings.locked`, `telescope_entries.should_display_on_index`; json `results.data`, `results.benchmarks`, `settings.payload`, `failed_import_rows.data`.
- Roundcube: `cache_index.valid`, `contactgroups.del`, `contacts.del`, `identities.standard`, `identities.del`, `identities.html_signature`, `responses.is_html`, `responses.del`.

### Shared Terraform pattern

For each app [sourced: `stacks/dbaas/modules/dbaas/app_databases.tf`, `stacks/vault/app_db_roles.tf`, `docs/runbooks/db-credential-rotation.md`, `stacks/homebox/main.tf` as the worked example]:

1. `stacks/dbaas/modules/dbaas/app_databases.tf`: add `<db> = { connection_limit = <n> }`. This creates the role with a placeholder password and the database owned by it.
2. `stacks/vault/app_db_roles.tf`: add `<key> = { username = "<db>", rotation_schedule = "<m> 10 * * TUE", rotation_window = 3600 }`. The `postgresql` connection's `allowed_roles` picks it up through `concat` [measured: `stacks/vault/main.tf:1725`]. Update the slot table comment in `stacks/vault/main.tf`.
3. In the app stack: an ExternalSecret on the `vault-database` ClusterSecretStore, `remoteRef.key = static-creds/pg-<key>`, with `reloader.stakater.com/match: "true"` in `target.template.metadata.annotations`, and the workload opted in to Reloader. The db-rotation-watcher finds it with no extra config.
4. Kyverno wait-for annotation `dependency.kyverno.io/wait-for` changes from `mysql.dbaas:3306` to `pg-cluster-rw.dbaas:5432`, as other Postgres apps do [measured].

Free Tuesday minutes today: 9, 11, 22, 36 [measured: every `rotation_schedule` in `stacks/`]. speedtest and Shlink can reuse their current MySQL minutes, 16 and 24, because the consumer stays the same.

The Postgres role cannot keep the old "static password, never rotated" model that `mysql_static_users` gives FreshRSS and Roundcube today: `app_databases` sets a placeholder that only a Vault rotation replaces [measured: the provisioner script]. So both apps must take a rotating password, which shapes their sections below.

## FreshRSS 1.31.0

### 1. Postgres support and official tool

- Supports "PostgreSQL 10+ or SQLite or MariaDB 10.6+ or MySQL 8.0+" [sourced: README in the running image].
- Official DB-type migration [sourced: [docs/en/admins/05_Backup.md](https://github.com/FreshRSS/FreshRSS/blob/edge/docs/en/admins/05_Backup.md)]: run `./cli/db-backup.php` (writes `data/users/<user>/backup.sqlite`), change `data/config.php` to the new database, then `./cli/db-restore.php --delete-backup --force-overwrite`. The docs say to stop the web server and cron during it.
- `db-restore.php` creates the user's tables itself (`$userTo->createUser()`), copies categories, feeds, entries and tags, and resets the sequences (`sqlResetSequence()`) [sourced: `app/Models/DatabaseDAO.php` lines 362-470 in the image]. `initDb()` first tries `CREATE DATABASE` and ignores a failure [sourced: `lib/lib_install.php:132`], so the owner role needs no CREATEDB.

### 2. Copy method

Use the official path. It goes through a SQLite file on the data volume, so MySQL auth is not an issue: FreshRSS's own `pdo_mysql` already logs in today [measured: feeds refreshed at 13:00 today]. It also lets FreshRSS create its own Postgres schema, which is the preferred shape. Keep the backup file until the soak ends (drop `--delete-backup`).

### 3. Data

Table prefix is the user name, `viktor_` [measured].

| table | rows [measured] | keep? |
|---|---|---|
| viktor_entry | 28,950 (2012-04-05 to today; 28,933 unread, 0 starred) | yes, cheap to copy |
| viktor_feed | 14 | yes |
| viktor_category | 3 | yes |
| viktor_entrytag, viktor_tag, viktor_entrytmp | 0 | n/a |

User settings live in `data/users/viktor/config.php` on the NFS volume and are not in the database [measured]. Starting empty is acceptable: export OPML first (`cli/export-opml-for-user.php`), re-import, and lose only article history and the read flag on 17 entries [inferred].

### 4. Terraform and the password

FreshRSS reads the DB password from `data/config.php` on its NFS volume (`'type' => 'mysql', 'host' => 'mysql.dbaas', 'user' => 'freshrss'`) [measured]. No environment variable overrides it at run time [measured: `Docker/entrypoint.sh` only installs on `FRESHRSS_INSTALL`].

`cli/reconfigure.php` accepts `--db-type --db-host --db-user --db-password --db-base --db-prefix` and only rewrites `config.php`, with no DB call [sourced: the script in the image]. Recommended shape:

- `stacks/freshrss/main.tf`:
  - new `variable "postgresql_host"`;
  - ExternalSecret `freshrss-db-creds` on `vault-database`, `static-creds/pg-freshrss`, with the Reloader match annotation;
  - deployment annotation `reloader.stakater.com/search = "true"` and the RELOADER_LIFECYCLE_V1 `ignore_changes` line;
  - an init container on the same image, as uid/gid 33, mounting the data volume, that runs `php cli/reconfigure.php --db-type pgsql --db-host <pg host> --db-user freshrss --db-password "$DB_PASSWORD" --db-base freshrss`.
- uid 33 matters: `config.php` is owned by 33:33 and FreshRSS saves it by writing a temp file and renaming it [measured]. Running as root would leave a root-owned file [inferred].
- Each rotation then restarts the pod, and the init container writes the new password [inferred].
- `stacks/dbaas/modules/dbaas/main.tf`: remove `freshrss` from `mysql_static_users` and `mysql_static_passwords`, and the `mysql_freshrss_password` variable and its line in `stacks/dbaas/main.tf`, after the soak. Vault `secret/viktor#mysql_freshrss_password` goes then too.

### 5. Downtime, checks, rollback

- Steps:
  1. Set up the new database and role (Terraform, no app change).
  2. Between the :00 and :30 refreshes, run `db-backup.php` as www-data.
  3. Apply the stack.
  4. Run `db-restore.php --force-overwrite`.
- Downtime: about 5-10 minutes, mostly the apply and pod restart [inferred]. A 24 MB, 29k-row copy should take well under a minute [inferred].
- Checks a person does:
  - log in at rss.viktorbarzin.me and see 14 feeds in 3 categories;
  - on Postgres, `SELECT count(*) FROM viktor_entry` returns 28,950 plus anything new;
  - `php cli/actualize-user.php --user viktor` prints OK;
  - after the next :00 or :30, new articles appear;
  - a GReader or Fever client still logs in.
- Rollback: revert the commit and make the init container write `--db-type mysql --db-host mysql.dbaas --db-password <static>`, or run `reconfigure.php` back to mysql. Removing the init container alone does not revert, because `config.php` keeps the last write [inferred]. MySQL is untouched; articles fetched after cutover are lost and refetch.

## speedtest-tracker 1.15.3 (linuxserver image)

### 1. Postgres support and official tool

- Supported: `DB_CONNECTION=pgsql`; the docs' example uses `postgres:18` [sourced: [docs.speedtest-tracker.dev, Docker Compose install](https://docs.speedtest-tracker.dev/getting-started/installation/using-docker-compose)].
- No DB-type migration tool. The app has a CSV exporter (`app/Filament/Exports/ResultExporter.php`) and no importer [measured: `app/Filament` in the pod]; the empty `imports` / `failed_import_rows` tables are Filament's framework tables [inferred].

### 2. Copy method

1. Let Laravel build the schema: a one-off pod on the same image and env pointed at Postgres runs `php artisan migrate --force` before cutover, while the live pod stays on MySQL.
2. At cutover, run pgferry `data_only` with `truncate_before_copy = true` (the app's migrations seed default `settings` rows [inferred]) and `tinyint1_as_boolean = true`.
3. Include `results, settings, users, notifications, personal_access_tokens`.
4. Exclude `migrations, sessions, cache, cache_locks, jobs, job_batches, failed_jobs, password_reset_tokens, telescope_*, imports, exports, failed_import_rows`.

`APP_KEY` comes from `random_id.secret_key` in the stack and does not change, so anything Laravel encrypted stays readable [measured: stack; inferred: effect].

### 3. Data

| table | rows [measured] | keep? |
|---|---|---|
| results | 8,091 (2026-01-12 to today; 7,994 completed, 97 failed) | yes |
| settings | 58 (notification 46, dataintegration 8, threshold 4) | yes |
| users | 3 | yes |
| notifications | 82 | optional (in-app bell) |
| personal_access_tokens | 0 | include anyway |
| sessions 2,133, cache 51, cache_locks 1, job_batches 52, migrations 39 | | no: cache or app-owned |
| jobs, failed_jobs, exports, imports, failed_import_rows, password_reset_tokens, telescope_* | 0 | no |

Starting empty loses a year of hourly results, the notification and threshold settings, and the 3 logins. Not acceptable as the default.

### 4. Terraform and the password

`stacks/speedtest/main.tf`:

- `DB_CONNECTION` becomes `pgsql`, `DB_HOST` becomes `var.postgresql_host` (new variable; drop `mysql_host`), `DB_PORT` becomes `5432`;
- `DB_DATABASE` / `DB_USERNAME` stay `speedtest`;
- the ExternalSecret `speedtest-secrets` `remoteRef.key` changes from `static-creds/mysql-speedtest` to `static-creds/pg-speedtest`, and its template gains the Reloader match annotation;
- the wait-for annotation becomes `pg-cluster-rw.dbaas:5432`.

The deployment already has `reloader.stakater.com/auto = "true"` and reads `DB_PASSWORD` from that Secret as env [measured], so a rotation restarts it.

`stacks/vault`: `pg_app_roles.speedtest` at minute 16, then remove `mysql_speedtest` and its `allowed_roles` entry after the soak.

### 5. Downtime, checks, rollback

- Downtime: about 5 minutes [inferred]. Cut over just after an hourly run (`SPEEDTEST_SCHEDULE = "0 * * * *"`), so no run is missed.
- Checks:
  - log in with an existing account;
  - the dashboard history starts at 2026-01-12;
  - `SELECT count(*) FROM results` on Postgres is 8,091 plus new runs;
  - notification channels and thresholds show as before;
  - the next :00 run lands in Postgres.
- Rollback: revert the commit and apply. MySQL is untouched; results taken after cutover are lost unless copied back.

## Shlink 5.2.1

### 1. Postgres support and official tool

- `DB_DRIVER` accepts `mysql, maria, postgres, mssql or sqlite`; postgres defaults to port 5432; `DB_NAME` defaults to `shlink`; every env var has a `_FILE` variant [sourced: [Shlink env vars](https://getshlink.org/documentation/environment-variables/)].
- Official import: `bin/cli short-url:import shlink` reads another Shlink instance over its REST API. It imports short URLs with tags and domains, visits optionally, and orphan visits since 3.4.0. The source must stay reachable, and a re-run skips links already imported [sourced: [Import short URLs](https://getshlink.org/documentation/advanced/import-short-urls/)]. The page does not mention API keys [sourced], so the 2 keys would have to be made again.
- The container's entrypoint runs `vendor/bin/shlink-installer init`, which creates the schema on an empty database [measured: entrypoint in the pod; inferred: behaviour on an empty DB].

### 2. Copy method

Recommended: pgferry `data_only`.

1. Make the schema first with a one-off pod on `shlinkio/shlink:5.2.1` with Postgres env running `php vendor/bin/shlink-installer init --no-interaction --skip-download-geolite`.
2. At cutover: scale shlink to 0, run pgferry with `tinyint1_as_boolean = true` and `truncate_before_copy = true`, apply the env change.
3. Include `short_urls, tags, short_urls_in_tags, domains, api_keys, api_key_roles, visits, visit_locations, short_url_visits_counts, orphan_visits_counts, short_url_redirect_rules, redirect_conditions, redirect_conditions_in_short_url_redirect_rules, device_long_urls`.
4. Exclude `migrations` and `geolocation_db_updates`.

Why pgferry over the official import:

- it keeps the 2 API keys, which `stacks/homepage` (`HOMEPAGE_VAR_SHLINK_KEY`) and shlink-web's `servers.json` (secret/url) use [measured: stacks];
- it copies the visit-count tables as they are;
- it needs no second Shlink instance.

Fallback: run a second Shlink on Postgres, import from the live one at `http://shlink.url.svc`, then make new API keys and update Vault `secret/url` and the homepage key.

### 3. Data

| table | rows [measured] | keep? |
|---|---|---|
| short_urls | 21 | yes |
| tags / short_urls_in_tags | 3 / 3 | yes |
| api_keys | 2 | yes |
| visits | 103,889 (2021-05-05 to today) | yes, see note |
| visit_locations | 103,129 | yes (FK from visits) |
| short_url_visits_counts / orphan_visits_counts | 101 / 175 | yes, or counts go wrong [inferred] |
| geolocation_db_updates | 1,107 | no: GeoLite download log |
| migrations | 35 | no: installer writes its own |
| domains, api_key_roles, redirect rules, device_long_urls | 0 | include, empty |

Of the visits, only 242 are to real short URLs. 103,647 are orphan: 100,093 `base_url`, 3,521 `regular_404`, 33 `invalid_short_url`. 103,571 are flagged `potential_bot` [measured]. Dropping orphan visits would shrink the copy by 99.8%, but at 24 MB there is no need [inferred].

Starting empty is not acceptable: the 21 public short links would return 404.

### 4. Terraform and the password

`stacks/url/main.tf`:

- `DB_DRIVER` becomes `postgres`, `DB_HOST` becomes `var.postgresql_host` (new variable; `mysql_host` goes);
- ExternalSecret `url-db-creds` `remoteRef.key` changes from `static-creds/mysql-shlink` to `static-creds/pg-shlink`, and its template gains the Reloader match annotation;
- the wait-for annotation becomes `pg-cluster-rw.dbaas:5432`.

The pod reads `DB_USER`/`DB_PASSWORD` through `env_from` and has `reloader.stakater.com/auto = "true"` [measured]. RoadRunner workers keep their connections, so a rotation needs the restart that Reloader gives [inferred]. The `mysql-config` ExternalSecret, kept "for anything outside this stack", has no reader I could find [measured: grep of stacks]; the plan can drop it with the KV `db_password`.

`stacks/vault`: `pg_app_roles.shlink` at minute 24, then remove `mysql_shlink`.

### 5. Downtime, checks, rollback

- Downtime: 3-5 minutes during which short links fail [inferred]. Peak traffic is 0.05 req/s [measured: comment in the stack, 14-day figure].
- Checks:
  - `curl -sI https://url.viktorbarzin.me/<known code>` returns 302 to the right target;
  - shlink.viktorbarzin.me lists 21 short URLs with the same visit counts;
  - the Homepage Shlink widget loads (API key);
  - `/rest/v3/health` returns 200;
  - a test click shows up as a new visit.
- Rollback: revert the commit. MySQL is untouched; visits after cutover are lost.

## Roundcube 1.7.7

### 1. Postgres support and official tool

- The docker entrypoint supports `ROUNDCUBEMAIL_DB_TYPE=pgsql` and then defaults the port to 5432 and the name to `roundcubemail` [measured: `/docker-entrypoint.sh` in the pod].
- On every start it runs `bin/initdb.sh --dir=$PWD/SQL --update` [measured]; `SQL/postgres.initial.sql` ships in the image [measured].
- No DB-type migration tool [inferred: none in the image or the entrypoint].

### 2. Copy method

Recommended: pgferry `data_only`, `tinyint1_as_boolean = false`, include `users, identities, collected_addresses, contacts, contactgroups, contactgroupmembers, responses, searches, dictionary, filestore`, exclude `session, cache*, system, uploads, rcguard`. Roundcube's sequences have custom names (`users_seq`, `identities_seq`, ...) set as `DEFAULT nextval(...)` [measured: `postgres.initial.sql`], which pgferry resolves [sourced].

Starting empty is also fine (see 3). Either way:

- **rcguard's table must be created by hand.** composer's plugin installer runs a plugin's SQL only on install [inferred from the 2026-11-09 note in `roundcubemail.tf`], and the plugin is already installed on the html volume. Use `bin/initdb.sh --dir=plugins/rcguard/SQL --create` or `plugins/rcguard/SQL/postgres.initial.sql` [measured: file present].
- `persistent_login` runs with `ifpl_use_auth_tokens = false` [measured], so it needs no table, and remember-me cookies depend only on the unchanged `des_key` [inferred].

### 3. Data

| table | rows [measured] | notes |
|---|---|---|
| users | 4 | two per address: `mail_host` `mail.viktorbarzin.me` (ids 1, 2, old) and `mailserver` (ids 3, 4, current) |
| identities | 4 | names, signatures |
| collected_addresses | 4 | |
| session | 972 | all expired, 0 live |
| system | 1 | `roundcube-version 2025092300`; initdb writes its own |
| everything else | 0 | |

Starting empty loses the 4 identities, the 4 collected addresses and user 4's search settings; Roundcube re-creates a user and default identity at first login [inferred].

**Finding:** the WebAuthn key ("vaultwarden") is stored in the preferences of user_id 1, `me@viktorbarzin.me` on the old `mail_host` `mail.viktorbarzin.me`. The user that logs in today is user_id 4 on `mailserver` (last login 2026-12-25), and it has no `twofactor_webauthn` entry. So the current login probably has no WebAuthn second factor [measured: rows; inferred: effect]. The migration does not change this, but it is worth a decision.

### 4. Terraform and the password

The entrypoint writes the DSN, password included, into `config/config.docker.inc.php` on the html volume at every container start [measured]. So the password is read only at start, and a rotation needs a restart.

`stacks/mailserver/modules/mailserver/roundcubemail.tf`:

- `ROUNDCUBEMAIL_DB_TYPE` becomes `pgsql`, `ROUNDCUBEMAIL_DB_HOST` becomes the Postgres host (new `postgresql_host` variable in the module, passed from `stacks/mailserver/main.tf`, replacing `mysql_host`);
- `ROUNDCUBEMAIL_DB_USER` stays `roundcubemail`;
- the `roundcubemail-db` ExternalSecret moves from `vault-kv` `platform#mailserver_roundcubemail_db_password` to `vault-database` `static-creds/pg-roundcubemail`, with `reloader.stakater.com/match: "true"` in the target template. The deployment already has `reloader.stakater.com/search = "true"` [measured].

After the soak:

- remove `roundcubemail` from `mysql_static_users`;
- remove `mysql_roundcubemail_password` from the dbaas module and stack;
- remove Vault `secret/viktor#mysql_roundcubemail_password` and `secret/platform#mailserver_roundcubemail_db_password`.

### 5. Downtime, checks, rollback

- Downtime: 2-5 minutes, mostly the restart. Each start runs composer [measured: entrypoint], which is the slow part [inferred].
- Checks:
  - log in as me@viktorbarzin.me;
  - the identity and signature are present;
  - send a message and receive one;
  - a wrong password three times creates a row in `rcguard`;
  - pod logs show no `DB Error`.
- Rollback: revert the commit. MySQL is untouched; the static MySQL password is still in Vault until cleanup.

## Downtime and order

The four apps are independent and small. Each cutover follows the same order:

1. Set up the Postgres database and Vault role with no app change.
2. Rehearse the copy into the empty target.
3. Freeze the app (scale to 0, or between cron runs for FreshRSS).
4. Final copy.
5. Apply the env change.
6. Check.
7. Keep the MySQL schema and user for a soak.
8. Drop them with a final dump to `/srv/nfs/mysql-backup/archive/`, as the 2026-12-26 cleanup did.

The rehearsal runs against the live MySQL, so it is read-only there [inferred].

## Blocking or risky

1. **Postgres connection headroom.** The primary had 319 of 350 connections in use, 308 of them idle, with `superuser_reserved_connections = 3` [measured]. Top users: authentik 57, tv 31, wrongmove 24, langfuse 20, cloud 18 [measured]. These four apps add about 10-15: Shlink's 4 web and 2 task workers, speedtest's web and queue worker, per-request PHP for FreshRSS and Roundcube [inferred]. Set a `connection_limit` per entry (for example shlink 8, speedtest 5, freshrss 5, roundcubemail 5). The other app moves in the same programme push this further. Not a blocker for these four alone, but the plan should size `max_connections` or pooling first.
2. **pgferry needs the `postgres` superuser** for `DISABLE TRIGGER ALL` on tables with foreign keys [sourced]. Its password is `secret/vault#dbaas_postgresql_root_password`.
3. **pgferry is untested here.** There is no container image, the bool mapping must be right per app, and it has not run against MySQL 26 (its CI covers MySQL 5.7, 8.0, LTS and Innovation [sourced: pgferry README]). A rehearsal into the empty target settles all three.
4. **FreshRSS needs the init container** (or an equivalent) because its password lives in a file. Without it, the first Tuesday rotation breaks feed refresh [inferred].
5. **Roundcube's rcguard table** must be created by hand on Postgres [inferred].
6. Nothing found that stops any of the four from running on Postgres 18.

## Docs to update in the same change

- `docs/agents/databases.md` (the "nine schemas" line).
- `.claude/reference/service-catalog.md`.
- `docs/runbooks/db-credential-rotation.md` (role counts).
- The slot table in `stacks/vault/main.tf`.
- `docs/runbooks/restore-mysql.md` / `mysql-major-upgrade.md`, where they name these schemas.
