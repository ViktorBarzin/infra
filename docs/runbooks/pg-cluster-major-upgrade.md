# pg-cluster major upgrade (blue-green) and rollback

Last updated: 2026-12-07 (PG16 copy deleted; the PG18 per-database dumps are the only fallback)

The shared CNPG cluster in `dbaas` moved from PostgreSQL 16 to 18 by building a
second cluster next to the first and switching consumers over, rather than
upgrading in place. The PG16 cluster stayed as a read-only copy so a rollback
was a variable change, not a restore. It was hibernated on 2026-10-19 and
deleted on 2026-12-07 (Viktor's decision): its volume was the last plaintext
copy of every database as of October, including the old Terraform state. A
rollback to PG16 is no longer possible; recover from the nightly per-database
dumps (`docs/runbooks/restore-postgresql.md`).

## Layout after the 2026-10-15 cutover

| Piece | Value |
|---|---|
| Active cluster | `pg-cluster-v18`: PG 18.6, PostGIS 3.6.4, pgvector 0.8.7, image `ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18-pgvector0.8.7-20261117` (pinned by digest; the 2026-11-17 rebuild with `vector` trusted; before it, `18-pgvector0.8.7-20261019`) |
| Rollback copy | none since 2026-12-07. `pg-cluster` (PG 16.9, read-only, hibernated from 2026-10-19) was deleted with its Services, Secrets, PVC `pg-cluster-1`, PV `pvc-721453d8-...` and LV `pve/vm-9999-pvc-721453d8-...` (35 GiB) |
| The switch | `var.pg_active_cluster` in `stacks/dbaas/modules/dbaas/main.tf` |
| What follows the switch | the `postgresql` and `postgresql-lb` (10.0.20.200) Services, the `pg_*_db` provisioners, the backup CronJobs (host `postgresql.dbaas`) |
| `pg-cluster-rw` | CoreDNS (`stacks/technitium/modules/technitium/main.tf`, Corefile `.:53` block) answers `pg-cluster-rw.dbaas.svc.cluster.local` with the `postgresql` Service, so the roughly 40 consumers that have `pg-cluster-rw` in their DSNs follow the switch too. No `pg-cluster-rw` Service exists since 2026-12-07; the name lives only in this rewrite, so the rewrite must stay |
| Superuser password | `pg-cluster-v18` reads it from the `pg-superuser` secret, first copied from `pg-cluster-superuser` without owner references. `pg-cluster-superuser` was deleted with the PG16 cluster on 2026-12-07; every reader uses `pg-superuser` |
| Image source | `claude-memory-mcp` repo, `deploy/infra/Dockerfile.pgvector`, built by its `pgvector-image.yml` GitHub Actions workflow (manual dispatch) |

```mermaid
flowchart LR
  apps[apps with pg-cluster-rw in DSN] -->|CoreDNS rewrite| svc[Service postgresql.dbaas]
  apps2[apps with postgresql.dbaas in DSN] --> svc
  tf[Terraform state backend 10.0.20.200] --> lb[Service postgresql-lb]
  svc -->|selector cnpg.io/cluster = var.pg_active_cluster| v18[(pg-cluster-v18 PG18)]
  lb --> v18
```

The `pg-cluster-ro` and `pg-cluster-r` Services went with the PG16 cluster; no
consumer used them. Use `pg-cluster-v18-ro` for replica reads.

## Rollback to PG16 (no longer possible)

The rollback steps applied while the PG16 copy existed: wake it, point
`var.pg_active_cluster` back at `pg-cluster`, lift its read-only setting and
make PG18 read-only. The copy was deleted on 2026-12-07, so there is nothing to
roll back to. A failed PG18 is recovered from the per-database dumps in
`/srv/nfs/postgresql-backup/per-db/` (`docs/runbooks/restore-postgresql.md`).
For the next major, keep the old cluster in the same way until the new one has
run long enough, and write its rollback steps here.

## How the copy was made

CNPG's `initdb.import` (monolith) restores with `--no-owner --no-privileges`,
which collapses object ownership and drops GRANTs, so it was not used. Instead:

1. `pg_dumpall --globals-only` from the PG16 primary, minus the
   `postgres`, `streaming_replica` and `app` roles that CNPG manages, applied
   with `psql` (only "role already exists" errors are expected).
2. Per database: `pg_dump -Fd -j 2` from the PG16 primary's pod IP, then
   `pg_restore --create -j 2` into PG18, then `ANALYZE`. The PG18 client tools
   in the new pod do both ends.
3. `GRANT CONNECT ON DATABASE postgres TO uptime_kuma_probe` (the `postgres`
   database is CNPG's and is not copied).

Timings on 2026-10-15: a sequential rehearsal while PG16 was live took 23
minutes (dawarich 377 s, technitium 368 s, health 99 s, woodpecker 78 s). The
final copy ran in three lanes (dawarich, technitium, the rest) and took 31
minutes, because the lanes competed for the same disks (dawarich alone took
1,833 s). Sequential is faster on this storage. The write window ran from
18:54 to 19:33 UTC.

## Freezing the old cluster: what the GUC does not stop

- `default_transaction_read_only=on` blocked every tenant except authentik,
  which kept writing to the frozen PG16 cluster (sessions, tasks, permissions).
  The row-count comparison caught it. Stop authentik's database access during
  the freeze: since 2026-12-28 its server and worker also connect straight to
  the primary (the direct path for LISTEN, locks and the channel layer), so
  scale `authentik/pgbouncer`, `goauthentik-server` and `goauthentik-worker`
  to 0 and terminate its backends, copy authentik last, and scale them back
  after the flip.
- Apps that refresh OAuth tokens during the window cannot save the new token.
  On 2026-10-15 Woodpecker refreshed viktor's Forgejo token at 19:10, could not
  store it, and then failed with `token was already used` until a fresh login
  at ci.viktorbarzin.me. Check `users.expiry` in the woodpecker database before
  a freeze and keep the window shorter than the time left.
- Vault's static-role rotations (for example `pg-terraform-state`, weekly) fail
  while the cluster is read-only and catch up afterwards. A rotation between
  the copy and the flip would land only on the old cluster, which is why the
  globals are copied again inside the window.
- While the old cluster keeps running, two pods carry
  `cnpg.io/instanceRole=primary`. Anything that picks a pod by that label alone
  can land on the frozen cluster and read stale data. On 2026-10-15
  `homelab k8s db` did exactly that, and the tv (then f1-stream) viewing record looked
  empty from 18:11 UTC although every row was on PG18. Since CLI v0.27.2 the
  verb follows the `postgresql` Service's selector. Read the new cluster with
  `homelab k8s db` (or `kubectl exec pg-cluster-v18-1`) when comparing.

A comparison of the two clusters after the copy (database owners, extensions,
object counts per kind, table owners, table ACLs, sequence values, exact row
counts per table, roles and memberships) showed these expected differences:

- extension versions follow the new image (pgcrypto 1.4, pg_buffercache 1.6,
  vector 0.8.7, postgis 3.6.4);
- constraint counts are higher on PG18, which records NOT NULL constraints in
  `pg_constraint`;
- database ACLs that equalled the default (`=Tc/owner, owner=CTc/owner`) come
  back as the default (empty);
- SCRAM password hashes for `postgres` differ (same password, new salt).

## Restore test of the nightly PG18 dump (2026-10-19)

The design's condition for retiring the rollback copy was a restore test of the
PG18 nightly backups. The full `pg_dumpall` from 2026-10-19 00:00 UTC
(`/srv/nfs/postgresql-backup/dump_2026_10_19_00_00.sql.gz`, 1,014,190,479
bytes, written by the `postgresql-backup` CronJob on the 18.6 client) was
copied into a throwaway Job in `dbaas` (image
`ghcr.io/viktorbarzin/cnpg-postgis-pgvector:18-pgvector0.8.7`, emptyDir, NFS
backup PVC mounted read-only) and restored with `psql`:

- The restore finished with one error, `role "postgres" already exists`,
  which every `pg_dumpall` restore into a fresh server prints.
- 39 databases on both sides. For the 34 databases that hold tables, the
  table count matched the live cluster in every one (1,490 tables).
- The five largest tables of each of those databases (149 tables) were
  counted with `count(*)` on the restore and on the live replica
  `pg-cluster-v18-1` (live counts taken 14 h after the dump). 112 matched
  exactly. 31 had fewer rows in the dump and 6 more, all consistent with the
  14 h of writes and retention pruning between the dump and the count
  (largest: `technitium.dns_logs` 12,122,560 restored against 12,179,162
  live, `dawarich.points` 1,858,141 against 1,866,734, `f1_stream.watch_samples` (now `tv`)
  75,539 against 92,760).
- Every per-database dump from 00:15 UTC (38 files in
  `/srv/nfs/postgresql-backup/per-db/`) read back with `pg_restore -l`.

The restore took 3 h 1 min, most of it index builds on `dawarich.points`
while the Proxmox HDD was saturated by other load; the test paused itself
whenever etcd WAL fsync p99 went above 2-3.5 s. Notes for a repeat: start the
scratch server with `-c dynamic_shared_memory_type=mmap -c
max_parallel_maintenance_workers=0`, because the container's 64 MB `/dev/shm`
otherwise fails parallel index builds, and use the cluster's own image so
PostGIS and pgvector load.

## Next major

1. Build the image for the new major: bump `PG_MAJOR`, the base tag and
   `PGVECTOR_VERSION` in `deploy/infra/Dockerfile.pgvector` and the tag in
   `.github/workflows/pgvector-image.yml` (claude-memory-mcp), push to Forgejo,
   wait for the GitHub mirror, dispatch the workflow. CNPG publishes PostGIS
   bases only under full-minor tags such as `18.6-3.6.4-standard-trixie`.
2. Add a `pg-cluster-v<major>` resource next to the active one, copy, compare,
   freeze the old one, copy again, flip `var.pg_active_cluster`, as above.
3. Move the backup CronJob image and `PG_IMAGE` in `stacks/dbaas/verify.sh` to
   the new major in the same change; `pg_dump` refuses a newer server.

## Deleting the PG16 copy (2026-12-07)

Viktor approved the deletion after seven weeks on PG18. The checks first:
nothing in the cluster referenced the old Services (no endpoints since
2026-10-19), its Secrets or its ClusterIPs; `pg-cluster-rw` resolved to the
`postgresql` Service through the CoreDNS rewrite; and the 2026-12-07 06:08 UTC
run of `postgresql-backup` had dumped all 57 databases of `pg-cluster-v18`.

`null_resource.pg_cluster` only ran `kubectl apply`, so removing it from the
configuration would have left the Cluster running. A `removed` block with
`lifecycle { destroy = true }` and a destroy-time `local-exec` ran
`kubectl delete clusters.postgresql.cnpg.io pg-cluster`; a destroy-time
provisioner may reference only `self`, so it found the kubeconfig as
`${path.root}/../../config`. CNPG then deleted the three Services, five
Secrets, the PodDisruptionBudget, the ServiceAccount, Role and RoleBinding,
and PVC `pg-cluster-1` through owner references. The PV
`pvc-721453d8-2602-41ac-a519-3241002161f9` stayed `Released` (reclaim policy
`Retain`); it was deleted with `kubectl delete pv`, and its LV with
`lvremove pve/vm-9999-pvc-721453d8-2602-41ac-a519-3241002161f9` on the Proxmox
host after checking that no VM config listed it. The thin pool went from
72.27% to 72.00%. The removed block was dropped once the apply had run. The two
replica PVs released at the 2026-10-15 scale-down (`pvc-fea47629`,
`pvc-ba045c5d`) had no PV object and no LV left by then; the 2026-11-10 orphan
volume cleanup had already removed them.

## Open items

- Immich runs its own Postgres (`immich-postgresql`, PG15 with VectorChord) and
  was not part of this upgrade. The `immich` database in pg-cluster had no
  connections at the cutover and was copied as-is.
