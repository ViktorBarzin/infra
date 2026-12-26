# Challenge A: MySQL to Postgres migration plan

Challenger review of `docs/plans/2026-12-26-mysql-to-postgres-plan.md` and its three research files, 2026-12-26. Read-only: no live system, Terraform, Vault or git state was changed. Live reads were made between 14:00 and 15:00 UTC.

Tags: **[measured]** read live today; **[code]** read in the running image, the chart or this repo; **[doc]** upstream docs; **[inferred]** my reasoning, not tested.

## Verdict

The research files are mostly sound. The plan loses detail they hold, and three of its generic steps are wrong for the apps that keep their DB settings in a file. Two of those can cause a silent cutover or a full outage. The Postgres restart is not outage-free.

| # | Finding | Severity |
|---|---|---|
| 1 | Nextcloud "Practice" as the plan writes it cuts the live instance over to Postgres | blocker |
| 2 | "Rollback = revert the commit" does not roll back Nextcloud, Forgejo or FreshRSS | blocker |
| 3 | Step 0 Postgres restart has an outage; the plan says "none" | must-fix |
| 4 | Option C password file never reaches the Nextcloud cron container | must-fix |
| 5 | `convert-type` turns maintenance off itself, before the Verify gate | must-fix |
| 6 | Watchdog and pod-restart hazards during the Nextcloud window | must-fix |
| 7 | Connection limits too low for Nextcloud, Shlink, Grafana | must-fix |
| 8 | Cluster connection budget: new limits exceed the 50 added slots | must-fix |
| 9 | Postgres volume has 11 GB free for a rehearsal copy, a real copy and a WAL burst | must-fix |
| 10 | Late Nextcloud rollback reuses fileids | must-fix |
| 11 | Forgejo window: the switch commit cannot be pushed, CI cannot apply | must-fix |
| 12 | Forgejo import gate misses the version tables | must-fix |
| 13 | One-statement prune of 2.89 M `oc_activity` rows on live MySQL | must-fix |
| 14 | Windows must avoid kured, the nightly chain, Tuesday rotation and CI applies | must-fix |
| 15-24 | Smaller gaps | nice |

## Blockers

### 1. Nextcloud "Practice" cuts the live instance over

**What breaks.** The plan's Practice step is "copy into the empty target with the app still on MySQL". For Nextcloud the copy tool is `occ db:convert-type`, which runs inside Nextcloud's own code and writes `config/config.php`. Run in the live pod, or in a Job that mounts the live PVC's `config` subPath, it does this:

- sets `maintenance => true` in the live config.php at the start of the copy (`core/Command/Db/ConvertType.php:404`) [code];
- at the end writes `dbtype=pgsql`, `dbhost`, `dbuser`, `dbpassword` into the live config.php (`saveDBInfo`, lines 418 and 426-442) [code];
- turns maintenance off (line 423) [code].

The result is an unplanned cutover with the app never stopped and MySQL never set READ ONLY. Every write in the 1-2.5 h copy that landed on rows already copied is lost. Nextcloud then runs on Postgres with the old Helm env and the `MYSQL_PASSWORD` hook, so the next pod restart writes the MySQL password into a config.php that says pgsql (finding 6).

The research file states the rule ("a rehearsal against the live instance would itself be downtime", nextcloud research section 4) and suggests "a one-off Job on the same image and PVC" for the real run, but the plan keeps neither the warning nor the mount rule.

**Fix.** Write a Nextcloud-specific Practice step:
- a scratch pod on the same image, with `/var/www/html/config` an emptyDir holding a copy of config.php; never the PVC's `config` subPath;
- in that copy, remove `memcache.distributed`, `memcache.locking` and `redis`, so the scratch run shares no cache or lock keys with the live instance through the same `instanceid` [inferred];
- no cron sidecar;
- source: the live MySQL schema through the copied config (read-only use, timing only), or a restored dump;
- target: the real `nextcloud` Postgres database. The cutover run's `--clear-schema` empties it, and this avoids a second copy on a tight volume (finding 9).

## Must-fix

### 2. Revert does not roll back three apps

**What breaks.** The plan's Rollback row is "revert the commit, unset READ ONLY, apply". Three apps persist DB settings in files that a revert does not touch:

| App | Where the Postgres settings persist | What a revert leaves |
|---|---|---|
| Nextcloud | `config.php` on PVC, written by `saveDBInfo` [code] | The revert sets `MYSQL_PASSWORD` again, and the `nextcloud-db-password-sync` hook (`stacks/nextcloud/main.tf:397-425`) writes the MySQL password into a config.php that still says `dbtype=pgsql`. Postgres refuses it: **full outage**. |
| Forgejo | `/data/gitea/conf/app.ini`. The image's `/etc/s6/gitea/setup` runs `environment-to-ini --config app.ini` on every start [measured in pod `forgejo-676dd6f54c-twgbh`] and writes each `FORGEJO__database__*` env var into the file | Removing the env vars leaves `DB_TYPE=postgres` in app.ini. Forgejo stays on Postgres and the "rollback" silently does nothing. The plan's line "the DB section leaves app.ini" is wrong for the same reason. |
| FreshRSS | `data/config.php` on NFS, rewritten by the `reconfigure.php` init container | Research says this too (small-apps research, FreshRSS section 5). The plan does not. |

Speedtest, Shlink, Roundcube and Grafana read env or chart config at every start, so a revert does roll them back.

**Fix.** Give each of the three apps an explicit rollback:
- **Nextcloud**: restore `dbtype/dbhost/dbname/dbuser` from `config.php.pre-pg-<date>`, as in research section 6.
- **Forgejo**: set the env vars to MySQL explicitly. Put `FORGEJO__database__DB_TYPE=mysql`, `HOST=mysql.dbaas`, and `PASSWD` from Vault `mysql_forgejo_password` (`stacks/dbaas/modules/dbaas/main.tf:464`). A plain revert does not do this.
- **FreshRSS**: the init container runs `reconfigure.php --db-type mysql`.

Do a dry run of each rollback in the practice environment.

### 3. Postgres step 0 has an outage

**What breaks.** The plan says "none (switchover)". The live Cluster has `primaryUpdateMethod: restart`, `smartShutdownTimeout: 180` and `stopDelay: 1800` [measured]. The operator is 1.30.2 [measured], whose default smart timeout was still 180 s; 1.31 changed it to 0 [doc]. CNPG docs:

- A restart-requiring parameter change (`shared_buffers`, `max_connections`) restarts the primary in place. The steps are CHECKPOINT, then smart shutdown for up to 180 s, which refuses new connections and waits for clients to leave, then fast shutdown, then start [doc: instance_manager.md "Shutdown control"].
- A `.spec.resources` change needs a new pod. With method `restart`, CNPG restarts "if possible", otherwise it issues a switchover [doc: rolling_update.md].

There are 301 idle pooled sessions [measured], so the smart phase will use its full 180 s. During that time every new connection fails with "the database system is shutting down". After that comes the fast shutdown and the restart, plus a Proxmox CSI detach and attach if the pod is recreated. The 2026-11-02 incident ("CNPG primary deleted before cordon, Proxmox CSI slot leaks", `docs/plans/2026-11-10-reboot-downtime.md:38`) and the 2026-12-20 stall, when CNPG found no ready replica (`docs/architecture/automated-upgrades.md:287-291`), show this path has failed here before.

**Who fails.** Every app on the cluster, with these at the top:
- Authentik (53 sessions [measured]): every forward-auth ingress fails.
- `terraform_state`: a CI or local apply that is writing state when the connection drops ends with "Failed to persist state".
- Cloud's reconciler: OpenTofu writes state to `cloud_state`, with the same risk.
- Woodpecker, tv, wrongmove (pg-boss), ha_london's recorder.

Vault's own storage is not Postgres. Only its static-role rotations fail, so stay clear of Tuesday 10:00-11:45.

**Fix.**
- Set `primaryUpdateMethod: switchover` for this change. The switchover path does a CHECKPOINT and then a fast shutdown, with no smart wait [doc], so the write outage is seconds.
- Before applying, confirm the replica is streaming (`pg_replication_slots` active, lag 0; true at 14:20 [measured]).
- Pause CI applies and the Cloud reconciler for the few minutes it takes.
- Write the real expected outage into the plan.

**What holds.** Node room for the extra 512 Mi request:
- Primary on k8s-node4: 28,728 of 31,995 Mi requested. After its own pod is deleted, 6,595 Mi is free against the 3,840 Mi needed.
- Replica on k8s-node2: 6,023 Mi free.
- PVs are zone `pve`, not node-pinned [measured].

The memory limit holds too. The primary now has anon 1.38 GiB and shmem 2.11 GiB [measured, cgroup `memory.stat`]. Adding about 0.5 GiB of shared_buffers and up to 0.47 GiB for 50 more backends (databases.md's 9.6 MiB per backend) gives about 4.5 GiB against the new 6 GiB limit.

### 4. Option C never reaches the cron container

**What breaks.** The plan uses `zzz-db.config.php` to read a mounted secret file. Chart 9.4.6 behaves like this [code: `templates/deployment.yaml:239` and `:243-281`, `_helpers.tpl` volumeMounts and env]:

- `nextcloud.configs` files go into **both** containers, because they are part of `nextcloud.volumeMounts`;
- `nextcloud.extraVolumeMounts` go into the main container only;
- the cron sidecar's mounts are fixed.

So the cron container gets `zzz-db.config.php` but not the secret file. There, `file_get_contents` fails, `dbpassword` is empty, and every `cron.php` run fails against Postgres. Background jobs then stop: subscription refresh, activity expiry, previews, sync-token pruning. No probe sees it, because the probes hit `/status.php`.

**Fix.** Use option B: `NC_dbpassword` through `nextcloud.extraEnv`. `nextcloud.env` includes extraEnv and is rendered into both containers [code: `_helpers.tpl:161-162`]. Keep Reloader on `nextcloud-db-creds`; each rotation then costs one restart of about 87 s. If restart-free rotation matters, the chart gives no supported way to mount a volume into the sidecar, so C needs `cronjob.enabled=false` and a separate CronJob that has the mount.

### 5. `convert-type` turns maintenance off before Verify

**What breaks.** On success, `convertDB` writes the Postgres settings and sets `maintenance => false` (`ConvertType.php:418-423`) [code], so users start writing to Postgres the moment the copy ends. The plan's Verify gate comes after that. If Verify then fails, every rollback loses those writes (finding 10).

On failure, the catch also turns maintenance off (line 420) [code]. Nextcloud then serves from a MySQL schema that is READ ONLY, and every write fails: logins, token updates, uploads. The catch handles `\Exception` only. A PHP fatal error or a killed process leaves maintenance on, which is the safe case.

**Fix.** Run the copy as one detached shell:

```
occ db:convert-type ...; rc=$?; php occ maintenance:mode --on; exit $rc
```

That makes the open gap about a second. Then run Verify, and only then turn maintenance off. On failure, unset READ ONLY before turning maintenance off.

### 6. Nextcloud window hazards: watchdog and pod restarts

**What breaks.**

- **The plan never mentions the watchdog.** CronJob `nextcloud-watchdog` (`stacks/nextcloud/main.tf:591-727`) clears maintenance once config.php's mtime is 30 minutes old (`MAINT_GRACE_MIN=30`). `convert-type` writes config.php once at the start, then not again for the 1-2.5 h copy, so the watchdog clears maintenance in the middle of the copy. The research file says to suspend it (nextcloud research section 4, step 2); the plan does not.
- **Suspending it by `kubectl patch` does not survive an apply.** `kubernetes_cron_job_v1.nextcloud_watchdog` does not set `suspend`, so the provider's default `false` wins and any apply of `stacks/nextcloud` un-suspends it [inferred from the provider schema]. That includes the switch apply in the window, and any CI auto-apply of an unrelated commit.
- **A pod restart before the switch apply breaks the password.** Suppose the pod restarts after `convert-type` ends (Reloader, liveness, an unrelated helm upgrade) but before the switch apply lands. The old hook still sees `MYSQL_PASSWORD`, which differs from the new `dbpassword`, so it writes the MySQL password into a config.php that now says pgsql. Result: auth failure, outage.
- **A pod restart during the copy kills it** if `convert-type` runs through `kubectl exec` in the pod.

**Fix.**
- Suspend the watchdog through Terraform for the window: a variable, applied before and reverted after.
- Run `convert-type` as a Job pinned to the pod's node. It needs the live config dir, because this is the real run.
- Freeze CI applies of `nextcloud`.
- Apply the switch commit right after the copy, before turning maintenance off.

### 7. Connection limits too low for three apps

| App | Plan limit | What it opens | Evidence |
|---|---|---|---|
| Nextcloud | 20 | Apache `MaxRequestWorkers 30` (`stacks/nextcloud/main.tf:218`), one non-persistent connection per request, plus `cron.php`, plus any `occ` | The "max 17 workers" figure in the watchdog comment comes from samples taken every 30 minutes, so it is not a true peak. Research recommended 32. Past the limit, requests fail with `too many connections for role "nextcloud"` |
| Shlink | 5 | 4 web + 2 task RoadRunner workers, each holding a Doctrine connection [measured: `WEB_WORKER_NUM=4`, `TASK_WORKER_NUM=2`, 6 php processes]. The Deployment is RollingUpdate with maxSurge 25%, which rounds up to 1 pod [measured], so a rollout runs 12 | Each Tuesday rotation triggers a rollout. The new pod's workers cannot connect, its health check fails and the rollout stalls, while the old pod's password is already dead. Research recommended 8, which also fails at 12 during a surge |
| Grafana | 5, pool 5 | Pool 5, plus whatever unified storage opens [inferred, unverified] | No headroom at all. Research suggested 10. The Deployment has maxSurge 0 [measured], so there is no overlap |

**Fix.**
- Nextcloud: 32.
- Shlink: 12, or switch it to Recreate and use 8.
- Grafana: 10.
- In each app's rehearsal, measure the peak of `pg_stat_activity` for the role.

### 8. Cluster connection budget

**What breaks.** The 7-day peak was 327 of 347 usable slots (databases.md, "Connection ceiling"). The plan adds 50 slots. The new role limits add up to 75 (20+30+5×5), or 99 with finding 7's values. A realistic peak is lower: Nextcloud about 20, Forgejo up to 25, Shlink 6, Grafana 5 and the rest about 6, roughly 60 together [inferred]. 327 + 60 = 387 of 397 leaves about 10. The databases.md table already shows the bound as 78 over.

**Fix.** Put the arithmetic into the plan and into the databases.md table. Either take `max_connections` to 420, which costs memory in the same restart, or name what reclaims slots first: Phase 4 keepalives in `docs/plans/2026-12-26-infra-audit-followups.md`. Re-measure after the Forgejo move, before Nextcloud.

### 9. Postgres volume headroom

**What breaks.** The primary's volume is 57 G with 46 G used and 11 G free [measured, `df`]. The Nextcloud rehearsal copy plus the real copy is 3-5 G pruned. The copy also writes WAL for every row and index entry, and `max_wal_size=4GB`. The HA slot has `max_slot_wal_keep_size=-1` [measured], so a lagging replica pins all of that WAL. pvc-autoresizer acts only below 10% free, which is 5.7 G, and grows by 20%. A burst can outrun it. A full volume stops writes for every app on the cluster.

**Fix.**
- Before the first Nextcloud rehearsal, raise `storage.size` in Terraform (CNPG resizes the PVCs; the volume has already grown from 40 to 58 Gi this way).
- Rehearse into the real `nextcloud` database rather than a second one.
- Watch slot lag during the copy.

### 10. Late Nextcloud rollback reuses fileids

**What breaks.** After maintenance goes off on Postgres, new files get fileids from the Postgres sequence: `MAX+1` onward. A rollback to the READ ONLY MySQL copy means MySQL's AUTO_INCREMENT hands out the same ids again, to different files. The consequences:
- previews are stored by fileid, so files show the wrong previews;
- desktop and iOS clients track files by fileid, so a reused id can look like a move or replace of a different file, with a risk of local renames or deletes [inferred from how the clients use fileid];
- the research's `files:scan --all` re-adds the files, but with new fileids.

**Fix.**
- Define the point of no return as "maintenance off on Postgres".
- Before that point, rollback is clean: finding 2's Nextcloud steps.
- After it, use a reverse `occ db:convert-type mysql --clear-schema` into the MySQL schema (READ ONLY unset), which carries the Postgres writes back.
- At minimum, before reopening on MySQL, set `ALTER TABLE oc_filecache AUTO_INCREMENT` above Postgres's `MAX(fileid)` and flush Nextcloud's Redis keys.

### 11. Forgejo window: no git remote, no CI

**What breaks.** Forgejo is the canonical remote for every repo, infra included, and Woodpecker reads from it. The plan's Switch step is "Terraform points the app at Postgres; apply; commit". During the window:
- the commit cannot be pushed;
- CI cannot apply;
- `homelab work land` fails.

A rollback has the same limits.

**Fix.**
- Apply the switch locally from the main checkout, which holds plaintext (`head -c 9 config.tfvars` printed `nfs_serve`).
- Push once Forgejo answers. CI then no-ops.
- Write the rollback as a local apply too.
- Schedule the window when no app release is in flight; the npm registry is down for its length (research blast-radius table).

### 12. Forgejo import gate

**What breaks.** The plan's gate is "row counts match per table". If the operator compares the tables found in the dump, a table the dump left out passes unnoticed.

The dump writes the tables Forgejo has registered, not MySQL's catalogue [inferred from xorm `DumpTables` usage]. If `version` or `forgejo_version` is missing or empty, the first start runs migrations against a populated database. Research measured `version` 305 and `forgejo_version` 44. The pavelp.cz write-up worked on Forgejo 15, which suggests these tables are included. That is not proof for 17.0.3.

**Fix.**
- Before the first start on Postgres, compare all 131 MySQL tables by name and by `COUNT(*)`.
- Assert `version`=305 and `forgejo_version`=44 on Postgres.
- Make this a gate in the practice run.

### 13. Prune of `oc_activity` in one statement

**What breaks.** The research offers a targeted `DELETE FROM oc_activity WHERE app='dav' AND type='calendar_event' AND object_id IN (...)` covering 2.89 M rows. One InnoDB statement of that size:
- runs for minutes;
- holds row and gap locks under REPEATABLE READ, which block new activity inserts from the live app up to `innodb_lock_wait_timeout`;
- builds a large undo log.

Disk is no concern: the MySQL volume has 24 G free and binlog is off [measured].

**Fix.** Delete in batches of 10-50 k with a short sleep between them, off-peak, a day before the window. The prior nightly dump keeps the history.

### 14. Window scheduling

**What breaks.** Any of these during the Nextcloud copy (1-2.5 h) or the Postgres restart kills or corrupts the step:
- kured drains nodes 02:00-06:00 daily (`stacks/kured/main.tf:131-132`);
- the nightly chain runs pg_dump and mysqldump;
- Tuesday 10:00-11:45 rotations, which also restart pods through Reloader;
- CI auto-applies on every master merge.

**Fix.** Put a window rule in the plan: daytime, not Tuesday, CI applies paused, the kured sentinel blocked or the window outside 02:00-06:00, the Cloud reconciler paused for step 0.

## Nice

15. **Kyverno wait-for.** Speedtest, Grafana, Nextcloud and Shlink still wait on `mysql.dbaas:3306` (`stacks/speedtest/main.tf:117`, `grafana_chart_values.yaml:50`, `stacks/nextcloud/chart_values.yaml:171`, `stacks/url/main.tf:232`; the live Shlink pod has init container `wait-for-mysql-dbaas`). The plan does not mention them. The MySQL wait is harmless while MySQL lives, but the apps will not wait for Postgres. Change each one in its Switch commit.
16. **Stop gate contradicts the copies.** "Scale to 0" and "no MySQL connections from the app user" contradict the Nextcloud, Forgejo and FreshRSS copies, which run as the app's own MySQL user. Nextcloud cannot be scaled to 0, because `convert-type` runs inside Nextcloud. Give those three their own Stop wording.
17. **`occ files:scan --all` post-check.** It walks 2.09 M NFS entries and writes changes to Postgres on the IOPS-bound array. An exact copy does not need it. Scope it to one user, or drop it.
18. **Media timeline query.** The plan has no check of it. In the rehearsal database, run `EXPLAIN (ANALYZE, BUFFERS)` on the media-timeline query before cutover, since dawarich fills `shared_buffers` and the 20 s MySQL baseline could get worse. Row counts do not catch a slowdown.
19. **Apply order per app.** Apply `dbaas` before `vault`, because the Vault static role rotates on creation and needs the Postgres role to exist first.
20. **Step 8 MySQL clean-up.** Removing entries from `mysql_static_users` drops no MySQL user, because the null_resource has no destroy step (`stacks/dbaas/modules/dbaas/main.tf:470-493`), so step 8 needs an explicit `DROP USER`. Use the 768/1536 Mi only after measuring; MySQL uses 3,105 Mi today [measured], and `sort_buffer_size=8M` is per session.
21. **Forgejo on rotation.** Each Tuesday rotation becomes an 80 s Forgejo restart: git, CI and npm are down for that time. The research raises it, but the plan should record the choice.
22. **Scratch pod isolation.** Nextcloud scratch pod needs Redis isolation and no mail config (finding 1).
23. **Backup space.** I could not check the NFS free space for an extra 14 days of a Nextcloud `pg_dump` while the MySQL dumps still run. The volume is not mounted on the devvm.
24. **Stale comment.** The Forgejo comment at `stacks/forgejo/main.tf:300-318` is stale (research notes it). Fix it in the Forgejo commit.

## What holds up

- **Backups.** The Postgres nightly job lists databases with `SELECT datname FROM pg_database` (`stacks/dbaas/modules/dbaas/main.tf`, `postgresql-backup`), so new databases are dumped with no change. MySQL's job lists schemas the same way, and `mysqldump --single-transaction` works on READ ONLY schemas.
- **Nextcloud on Postgres 18.** NC 35 supports PG 14-18. `fileid` is already bigint. Collations are `utf8mb4_bin`, so no new unique-key collisions. The NFS external storages are paths in the pod and do not change. Session tokens are copied, so the iOS app keeps its login.
- **Redis locking.** Locks are keyed by path with a TTL, so a cutover needs no action (rollback: finding 10).
- **Rotation slots.** The 10:02 Grafana slot is shared on purpose with its datasource roles (rotation runbook, "Tuesday slots"). 09, 11 and 22 were free. Speedtest and Shlink reuse their own minutes.
- **Uptime Kuma.** It checks MySQL itself, not these apps' schemas. Nothing to change.
- **Forgejo.** LFS is unused. Encrypted columns survive with the same `SECRET_KEY`. Going from case-insensitive to case-sensitive uniqueness cannot create duplicates. The MySQL password is in Vault, so it is not lost when app.ini is rewritten.
- **Grafana fresh start.** Sound once the 9 items are in code. maxSurge 0 means no overlapping pools.
- **MySQL capacity.** 24 G free on its volume, binlog off, `Max_used_connections` 28 of 80 [measured].
- **Postgres memory and nodes.** Finding 3, last paragraph.
