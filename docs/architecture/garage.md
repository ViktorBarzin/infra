# Garage

Garage is the S3 store behind Cloud Buckets (cloud render-parity item B25). It runs in namespace `garage`, inside the cluster only: Viktor's decision V6 is cluster-only S3, with Apps proxying uploads, and no public S3 host. Cloud's reconciler makes the buckets, keys and quotas through Garage's admin API; Apps talk S3 to it. Stack: `stacks/garage`. Runbook: `docs/runbooks/garage.md`.

## What runs where

```mermaid
flowchart LR
  A["Project App pods<br/>p-* namespaces"] -->|S3 :3900| G["Deployment garage<br/>1 pod, ns garage"]
  C["cloud console,<br/>restore Jobs"] -->|S3 :3900| G
  R["cloud-reconciler,<br/>console"] -->|admin API :3903<br/>buckets, keys, quotas| G
  P["Prometheus<br/>ns monitoring"] -->|/metrics :3903| G
  B["CronJob garage-backup"] -->|S3 read + admin| G
  B -->|rclone sync| N[("NFS /srv/nfs/cloud-buckets")]
  W["app pods outside Cloud<br/>e.g. ns wrongmove"] -->|S3 :3900| G
  J["Job garage-app-buckets"] -->|admin API :3903<br/>app buckets, keys, quotas| G
  G --- M[("PVC garage-meta-encrypted<br/>LMDB")]
  G --- D[("PVC garage-data-encrypted<br/>blocks")]
```

| Piece | Where | Notes |
|---|---|---|
| Server | Deployment `garage` (1 replica, Recreate, memory limit 3Gi so the whole `db.lmdb` fits in page cache, readiness timeout 5 s, infra#246), `docker.io/dxflrs/garage:v2.6.0` pinned by digest, uid 1000, labels `app=garage` and `app.kubernetes.io/name=garage` | `files/garage.toml`. Started with `--single-node`: on the first start it assigns its own layout (zone `dc1`, capacity = the data volume's size) and later starts change nothing. `replication_factor = 1`, `db_engine = "lmdb"`, a metadata snapshot every 24 h in `data_dir/snapshots` (`metadata_snapshots_dir`; on the data volume so that a snapshot cannot fill the metadata volume, infra#241), `block_size = "16MiB"` (Garage writes metadata for every block of an upload, so a WAL segment takes one block instead of 11-13; see the runbook, "Metadata disk busy during uploads") |
| Endpoints | Service `garage`: `s3` 3900, `admin` 3903 | `http://garage.garage.svc.cluster.local:3900` (S3, region `garage`, path-style), `http://garage.garage.svc.cluster.local:3903` (admin API v2, `/health`, `/metrics`). No Ingress, no DNS record, no Cloudflare entry. RPC 3901 is not on the Service |
| Metadata | PVC `garage-meta-encrypted`, `proxmox-lvm-encrypted-sas`, 1Gi, autoresizer (grows at 80% full) to 30Gi | Never on NFS: LMDB needs working locks and fsync. While a snapshot is being copied, LMDB cannot reuse freed pages, so under heavy writes `db.lmdb` grows to several times its compacted size and never shrinks afterwards. It reached 8.3 GB against 834 MB compacted on 2026-12-03, hence the 30Gi limit |
| Data | PVC `garage-data-encrypted`, `proxmox-lvm-encrypted-sas`, 20Gi, autoresizer (grows at 80% full) to 260Gi | Sized on 2026-11-21 from the SAS thin pool: 537.6 GiB, 189.6 GiB written, about 240 GiB below the then 80% `SASThinPoolFilling` line, so 100Gi. Raised to 260Gi on 2026-12-26 for the Postgres WAL archive (bucket `pg-cluster-v18-wal`, peak about 130 GB); the pool reaches 74-82% at that peak and `SASThinPoolFilling` moved to 85% |
| Credentials | Vault `secret/garage` (`rpc_secret`, `admin_token`) and `secret/cloud/garage` (`admin_token`, `admin_url`, `s3_url`) | Both written by `stacks/garage` from ephemeral `random_bytes`/`random_password` through the write-only `data_json_wo`, so no plan or state holds them (ADR-0046); Vault is written only when `local.garage_secrets_version` changes. The pod reads `secret/garage` through ExternalSecret `garage-secrets` as the env vars `GARAGE_RPC_SECRET` and `GARAGE_ADMIN_TOKEN` (Garage refuses secret files a group can read, which a Kubernetes secret volume with fsGroup is). Cloud reads `secret/cloud/garage` through its own ExternalSecret. CI's Vault policy `ci` may write both paths |
| Backup | CronJob `garage-backup` (suspended, run by `nightly-chain`), PV/PVC `garage-backup-host` on `/srv/nfs/cloud-buckets` | See "Backup" below |
| Monitoring | Scrape job `garage` (Prometheus, no token: `metrics_require_token = false`, the NetworkPolicy is what limits who reads `/metrics`), alert group `Garage`, Uptime Kuma TCP monitor `Garage S3 (garage)` | `GarageDown`, `GarageDiskFull`, `GarageBackupStale`, `GarageBackupNeverRun` |

## Who may connect

NetworkPolicy `garage` (Kubernetes, default tier) polices ingress only:

| Port | From |
|---|---|
| 3900 S3 | every namespace labelled `cloud.viktorbarzin.me/managed=true`; all of namespace `cloud` (console, reconciler, `cloud bucket restore` Jobs); `garage` (the backup); `uptime-kuma` (its TCP monitor); the namespace of each app bucket (`local.app_buckets`: `wrongmove`, `ha-fleet-backups`, `tatkovagradina`, `basket`, `langfuse`, `dbaas`) |
| 3903 admin | pods `app in (cloud, cloud-reconciler)` in `cloud`; `monitoring`; `garage`; the node network 10.0.20.0/24 (the kubelet's readiness probe on `/health`) |

A Project pod passes Calico tier `cloud` first. The Project egress floor there denies other namespaces unless a rule passes them; the Pass to Garage 3900, and the Project policy that allows it only for Projects with a Bucket, belong to Cloud's Bucket kind (cloud B26a, `stacks/cloud`). Every admin call except `/health` and `/metrics` needs the admin token; `/metrics` is open to whoever reaches 3903.

## Buckets and keys

Cloud owns them: bucket global aliases `p-<project>-<service>-<10 hex>`, keys named `cloud:<project>/<service>`, quotas from the Bucket's Size. Garage accepts global aliases that are valid S3 bucket names: lowercase letters, digits, dashes and dots, 3 to 63 characters. A quota is `maxSize` in bytes; a PUT that would pass it gets HTTP 403, S3 code `AccessDenied`, message `Forbidden: Bucket size quota is reached, ...` (checked per object before the write, `tests/garage.test.sh`).

One key belongs to this stack: `cloud-backup`, read only, granted on every bucket by the backup each night. Cloud must not delete or change it.

An app deployed from its own stack, outside Cloud, gets its bucket from this stack instead (`local.app_buckets` in `stacks/garage/main.tf`): bucket `wrongmove`, quota 50 GiB, for the realestate-crawler worker, bucket `ha-fleet-backups`, quota 10 GiB, for the HA fleet's backup store (`stacks/ha-fleet-backups`, `docs/architecture/ha-fleet.md`, "Backups"), bucket `tatkovagradina`, quota 10 GiB, for the shop demo's product and review photos (`stacks/tatkovagradina` `bucket.tf`), and bucket `pg-cluster-v18-wal`, quota 160 GiB, namespace `dbaas`, for the WAL archive and base backups of `pg-cluster-v18` (`docs/runbooks/restore-postgresql.md`). The backup copies `pg-cluster-v18-wal` without dated directories (`history = false`). Through the HA fleet store's WebDAV front a write past the quota answers 405, not 403. Terraform makes the key id (`GK` and 12 random bytes in hex, the form Garage's own keys take) and secret as ephemeral values, and writes the app's S3 settings write-only to Vault `secret/garage-apps/<bucket>` when the bucket's `key_version` changes (`S3_ENDPOINT`, `S3_REGION`, `S3_BUCKET`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`), which the app's stack reads with an ExternalSecret. ExternalSecret `garage-app-keys` copies the key ids and secrets, with `APP_KEYS_VERSION`, into the garage namespace. The Job `garage-app-buckets` (`files/app_buckets.py`, tests in `tests/garage/app_buckets_test.py` and `tests/garage/garage_test.py`) waits until that Secret holds the apply's key versions, then makes the bucket, sets its quota and its lifecycle rule, imports the key as `app:<bucket>` with read and write on that bucket, and deletes any older `app:<bucket>` key. Terraform runs it again when the script, the map or a key version changes, and a failed run fails the apply. It never touches `cloud:` keys or `cloud-backup`. App buckets have a global alias, so the nightly backup copies them too.

Every app bucket carries one lifecycle rule, `abort-incomplete-multipart-uploads`: a multipart upload still unfinished 1 day after it began is aborted and its parts freed (`local.app_bucket_abort_incomplete_upload_days`, since 2026-12-27). The Job sets it through the admin API (`UpdateBucket` with `lifecycleRules`), because over S3 `PutBucketLifecycleConfiguration` needs the owner bit, which app keys never get. The rule list replaces whatever the bucket had. Garage's lifecycle worker applies the rules once a day at midnight UTC (`use_local_tz` is unset), so an upload begun on day D is aborted at the run that starts day D+2. The rule exists because a failed barman-cloud base backup on 2026-12-26 left about 1.1 GB of parts in `pg-cluster-v18-wal`, and nothing else removes them. Cloud Buckets get no rule from this stack. Check one bucket: `GetBucketInfo` shows `lifecycleRules` and the `unfinishedMultipartUploads*` counters, and `garage worker get lifecycle-last-completed` inside the pod shows the last run's date.

## Backup

`files/backup_prepare.py` (Python image) lists the buckets with the admin token, makes sure `cloud-backup` can read each, and hands the key and the bucket list to `files/backup_sync.sh` (rclone image, uid/gid 10001) in a memory-only volume. For every bucket:

```
rclone sync garage:<bucket> /backup/current/<bucket> --backup-dir /backup/<YYYY-MM-DD>/<bucket>
```

rclone copies at most 40 MB/s (`RCLONE_BWLIMIT`) and the sync container may use 4Gi, the namespace maximum. The files it writes to NFS sit in its memory cgroup as dirty page cache until NFS takes them, and NFS has no per-cgroup writeback throttling: only the node-wide dirty limit (about 4 GB on a worker) slows the writer. A new ~10 GB base backup in `pg-cluster-v18-wal` therefore OOM-killed the container at 512Mi and again at 2Gi (2026-12-27, 1.78 GB dirty against 60 MB of rclone).

For `wrongmove`, `images/` is synced from an inventory instead (since 2026-12-27): one recursive listing with digest, size and upload time per key, compared with the receipt `/backup/.wrongmove-images` from the last good run, so only new or changed keys are copied and only vanished keys are moved to the dated directory, without a per-key HeadObject. The receipt is deleted before any change and written again only after a second Garage listing matches the first and the files on disk match it. The disk side of that check is the run's first share listing with the keys it copied or moved replaced by a stat of just the copied files (`--files-from-raw --no-traverse`): nothing else writes under `images/`, and a second listing of all 173k files over NFS cost 52-65 s a night. An unexpected key, a missing digest or a listing that changed during the run falls back to the plain `rclone sync` of the whole bucket; no receipt means a full `--checksum` sync. A failed merge of a dated directory now fails the run instead of a warning.

Layout under `/srv/nfs/cloud-buckets` (a contract: Cloud's `cloud bucket restore` reads it):

- `current/<bucket>/<key>`: the mirror as of the last run.
- `<YYYY-MM-DD>/<bucket>/<key>`: what that run (UTC date) overwrote or deleted, so the version the run before it had copied. A night that changed nothing makes no directory.
- A bucket that is gone from Garage moves whole from `current/` into that night's dated directory, so it ages out like a deleted object.
- The newest 7 dated directories stay; older ones are deleted in the same run. Retention counts directories, not days.

So an object that changes every night has up to 8 copies on NFS. Directory names are the bucket's global alias. The root is `10001:10001`, mode 750; files inside are written by uid 10001 with umask 022. A restore Job runs as uid 10001 and mounts the root read-only.

The CronJob carries `backup.viktorbarzin.me/nightly-chain=daily` and `suspend = true`: the Proxmox host's `nightly-chain` starts it from 00:00 UTC with the other dumps, before `nfs-mirror` copies `/srv/nfs` to sda and `offsite-sync-backup` (a legacy name for the On-site copy job) to the Synology (`docs/architecture/backup-dr.md`). It pushes `backup_last_success_timestamp{job="garage-backup"}` only when every bucket synced, plus `garage_backup_buckets`, `garage_backup_failed_buckets`, `garage_backup_duration_seconds` and `garage_backup_last_run_timestamp`. Since 2026-12-26 it also pushes `garage_bucket_bytes`, `garage_bucket_objects` and `garage_bucket_quota_bytes` (0 = no quota) per bucket, read from the admin API by `files/backup_prepare.py`, because Garage's `/metrics` has no per-bucket size; `PGWalArchiveBucketNearQuota` reads them for `pg-cluster-v18-wal`.

Both Garage PVCs are in the host's `lvm-pvc-snapshot` (3 days). `daily-backup` (weekly file copies, 4 weeks) copies neither: `garage-data` since 2026-12-05, because this NFS mirror already holds every object and its raw copy timed out at 30 minutes three nights running; `garage-meta` since 2026-12-28, because it only indexes the data blocks, which no copy outside the host holds. The NFS mirror is the one to restore objects from.

On sda and on the Synology, `nfs-mirror` and `offsite-sync-backup` fill each new dated directory with hard links to their own `current/` copies before they sync it (`rsync --link-dest=../current`). The objects in it were in `current/` the night before, so this step keeps rsync from copying them again (30k objects, 2.5 GB, on 2026-12-05). The layout on NFS is unchanged.

## Limits

- One node: a node drain or a pod restart stops S3 for every App until the pod is back (about 10 s plus volume attach). Garage supports more nodes; adding one means a layout change and `replication_factor` above 1, and `--single-node` then refuses to start.
- The layout capacity is the data volume's size at first start. With one node it only places partitions; it does not cap writes. The PVC's free space does.
- A second backup run on the same day stages what it replaces in `.staging/` and moves into that day's directory only the files it lacks (`rclone move --ignore-existing`), so the dated copy stays the previous night's version. A `.staging/` left by a killed run is merged at the next start. The Job does not retry (`backoff_limit = 0`); the next night does.
