# Restore PostgreSQL (CNPG)

Last updated: 2026-12-26

## Prerequisites
- `kubectl` access to the cluster
- CNPG operator running in the cluster
- Backup dump available on NFS at `/mnt/main/postgresql-backup/`
- PostgreSQL superuser password (from the `pg-superuser` secret in the `dbaas` namespace, the superuser Secret of `pg-cluster-v18`)

## Backup Location
- NFS: `/mnt/main/postgresql-backup/dump_YYYY_MM_DD_HH_MM.sql.gz`
- Mirrored to sda: `/mnt/backup/nfs-mirror/postgresql-backup/` (PVE host 192.168.1.127)
- Replicated to Synology NAS: `Synology/Backup/Viki/pve-backup/nfs-mirror/postgresql-backup/`
- Schedule: weekly, the nightly chain's Sunday run (starts Sunday 00:00 UTC), since 2026-12-28
- Retention: 28 days (on NFS), latest only (on sda), unlimited (on Synology)

Since 2026-12-26 `pg-cluster-v18` also has a WAL archive and weekly base
backups, so it can be restored to any second of the last 14 days. Try that
first ("Point-in-time restore" below); the weekly dumps are the fallback,
and a single database from a day between dumps comes from a point-in-time
restore into a scratch cluster followed by `pg_dump` of that database.

## Point-in-time restore (WAL archive)

What exists:

- Bucket `pg-cluster-v18-wal` in the in-cluster Garage, written by the Barman
  Cloud plugin (ObjectStore `dbaas/pg-cluster-v18-wal`, server name
  `pg-cluster-v18`). `base/` holds the base backups, `wals/` every WAL
  segment, zstd-compressed.
- Base backups: Wednesday 13:00 UTC (ScheduledBackup
  `pg-cluster-v18-weekly`). List them with `kubectl -n dbaas get backups`.
  Older Backups named `pg-cluster-v18-tl<N>-*` came from the CronJob
  `pg-wal-timeline-backup`, removed on 2026-12-29 (see below).
- The primary archives a segment at least every 5 minutes
  (`archive_timeout`), so a restore loses at most the last 5 minutes.
- Retention 14 days: the plugin deletes a base and its WAL once a newer base
  covers the window.
- Off-host copy: `garage-backup` copies the bucket each night to
  `/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal` (no dated history), and
  the nightly chain copies that to sda (`/mnt/backup/cloud-buckets/`) and the
  Synology. It is up to a day behind Garage.

A recovery never touches the running cluster: it bootstraps a new Cluster from
a base backup and replays WAL up to the target time. Pick the target in UTC.
It must be later than the end of some base backup
(`kubectl -n dbaas get backup <name> -o jsonpath='{.status.stoppedAt}'`).

A restore crosses failovers and switchovers. Each one starts a new timeline,
and the primary archives the new timeline's `.history` file
(`wals/000000NN.history.zst`), so a restore from the Wednesday base replays
the WAL of every timeline up to the target. CNPG picks the newest base that
ended before the target, and the default target timeline is `latest`. This
was tested on 2026-12-29 with a scratch cluster on the same operator and
plugin: from a timeline-1 base it replayed two switchovers and a failover to
timeline 4 and kept every row. The cost is replay time: a target late in the
week replays up to 7 days of WAL, 600 to 900 segments a day in late
December, fetched one at a time.

The crossing needs every segment of the old timeline in the archive. A
switchover archives them before the old primary stops. After a failover, the
former primary archives its leftover WAL before it rejoins (its log says
`Detected ready WAL files in a former primary`, and it waits there while
archiving fails). Do not delete a former primary's PVC while it waits.
If a primary is lost with its volume while archiving lagged, its last
segments never reach the archive. A restore past that point then stops with
`recovery ended before configured recovery target was reached`. Earlier
points still restore. Take a base by hand (a `Backup`, below) so that points
after it restore too.

### Restore one database, or look at old data

Bootstrap a scratch Cluster next to the live one, then copy out what you need.
Make a scratch namespace with the `tier: 4-aux` and `restart-group:
3-nice-to-have` labels, or reuse `pg-restore-test` between Thursday runs. The
ObjectStore must be in the Cluster's namespace; copy the live one with the
same Secret, or serve the off-host copy (next section).

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: pitr
  namespace: <scratch>
spec:
  instances: 1
  imageName: <kubectl -n dbaas get cluster pg-cluster-v18 -o jsonpath='{.spec.imageName}'>
  postgresql:
    parameters:
      max_connections: "400"   # at least the source's, or WAL replay stops
      shared_buffers: 256MB
  resources:
    requests: {cpu: 100m, memory: 1Gi}
    limits: {memory: 3Gi}
  storage: {size: 80Gi, storageClass: proxmox-lvm-encrypted-sas}
  bootstrap:
    recovery:
      source: origin
      recoveryTarget:
        targetTime: "2026-12-26T18:00:00Z"
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: <ObjectStore in this namespace>
          serverName: pg-cluster-v18
```

Do not add `spec.plugins` with `isWALArchiver` to the scratch Cluster: it
would archive into the bucket. Wait for `kubectl -n <scratch> get cluster pitr`
to show `Cluster in healthy state`, then:

```bash
kubectl -n <scratch> exec pitr-1 -c postgres -- pg_dump -U postgres -Fc -d <db> > <db>.dump
# load into the live cluster as in "Restore Single Database" below
```

Delete the scratch Cluster and its namespace when done.

### Restore from the off-host copy

If Garage or its volume is lost, serve the NFS copy read-only as S3 and point
an ObjectStore at it. `stacks/dbaas/modules/dbaas/files/pg-restore-test.sh`
does exactly this every week (rclone `serve s3` Deployment, ObjectStore
`offsite-copy`, Cluster `restore`); copy its manifests, or run its Job by hand
with a target and read the result:

```bash
kubectl -n dbaas create job --from=cronjob/pg-restore-test pg-restore-test-manual-$(date +%s)
```

The Job deletes the restored Cluster at the end. For a real recovery apply the
same manifests by hand and keep the Cluster. From the Synology, copy
`cloud-buckets/current/pg-cluster-v18-wal` back to NFS first.

### Roll back to before a Renovate bump

Before it applies a `dbaas` or `cnpg` bump, the Renovate rails record a
restore point named after their Job, for example
`rails-postgresql-restore-point-e5b5eff-6845`; the Slack message and the
revert commit name it. To get data from that moment, restore as above with

```yaml
      recoveryTarget:
        targetName: "rails-postgresql-restore-point-e5b5eff-6845"
```

in place of `targetTime`. The name must lie after the base backup the restore
starts from, which holds for 14 days after the bump.

### Roll the whole server back

Restore into a new Cluster in `dbaas` as above (name it, for example,
`pg-cluster-v18-pitr`, with the live Cluster's parameters), check it, then
switch consumers to it the way the major upgrade did: `var.pg_active_cluster`
moves the `postgresql` Services and the CoreDNS answer for `pg-cluster-rw`
(`docs/runbooks/pg-cluster-major-upgrade.md`). Give the new Cluster its own
archive before it takes writes: a new ObjectStore or a new `serverName`. The
plugin refuses to archive into a server name that already holds WAL.

## WAL archive

Alerts: `PGWalArchivingFailing`, `PGBaseBackupStale`,
`PGWalArchiveBucketNearQuota`.

```bash
kubectl -n dbaas get backups                              # newest Completed base
kubectl -n dbaas logs <primary pod> -c plugin-barman-cloud --tail=50
kubectl -n cnpg-system get deploy plugin-barman-cloud     # the plugin itself
kubectl -n garage exec deploy/garage -- /garage bucket info pg-cluster-v18-wal
```

- Archiving failing: Garage down (`GarageDown`), the bucket at its quota, or
  the plugin Deployment down. While archiving fails, `pg_wal` grows on the
  80Gi volume; fix it before the volume fills.
- The plugin runs without leader election (a postrender in `stacks/cnpg`):
  with the default 15 s lease an etcd stall crashed it, and while it is down
  the operator cannot reconcile the Cluster, failover included.
- A base backup runs on a standby and takes about an hour. Start one by hand
  with a `Backup` (`method: plugin`, `pluginConfiguration.name:
  barman-cloud.cloudnative-pg.io`, cluster `pg-cluster-v18`).
- Removing or adding `spec.plugins` on the Cluster restarts the primary in
  place, not by switchover (CNPG 1.30). Do it in a maintenance window.

## Restore test

CronJob `dbaas/pg-restore-test`, Thursday 04:00 UTC, in one of two modes:
`full` on the first Thursday of a month, `check` on the others. A full
restore writes the whole data directory (about 30 GB) to sdd; the check
writes nothing.

Every run, the init container `marker` inserts a row in
`verify_probe.wal_restore_marker` on the live primary, runs `pg_switch_wal()`
and waits up to 10 minutes until `pg_stat_archiver` shows that segment
archived; if not, the run fails. Then the init container `check`
(`files/pg-backup-check.py`, in the Barman Cloud sidecar image) reads the
off-host copy read-only. Its target is 30 minutes before the last successful
`garage-backup` run started (Pushgateway). It picks the newest `DONE` base that
ended before the target and reads its `data.tar.zst` to the end (zstd
checksums, a whole tar with `PG_VERSION` and `global/pg_control`). It then
follows the WAL from the base's `begin_wal`, on the timeline the newest
`.history` file gives for each segment, and requires every segment to be
there and to decompress to 16 MiB, up to the first one archived at or after
the target. A missing segment is named in the log: a restore would stop
there. A check run ends here.

A full run then restores to the same target from the copy into namespace
`pg-restore-test`. The copy is last night's, so this run's marker is checked
by a later full run. Pass: the newest marker at or before the target (usually
last week's) is present, no marker is after it, and `pg_dump` of
`terraform_state` succeeds. A recovery that runs out of WAL before the target
never becomes healthy (Postgres: `recovery ended before configured recovery
target was reached`).

Each run pushes `pg_restore_test_success` and
`pg_restore_test_last_success_timestamp` to the Pushgateway group
`job=pg-restore-test, mode=<check|full>`. Alerts: `PGRestoreTestFailed` (either
mode), `PGRestoreTestStale` (no success of either mode for 8 days, or no full
restore for 36), `PGRestoreTestNeverRun`. Read the Job log (`kubectl -n dbaas
logs job/<newest pg-restore-test job>`; the init steps are `-c marker` and
`-c check`). The log names the mode, the target, the base and the last WAL
segment it reached.

Run it by hand from a copy of the CronJob's Job, with `MODE=full` or
`MODE=check` on the `test` container to choose the mode, and `TARGET_TIME`
(ISO 8601) on the `check` container to choose the target. A leftover Cluster
or Deployment in `pg-restore-test` is deleted by the next full run.

The throwaway Cluster's volume (120Gi) is on
`proxmox-lvm-encrypted-sas-scratch` (reclaim `Delete`), so its LV leaves the
SAS pool with the Cluster; on a Retain class it stays behind as a Released PV.
The class is uncapped: the restore takes about 45 minutes and keeps sdd about
99% busy, so the live primary on the same disks is slow while it runs. That is
why it runs at night and only monthly. A capped volume (300 IOPS / 40 MB/s and
150 / 20 were tried) makes a new backend start take longer than the 5 s
connect timeout CNPG 1.30's full-recovery Job uses to poll
`pg_is_in_recovery()`, so the attempt fails as "instance in recovery". The
script waits up to 3 hours (`READY_TIMEOUT`, Job deadline 4 hours). The
throwaway Cluster runs with `fsync = off`: an fsync can wait behind a
restartpoint's sync, and CNPG's full-recovery Job then misses that 5 s
connect timeout and retries by restoring the base again beside the old data.

### Long-lived migration snapshots — check these for anything older than 14 days
Two uncompressed one-off dumps sit alongside the rolling ones and are **not**
subject to the 14-day retention:

| File | Taken |
|---|---|
| `/mnt/main/postgresql-backup/pre_iscsi_migration.sql` | 3 Mar 2026 |
| `/mnt/main/postgresql-backup/pre-encryption-migration.sql` | 13 Apr 2026 |

They matter because a **silent** data loss is usually older than the rolling
window by the time anyone notices, and the `dump_*` glob used below does not
match them. On 2026-08-15 the `linkwarden` database was found completely empty;
every retained daily dump had already rolled over to schema-only, and the 3 Mar
file was the only surviving copy of the data. Keep both files.

**Diagnostic**: a per-db dump whose byte size is *identical* across many
consecutive days is schema-only — that database is empty, and has been since
before the oldest retained dump. Bisect the two snapshots above to bracket when
the data disappeared.

## Restore the whole cluster (globals + per-database dumps)

Since 2026-11-03 the nightly `postgresql-backup` job no longer writes a single
`pg_dumpall` file. It writes `globals_<ts>.sql.gz` (roles, tablespaces) and one
`pg_dump -Fc --compress=zstd:1` per database under `per-db/<db>/dump_<ts>.dump`. Cloud's
Project databases (`p_*`) go to `cloud-per-db/<db>/dump_<ts>.dump` instead,
apart from the homelab's, because Cloud's backup Jobs read that directory
([cloud.md](cloud.md), "Restore a Project database"). To restore everything
into an empty cluster, load the globals, then each database from both
directories:

```bash
PGPASSWORD=... zcat /backup/globals_<ts>.sql.gz | psql -h 127.0.0.1 -p 5433 -U postgres
for f in /backup/per-db/*/dump_<ts>.dump /backup/cloud-per-db/*/dump_<ts>.dump; do
  PGPASSWORD=... pg_restore --create -h 127.0.0.1 -p 5433 -U postgres -d postgres "$f"
done
```

`terraform_state` is the exception: its dump is `per-db/terraform_state/dump_<ts>.dump.age`, encrypted to the offline age recipient in `state/age-recipient.txt` (ADR-0046, since 2026-12-07). Decrypt it into the pipe; no plaintext touches disk:

```bash
age -d -i age/offline-identity.txt /backup/per-db/terraform_state/dump_<ts>.dump.age |
  PGPASSWORD=... pg_restore --create -h 127.0.0.1 -p 5433 -U postgres -d postgres
```

The identity is in the emergency kit (`age/offline-identity.txt`) and in Vaultwarden ("sops age offline recovery key"). The states inside stay OpenTofu-encrypted, so a Tier-1 stack still needs Vault's transit key `tofu-state` to plan.

`technitium` is restored without the rows of `dns_logs`: since 2026-12-28 its
dump holds the table's definition, indexes, primary key and id sequence, not
its rows (`--exclude-table-data=public.dns_logs`). The table is Technitium's
query log of the last day, and it is UNLOGGED, so the WAL archive and the base
backups do not hold its rows either. ClickHouse `netsec.technitium` holds
every lookup (ADR-0062; `restore-clickhouse.md`). After a restore the table
starts empty and Technitium fills it again.

The full-dump procedure below still applies to the older `dump_*.sql.gz` files,
which age out of the 14-day retention by 2026-11-17.

## Restore from pg_dumpall (dumps before 2026-11-03)

### 1. Identify the backup to restore
```bash
# List available backups (from any node with NFS access)
ls -lt /mnt/main/postgresql-backup/dump_*.sql | head -20

# Or via a pod:
kubectl run pg-restore --rm -it --image=docker.io/library/postgres:16.15-trixie \
  --overrides='{"spec":{"volumes":[{"name":"backup","persistentVolumeClaim":{"claimName":"dbaas-postgresql-backup"}}],"containers":[{"name":"pg-restore","image":"docker.io/library/postgres:16.15-trixie","volumeMounts":[{"name":"backup","mountPath":"/backup"}],"command":["ls","-lt","/backup/"]}]}}' \
  -n dbaas
```

### 2. Get the superuser password
```bash
kubectl get secret pg-superuser -n dbaas -o jsonpath='{.data.password}' | base64 -d
```

### 3. Option A: Restore into existing CNPG cluster
```bash
# Port-forward to the CNPG primary
kubectl port-forward svc/pg-cluster-rw -n dbaas 5433:5432 &

# Restore (decompress and pipe to psql — this will overwrite existing data)
PGPASSWORD=$(kubectl get secret pg-superuser -n dbaas -o jsonpath='{.data.password}' | base64 -d) \
  zcat /path/to/dump_YYYY_MM_DD_HH_MM.sql.gz | psql -h 127.0.0.1 -p 5433 -U postgres
```

### 3. Option B: Rebuild CNPG cluster from scratch
```bash
# 1. Delete the existing cluster
kubectl delete cluster pg-cluster -n dbaas

# 2. Wait for PVCs to be cleaned up
kubectl get pvc -n dbaas -l cnpg.io/cluster=pg-cluster

# 3. Re-apply the cluster manifest (via terragrunt)
cd infra && scripts/tg apply -target=null_resource.pg_cluster stacks/dbaas

# 4. Wait for cluster to be ready
kubectl wait --for=condition=Ready cluster/pg-cluster -n dbaas --timeout=300s

# 5. Restore the dump
PGPASSWORD=$(kubectl get secret pg-superuser -n dbaas -o jsonpath='{.data.password}' | base64 -d) \
  kubectl run pg-restore --rm -it --image=docker.io/library/postgres:16.15-trixie \
  --overrides='{"spec":{"volumes":[{"name":"backup","persistentVolumeClaim":{"claimName":"dbaas-postgresql-backup"}}],"containers":[{"name":"pg-restore","image":"docker.io/library/postgres:16.15-trixie","env":[{"name":"PGPASSWORD","value":"'$PGPASSWORD'"}],"volumeMounts":[{"name":"backup","mountPath":"/backup"}],"command":["/bin/sh","-c","zcat /backup/dump_YYYY_MM_DD_HH_MM.sql.gz | psql -h pg-cluster-rw.dbaas -U postgres"]}]}}' \
  -n dbaas
```

### 4. Verify restoration
```bash
# Check databases exist
PGPASSWORD=$PGPASSWORD psql -h 127.0.0.1 -p 5433 -U postgres -c "\l"

# Check table counts for critical databases
for db in health linkwarden woodpecker claude_memory; do
  echo "=== $db ==="
  PGPASSWORD=$PGPASSWORD psql -h 127.0.0.1 -p 5433 -U postgres -d $db -c \
    "SELECT schemaname, tablename, n_live_tup FROM pg_stat_user_tables ORDER BY n_live_tup DESC LIMIT 5;"
done
```

### 5. Restart dependent services
After restore, restart services that connect to PostgreSQL to pick up fresh connections:
```bash
kubectl rollout restart deployment -n health
kubectl rollout restart deployment -n linkwarden
# ... repeat for all PG-dependent services (excluding trading — disabled)
```

## Restore Single Database (from per-db backup)

Per-database backups use `pg_dump -Fc --compress=zstd:1` (custom format, zstd since 2026-12-28; `pg_restore` 16 or newer reads them, older gzip dumps read as before) and are stored at `/mnt/main/postgresql-backup/per-db/<dbname>/`. `terraform_state` is stored age-encrypted (`dump_*.dump.age`); pipe it through `age -d -i <offline identity>` into `pg_restore` as in "Restore the whole cluster" above. To restore one stack's state, add `-n <stack>` to `pg_restore`. A Cloud Project database (`p_*`) is in `/mnt/main/postgresql-backup/cloud-per-db/<dbname>/`; for those, use [cloud.md](cloud.md), "Restore a Project database".

### 1. List available per-db backups
```bash
ls -lt /mnt/main/postgresql-backup/per-db/<dbname>/

# Or on the NFS host:
ssh root@192.168.1.127 ls -lt /srv/nfs/postgresql-backup/per-db/<dbname>/
```

The newest file may be older than last night: since 2026-12-27 a database whose dump failed or came out empty keeps all its older dumps (the job log says `<db>: no good dump tonight, older dumps kept`), so pick by date, not by position.

### 2. Restore a single database
```bash
# Port-forward to the CNPG primary
kubectl port-forward svc/pg-cluster-rw -n dbaas 5433:5432 &

# Restore single database (drops and recreates objects in that DB only)
PGPASSWORD=$(kubectl get secret pg-superuser -n dbaas -o jsonpath='{.data.password}' | base64 -d) \
  pg_restore -h 127.0.0.1 -p 5433 -U postgres -d <dbname> --clean --if-exists \
  /path/to/per-db/<dbname>/dump_YYYY_MM_DD_HH_MM.dump
```

### 3. Verify
```bash
PGPASSWORD=$PGPASSWORD psql -h 127.0.0.1 -p 5433 -U postgres -d <dbname> -c \
  "SELECT schemaname, tablename, n_live_tup FROM pg_stat_user_tables ORDER BY n_live_tup DESC LIMIT 10;"
```

### 4. Restart the affected service only
```bash
kubectl rollout restart deployment -n <namespace>
```

**Advantages over full restore**: Only the target database is affected. All other databases continue running with their current data.

## Restore One Database's Data Into a Live Schema (from a `pg_dumpall` .sql)

Use this when the per-db `.dump` files are useless (e.g. they have all rolled
over to schema-only) and the data only survives inside a full `pg_dumpall`
snapshot, while the live database already has its schema and is being served.
Verified 2026-08-15 recovering `linkwarden` from `pre_iscsi_migration.sql`.

### 1. Cut the database's section out of the dump
`pg_dumpall` output is one file per cluster, delimited by `\connect` lines:

```bash
# find the section boundaries
grep -n 'connect <dbname>' /backup/pre_iscsi_migration.sql        # start
awk 'NR>$START && /^.connect /{print NR; exit}' /backup/pre_iscsi_migration.sql  # end
awk 'NR>=$START && NR<$END' /backup/pre_iscsi_migration.sql > section.sql
```

Keep only the `COPY <table> (...) FROM stdin;` blocks through their terminating
`\.`, plus the `SELECT pg_catalog.setval(...)` lines so new rows get IDs after
the restored ones. Discard all DDL — the live database already has the schema.

### 2. Load it with FK triggers disabled
`pg_dump` emits COPY blocks in **alphabetical** order, which violates existing
foreign keys (e.g. `AccessToken` before `User`). Rather than hand-maintaining a
topological order, disable the triggers for the load:

```sql
BEGIN;
SET session_replication_role = replica;
-- COPY blocks here
SET session_replication_role = DEFAULT;
-- setval statements here
COMMIT;
```

```bash
kubectl exec -i -n dbaas pg-cluster-2 -c postgres -- \
  psql -d <dbname> -v ON_ERROR_STOP=1 < restore.sql
```

`session_replication_role` needs superuser, which the `postgres` user inside the
CNPG pod has.

### 3. Validate the foreign keys the load skipped
Replica mode bypassed FK checking, so verify it explicitly rather than assuming:

```sql
DO $$
DECLARE r RECORD; n BIGINT; bad INT := 0;
BEGIN
  FOR r IN SELECT conname, conrelid::regclass AS src, confrelid::regclass AS tgt,
        (SELECT string_agg(quote_ident(a.attname), ',' ORDER BY x.ord)
           FROM unnest(conkey) WITH ORDINALITY x(att,ord)
           JOIN pg_attribute a ON a.attrelid=conrelid AND a.attnum=x.att) AS scols,
        (SELECT string_agg(quote_ident(a.attname), ',' ORDER BY x.ord)
           FROM unnest(confkey) WITH ORDINALITY x(att,ord)
           JOIN pg_attribute a ON a.attrelid=confrelid AND a.attnum=x.att) AS tcols
      FROM pg_constraint WHERE contype='f' AND connamespace='public'::regnamespace
  LOOP
    EXECUTE format('SELECT count(*) FROM ONLY %s s WHERE (%s) IS NOT NULL AND NOT EXISTS '
                   '(SELECT 1 FROM ONLY %s t WHERE (t.%s)=(s.%s))',
                   r.src, r.scols, r.tgt, r.tcols, r.scols) INTO n;
    IF n > 0 THEN RAISE WARNING 'ORPHANS % on %', n, r.conname; bad := bad+1; END IF;
  END LOOP;
  IF bad = 0 THEN RAISE NOTICE 'FK integrity OK'; ELSE RAISE EXCEPTION '% FKs have orphans', bad; END IF;
END $$;
```

### Notes
- **Schema drift is tolerated automatically.** `COPY` names its columns, so a
  dump predating a new *nullable* column loads fine and leaves it NULL (the
  2026-08-15 restore crossed a `Link.metaDescription` addition this way). A new
  NOT NULL column without a default would need the value supplied.
- **Do not restore `_prisma_migrations`** (or any migration-history table) from
  a dump older than the live schema — it would tell the ORM that migrations
  already applied are still pending, and the next deploy would try to re-run them.

## Alternative: Restore from sda Backup

If the Proxmox host NFS mount is unavailable but the PVE host itself is accessible:

```bash
# 1. SSH to PVE host
ssh root@192.168.1.127

# 2. Find the latest backup
ls -lt /mnt/backup/nfs-mirror/postgresql-backup/

# 3. Mount sda backup on a pod
PGPASSWORD=$(kubectl get secret pg-superuser -n dbaas -o jsonpath='{.data.password}' | base64 -d)

kubectl run pg-restore --rm -it --image=docker.io/library/postgres:16.15-trixie \
  --overrides='{"spec":{"volumes":[{"name":"backup","hostPath":{"path":"/mnt/backup/nfs-mirror/postgresql-backup"}}],"containers":[{"name":"pg-restore","image":"docker.io/library/postgres:16.15-trixie","env":[{"name":"PGPASSWORD","value":"'$PGPASSWORD'"}],"volumeMounts":[{"name":"backup","mountPath":"/backup"}],"command":["/bin/sh","-c","zcat /backup/dump_YYYY_MM_DD_HH_MM.sql.gz | psql -h pg-cluster-rw.dbaas -U postgres"]}],"nodeName":"k8s-master"}}' \
  -n dbaas
```

## Alternative: Restore from Synology (if PVE host is down)

If the PVE host itself is unavailable:

```bash
# 1. SSH to Synology NAS
ssh Administrator@192.168.1.13

# 2. Navigate to backup directory
cd /volume1/Backup/Viki/nfs/postgresql-backup/

# 3. Copy dump to a temporary location accessible from cluster
# (e.g., via rsync to a surviving node, or restore PVE host first)
```

## Estimated Time
- Restore into existing cluster: ~10 minutes (depends on dump size)
- Full rebuild: ~20-30 minutes
