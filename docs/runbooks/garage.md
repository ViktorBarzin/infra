# Garage runbook

Garage is the S3 store behind Cloud Buckets: one pod in namespace `garage`, cluster-only. How it is built: `docs/architecture/garage.md`. Stack: `stacks/garage`. Before any write below (restart, apply, restore), run `presence claim stack:garage --purpose "<what and why>"`.

## Status

```sh
kubectl --context kubernetes-admin@kubernetes -n garage get pods,pvc,cronjob
kubectl --context kubernetes-admin@kubernetes -n garage exec deploy/garage -- /garage status
kubectl --context kubernetes-admin@kubernetes -n garage exec deploy/garage -- /garage layout show
kubectl --context kubernetes-admin@kubernetes -n garage exec deploy/garage -- /garage bucket list
```

`garage status` lists one healthy node. `layout show` shows one role in zone `dc1`. In Prometheus: `up{job="garage"}`, `cluster_healthy{job="garage"}` (1), `garage_local_disk_avail` and `garage_local_disk_total` per `volume`.

`GarageDown` with a ready pod is a scrape failure: `/metrics` needs no token, so check that the `garage` NetworkPolicy still admits `monitoring` on 3903 and that the Service has an endpoint.

The pod starts with `--single-node`. If it logs that it refuses to start because the layout has other nodes, someone changed the layout by hand; `garage layout show` says how.

## Backup check

Each night `nightly-chain` on the Proxmox host runs CronJob `garage-backup`. Check:

- Prometheus: `time() - backup_last_success_timestamp{job="garage-backup"}` under 26 h, `garage_backup_failed_buckets{job="garage-backup"}` 0.
- The last Job's log: `kubectl -n garage logs job/<name> -c sync` (and `-c prepare`).
- The files: `ssh root@192.168.1.127 'ls /srv/nfs/cloud-buckets /srv/nfs/cloud-buckets/current'`.

Run it by hand: `nightly-chain --only garage-backup` on 192.168.1.127, or `kubectl -n garage create job --from=cronjob/garage-backup garage-backup-manual-$(date +%s)`. A second run on the same day only adds files that day's dated directory lacks; it never replaces the previous night's versions there.

First setup, before the first run: the NFS root must exist.

```sh
ssh root@192.168.1.127 'mkdir -p /srv/nfs/cloud-buckets && chown 10001:10001 /srv/nfs/cloud-buckets && chmod 750 /srv/nfs/cloud-buckets'
```

## Restore a whole bucket by hand

Cloud's `cloud bucket restore` copies one key back. For a whole bucket:

1. Pick the state. `current/<bucket>` is the bucket as of the last run. For the state as of an earlier run, start from `current/` and copy each dated directory over it, newest first, down to the date after the run you want. Objects created after that run stay; delete them by hand if they must go.
2. Make a key that may write the bucket, with the admin token from Vault `secret/garage`:

   ```sh
   kubectl -n garage exec deploy/garage -- /garage key create restore-tmp
   kubectl -n garage exec deploy/garage -- /garage bucket allow --read --write --key restore-tmp <bucket>
   ```

3. Run a temporary pod in `garage` from the stack's `rclone_image`, as uid 10001, with PVC `garage-backup-host` mounted read-only at `/backup`, and the key in `RCLONE_CONFIG_GARAGE_*` env vars (endpoint `http://garage.garage.svc.cluster.local:3900`, region `garage`, `force_path_style=true`). Then:

   ```sh
   rclone copy /backup/current/<bucket> garage:<bucket>
   rclone copy /backup/<YYYY-MM-DD>/<bucket> garage:<bucket>   # each older state, newest first
   ```

4. Delete the pod and the key: `/garage key delete --yes restore-tmp`.

If the bucket itself is gone, Cloud recreates it from the Project (its reconciler owns buckets and keys); restore into the new bucket.

## Key rotation

- **Admin token and RPC secret** (the token is also used by Cloud's reconciler): raise `local.garage_secrets_version` in `stacks/garage/main.tf` by one and apply (`homelab tf apply garage`). Both values are generated again and written to Vault `secret/garage` and `secret/cloud/garage`; no state holds them (ADR-0046). Then force both ExternalSecrets to sync (`kubectl annotate externalsecret -n garage garage-secrets force-sync=$(date +%s) --overwrite`, and Cloud's in namespace `cloud`); Reloader restarts Garage. Requests from the reconciler fail between Garage's restart and its own secret refresh. Only the pod's own CLI uses RPC.
- **App keys**: Cloud's (`cloud:<project>/<service>`); rotate them through Cloud.
- **App bucket keys** (`app:<bucket>`, apps outside Cloud, `local.app_buckets`): raise the bucket's `key_version` in `local.app_buckets` by one and apply. The apply writes a new key id and secret to `secret/garage-apps/<bucket>` and replaces the Job `garage-app-buckets`, which waits until ExternalSecret `garage-app-keys` holds the new version (`APP_KEYS_VERSION`), imports the new key and deletes the old one. The app's ExternalSecret reads the new values within its refresh interval (force it with the `force-sync` annotation, as above). The app's requests fail with the old key from the Job's run until then.

If the Job fails, the apply fails with it. Its log names the admin API call and Garage's answer: `kubectl -n garage logs job/garage-app-buckets`.

## Disk full

`GarageDiskFull` fires above 85% on either volume. pvc-autoresizer grows the PVCs at 80% full (`resize.topolvm.io/threshold` 20%) up to `resize.topolvm.io/storage_limit` (data 100Gi, metadata 30Gi), so the alert usually means a volume reached its limit.

On the metadata volume, a big `db.lmdb` does not mean a lot of metadata. While the daily snapshot is being copied, LMDB cannot reuse freed pages, so the file grows during the copy and never shrinks afterwards; the free pages inside it are reused later. Compare it with the newest compacted copy in `/var/lib/garage/data/snapshots/` (infra#241: 8.3 GB live against 834 MB compacted). The image has no shell. To read the files, mount the PVC read-only in a busybox pod pinned to the same node as Garage (`nodeName`, uid 1000); RWO allows a second pod on the same node.

1. Check the PVCs: `kubectl -n garage get pvc` and the annotations.
2. Before raising a limit, check the SAS thin pool: `ssh root@192.168.1.127 'lvs sas/data'` (`SASThinPoolFilling` warns at 85%) and `/srv/nfs` free space (the backup needs room for current plus 7 nights of changes).
3. Raise `storage_limit` in `stacks/garage/main.tf`, commit, and let CI apply it.

Which Buckets use the space: `/garage bucket info <bucket>` or the admin API `GetBucketInfo`. Shrinking a Bucket is the Project owner's job; each Bucket has a quota from its Size.

## Slow writes: compact the metadata database

Symptom: PutObject, DeleteObjects and ListObjectsV2 take seconds while GetObject and HeadObject stay fast, the readiness probe on `/health` times out, and clients get `ECONNREFUSED` on 3900 while the pod is out of the Service. Look at the metadata volume's disk (the `dm-*`/`sd*` device of `garage-meta-encrypted` on Garage's node in `node_disk_*`): near 100% busy with hundreds of small writes a second, and the SAS pair `sdd` on the PVE host saturated (`HDDSaturated`), while CPU stays low.

Cause: a `db.lmdb/data.mdb` many times its compacted size (see Disk full). LMDB is copy-on-write and allocates from its free pages, so in a file that is mostly free pages each commit writes to scattered places, and the HDD pair sees random 4 KB writes. infra#245: 8.9 GB live, 1.12 GB compacted, PutObject 3 s average. Compaction made the meta volume go from 540 writes/s at 99% busy to about 50 writes/s at 20%.

Fix: an offline compacting copy. S3 is down for the copy. `mdb_copy -c` walks the B-tree, so run on the volume it reads at random: 38 minutes for 8.9 GB on the saturated pool (infra#245), and on 2026-12-27 228 MB of output in 10 minutes from a 3.49 GB file. Copying `data.mdb` into memory first is a sequential read, and compacting from memory is fast: the same file took 5.5 minutes to copy and 8 seconds to compact.

1. `presence claim stack:garage`. Start the tools pod first, so that S3 is down only for steps 3 to 5: alpine, pinned to Garage's node (`nodeName`), mounting `garage-meta-encrypted` at `/meta` and an `emptyDir` with `medium: Memory` at `/work`, `sizeLimit` just above the size of `db.lmdb/data.mdb`. Namespace `garage` allows at most 4Gi memory per container (LimitRange) and 3Gi of memory requests in total (quota), so request 1Gi with a 4Gi limit; a file above about 3.3 GiB does not fit and is compacted from the volume instead. It runs as root for `apk add lmdb-tools`. RWO allows a second pod on the same node.
2. `kubectl -n garage patch deploy garage -p '{"spec":{"replicas":0}}'`. Terraform declares `replicas = 1`; step 6 returns it there.
3. `cp /meta/db.lmdb/data.mdb /work/src/data.mdb`, then `mdb_copy -c /work/src /meta/db.lmdb.compact` (write the output to the volume; the memory disk holds only the source). The volume needs free space for the compacted size. Compare `mdb_stat -a` on both: every table must show the same number of entries.
4. `mv db.lmdb db.lmdb.bloated && mv db.lmdb.compact db.lmdb && chown -R 1000:1000 db.lmdb && chmod 600 db.lmdb/data.mdb`. A `lock.mdb` owned by root stops Garage from opening the database. Delete the tools pod before step 5: a Proxmox CSI volume attaches to one node, and Garage may start on another.
5. `kubectl -n garage patch deploy garage -p '{"spec":{"replicas":1}}'`, then check `/garage status` and `/garage bucket info <bucket>`, and that Postgres WAL archiving caught up (`pg_stat_archiver`, no `.ready` files left in `pg_ls_archive_statusdir()`).
6. Delete `db.lmdb.bloated` once Garage has run cleanly for a day. Until then, rolling back is the same swap in reverse.

## Slow writes with a compact database: the GC echo

Symptom: as above, but `db.lmdb/data.mdb` is near its compacted size, `mdb_stat -r` shows no long-held reader, and the metadata disk stays near 100% busy with no S3 traffic at all. Then the writes are Garage's own background work. `kubectl -n garage exec deploy/garage -- /garage worker list` shows large queues on `object GC`, `version GC`, `block_ref GC` and the matching `Merkle` workers.

Cause: every deleted object leaves tombstones in `object`, `version` and `block_ref`, and Garage removes them 24 h later. A bulk delete (wrongmove's hourly `enrich.images.prune`, tens of thousands of objects a run) therefore comes back as a second burst of metadata writes a day later, about a dozen scattered 4 KB page writes per LMDB commit. infra#246: the GC of the 2026-12-02 prune started at 16:21 the next day and drove the volume to 1,780 writes/s at 98% busy while clearing about 17 queue items a second. It also saturated the SAS pair that the CNPG, Redis and Immich databases share.

Compaction does not help here. It is an IO-capacity limit of the HDD pool. What helps is less delete churn from the writer, or faster storage for the metadata volume. The memory limit (3Gi) keeps the database cached so that LMDB's reused pages coalesce before writeback.

## Metadata disk busy during uploads

Symptom: the metadata volume does tens to hundreds of writes a second while S3 traffic looks light (a few requests a second, mostly HeadObject) and every worker in `/garage worker list` is idle. The writes come from the uploads themselves, not from a background job.

Cause: for each block of an upload, Garage rewrites the object's `version` entry and inserts a `block_ref`, and each of those is an LMDB transaction of scattered 4 KB pages. Count the metadata rows per upload and the disk writes per row:

```sh
homelab metrics query 'sum(rate(table_put_request_counter{job="garage"}[30m])) / sum(rate(api_s3_request_counter{job="garage",api_endpoint=~"PutObject|UploadPart"}[30m]))'
homelab metrics query 'sum by (table_name) (rate(table_put_request_counter{job="garage"}[30m]))'
```

For the disk side, join `node_disk_writes_completed_total{job="proxmox-host"}` with `node_disk_device_mapper_info` on the `garage-meta-encrypted` LV (`kubectl -n garage get pvc` gives the volume name in the LV name). Measured on 2026-12-26: 30 to 45 metadata-disk writes per table row, and about 25 rows per WAL segment at the old 1 MiB `block_size` (11-13 blocks each). `block_size = "16MiB"` makes a segment one block, about 8 rows. Objects under 1 MiB (wrongmove, tatkovagradina, langfuse) are one block at any size, so their cost is per object: a bulk PUT run of small objects still shows here.

`block_size` applies to new uploads only. Changing it restarts Garage (Reloader) and leaves existing objects as they are.

## Storage cost

For B GiB of objects of which C GiB change or are deleted each night:

| Copy | Size |
|---|---|
| Garage data PVC (SAS pool, encrypted) | B, plus up to three compacted metadata snapshots (about 0.5% of B each) |
| Garage metadata PVC | about 0.5% of B compacted, and several times that after a snapshot under heavy writes (see Disk full) |
| Host `lvm-pvc-snapshot`, 3 days | changed blocks only |
| Host `daily-backup` file copy on sda, 4 weekly generations, hardlinked | none: the data PVC since 2026-12-05, because the NFS copy below holds every object; the metadata PVC since 2026-12-28, because it restores nothing without the data blocks |
| NFS `/srv/nfs/cloud-buckets` | B for `current/`, plus up to 7 C for the dated directories; up to 8 B if every object changes every night |
| sda, `nfs-mirror` of the above | the same as NFS. A new dated directory is first hard-linked to sda's `current/`, so its objects are not copied again |
| Synology, `offsite-sync-backup` (a legacy name for the On-site copy job) | the same as NFS, sent as changed files, with the same hard-link step for a new dated directory |

So each GiB in Garage costs roughly 3 to 4 GiB across the host, more for Buckets whose objects are rewritten often.

The Postgres WAL archive, bucket `pg-cluster-v18-wal` (quota 160 GiB), is the largest bucket: up to 4 weekly base backups and 28 days of WAL, about 130 GB at its weekly peak. It is marked `history = false` in `local.app_buckets`, so the backup keeps only `current/` for it (`NO_HISTORY_BUCKETS` in `files/backup_sync.sh`): its objects never change and its deletes are the plugin's retention. Its cost is B on the SAS pool, B on NFS, B on sda and B on the Synology, so about 4 GiB per GiB with no dated copies. Up to 8 copies of a changed object exist on NFS, and again on sda and the Synology. Each byte crosses to sda and to the Synology once: the night it lands in `current/`.
