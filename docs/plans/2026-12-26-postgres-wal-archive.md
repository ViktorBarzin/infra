# Postgres: WAL archive and weekly base backup instead of nightly full dumps

Status: approved 2026-12-26 after two blind challengers; their findings are folded in below. Decisions are Viktor's from the 2026-12-26 session.

## Why

The nightly `dbaas/postgresql-backup` CronJob dumps all 64 databases of `pg-cluster-v18` in full, one after the other, every night: 45 to 65 minutes, 6.3 GB written, and it sets the length of the whole nightly chain. Most of the data does not change between nights (18 of 64 databases had no writes in 7 days), and a nightly dump can only restore to the night before.

## Decisions (settled)

1. Continuous WAL archive plus a weekly base backup, with the CloudNativePG Barman Cloud plugin, to a bucket in the in-cluster Garage.
2. Point-in-time restore window: 14 days (`retentionPolicy: "14d"` on the ObjectStore). Viktor kept 14 days knowing the cost the challengers measured: barman keeps the newest base older than the window, so up to 4 bases and 28 days of WAL, about 130 GB in Garage; the SAS thin pool (538 GB, 57.6%, volume group 16.75 GB free, cannot grow) reaches 74-82% at peak; Postgres backup bytes across Garage, NFS, sda and the Synology go from about 246 GB to 485-685 GB.
3. The nightly `pg_dump` stays until the automated restore test (step 7) has passed 3 weeks running. Then the dump of every database, Cloud Project `p_*` databases included, runs weekly (Sunday), and Cloud's console and help text change from "Nightly, kept for 14 days" to weekly (cloud repo).
6. The base backup and WAL archive hold `terraform_state` without the age layer the dump adds. Accepted: the states inside stay OpenTofu-encrypted. Recorded as an ADR-0046 amendment.
4. Every table of every database stays in the backup; wrongmove gets no exclusions.
5. MySQL and the Immich Postgres keep their nightly dumps for now.

## Facts measured on 2026-12-26

| Fact | Value | Source |
|---|---|---|
| CNPG operator | 1.30.2, chart 0.29.2, `stacks/cnpg/modules/cnpg/main.tf` | plugin needs 1.30 or later |
| Cluster | `dbaas/pg-cluster-v18`, 2 instances, PG 18, image `cnpg-postgis-pgvector:18-...`, `spec.backup` null, no `plugins` | `kubectl get cluster` |
| `archive_mode` | `on`, `archive_command` is CNPG's `wal-archive` with nothing configured behind it | `SHOW` |
| Database size | 45 GB total; technitium 18 GB, wrongmove 9.7 GB, dawarich 6.8 GB | `pg_database_size` |
| WAL written | 4 to 9 GB a day (12-12..12-25), `wal_compression=zstd` | `cnpg_collector_wal_bytes` |
| Data volumes | `proxmox-lvm-encrypted-sas`, 80Gi each; SAS thin pool 538 GB, 57.6% used | lvs |
| Garage | v2.6.0, data PVC `garage-data-encrypted` on the same SAS pool (request 20Gi, autoresize to `storage_limit` 100Gi), app buckets in `local.app_buckets` in `stacks/garage/main.tf` | |
| cert-manager | not installed | `kubectl get crd` |
| Garage storage cost | each GiB in Garage is about 4 to 5 GiB across the host (Garage, NFS `cloud-buckets/`, sda mirror, Synology) | `docs/runbooks/garage.md` "Storage cost" |
| Tier-1 OpenTofu states in `terraform_state` | AES-GCM encrypted by OpenTofu (ADR-0046); the nightly dump adds age on top | `docs/agents/terraform.md` |

## Design

```
pg-cluster-v18 primary
  └─ barman-cloud sidecar (plugin)
       ├─ WAL segments, as each fills (archive_timeout 5 min)  ─┐
       └─ base backup, Sunday 01:00 UTC (ScheduledBackup)      ─┴─> Garage bucket "pg-cluster-v18-wal"
                                                                     └─ garage-backup (nightly chain) ─> /srv/nfs/cloud-buckets ─> sda ─> Synology
weekly pg_dump (Sunday, nightly chain "sunday")                ───> /srv/nfs/postgresql-backup (as today)
```

Steps, each landed and checked before the next:

1. **Plugin.** `stacks/cnpg`: `helm_release` of chart `plugin-barman-cloud` 0.9.0 (plugin v0.16.0) in `cnpg-system`, with `certificate.createClientCertificate`, `createServerCertificate` and `createIssuer` false. Terraform makes the two Secrets the chart's Deployment and Service name, `barman-cloud-server-tls` (self-signed, CN and DNS name `barman-cloud`, server auth) and `barman-cloud-client-tls` (self-signed, client auth), each with `tls.crt`, `tls.key` and `ca.crt`, from `tls_private_key` and `tls_self_signed_cert`, 10-year validity. The keys are a Residual secret in the encrypted state (`docs/agents/secrets.md` "Limits"). Check: Deployment ready; `kubectl cnpg status` on the cluster lists the plugin after step 3.
2. **Bucket.** `stacks/garage`: `pg-cluster-v18-wal = { namespace = "dbaas", quota_gib = 160, key_version = 1 }` in `local.app_buckets` (peak about 130 GB plus margin); data PVC `storage_limit` from 100Gi to 260Gi. garage-backup syncs this bucket without `--backup-dir`: its objects never change and the plugin's deletes are intended, so dated history would only add about 30 GB on each of NFS, sda and the Synology. `SASThinPoolFilling` moves from 80% to 85%, with the reason in its comment.
3. **ObjectStore and archiving.** `stacks/dbaas`: `ObjectStore` (`barmancloud.cnpg.io/v1`) with `endpointURL` Garage's in-cluster S3, `s3Credentials` from the bucket's ExternalSecret (region `garage`, `garage.toml`), `wal.compression` and `data.compression`, `retentionPolicy: "14d"`, and `instanceSidecarConfiguration.env` `AWS_REQUEST_CHECKSUM_CALCULATION=when_required`, `AWS_RESPONSE_CHECKSUM_VALIDATION=when_required` (Garage v2.6 and boto3 checksums; test one PUT first). Cluster: `spec.plugins` with `isWALArchiver: true`; `archive_timeout` from "0" to "5min" (`main.tf`, the line that pins it). The NetworkPolicy in `stacks/garage` must admit `dbaas`. Check: `cnpg_pg_stat_archiver_archived_count` rising, no new failures.
4. **Base backups.** One `Backup` (`method: plugin`) by hand, then a `ScheduledBackup` on Wednesday 13:00 UTC, away from the nightly chain and the Sunday dump (sdd is 20-25% busy by day, 59-90% at 00 UTC). After a failover the new primary's timeline has no base: a small CronJob in `dbaas` (hourly) compares the primary's timeline with the newest completed Backup's and creates a `Backup` when they differ, so the archive has no gap. (Retired on 2026-12-29: a restore crosses timelines from the weekly base through the archived `.history` files and WAL, tested on a scratch cluster; `docs/runbooks/restore-postgresql.md`.)
5. **Alerts** (`stacks/monitoring`): WAL archiving failing (`increase(cnpg_pg_stat_archiver_failed_count[15m]) > 0`, or last archived WAL older than 15 min while the cluster is up); newest completed base older than 8 days; bucket over 80% of its quota; restore test failed or older than 8 days.
6. **Docs.** `docs/runbooks/restore-postgresql.md` (PITR first: in-place, scratch cluster, and from the off-host copy), `docs/architecture/backup-dr.md`, `docs/agents/databases.md`, `docs/agents/storage-backup.md`, `docs/runbooks/garage.md` (the new bucket in "Storage cost"), ADR-0046 amendment.
7. **Automated restore test, weekly** (Thursday, after the Wednesday base reached the host copy in the nightly chain). A CronJob writes a marker row with the time into `verify_probe` hourly (replaced 2026-12-30: each weekly run writes its own marker, closes its segment with `pg_switch_wal()` and waits until it is archived; the off-host copy holds it from the next night, so the check below reads the newest marker before the target, usually last week's, and leaves the distance to the target to Postgres, which refuses a recovery that stops short of it). The weekly test Job serves the off-host copy `/srv/nfs/cloud-buckets/current/pg-cluster-v18-wal` read-only as S3 (`rclone serve s3`), bootstraps a throwaway Cluster with the same image digest in a scratch namespace by `bootstrap.recovery` to a target time, with no WAL archiver, checks the marker just before the target is present and the next one is not, runs `pg_dump` of one database to /dev/null, pushes `pg_restore_test_last_success_timestamp`, and deletes the throwaway Cluster.
8. **Switch dumps to weekly** (done 2026-12-28: Viktor brought it forward after one passing test, 12-27; `wrongmove_retention_days` was dropped, so wrongmove keeps 28 days like the rest; the `cloud-manual` cleanup stays in the weekly job, so manual dumps expire 28 to 35 days after they are made) after step 7 has passed 3 weeks running: annotation `backup.viktorbarzin.me/nightly-chain` `daily` to `sunday`; dump file retention 14 to 28 days (`retention_days` in the `postgresql-backup` CronJob; `wrongmove_retention_days` is 7 since 2026-12-26 and keeps one weekly dump unless it changes too); split the freshness rule that shares one regex for `postgresql-backup` and `immich-postgresql-backup` (`alert_rules/infrastructure-health.yaml` in `stacks/monitoring`) and give `postgresql-backup` 8 days; `scripts/cluster_healthcheck.sh` threshold for `postgresql-backup` 8 days; move the `cloud-manual` cleanup (`.part` after 1 day) out of the dump CronJob into its own nightly CronJob; cloud repo text to weekly.

## Rollback

Each step is separate. Removing `spec.plugins` stops archiving and the cluster runs as today. Moving the dump annotation back to `daily` restores nightly dumps.

## Risks the plan accepts

- The WAL archive sits on the SAS pool, the same disks as the database, until garage-backup copies it off at night. That is the same exposure as today's dumps, which wait on `/srv/nfs` until the next nfs-mirror.
- If archiving fails or the bucket quota fills, WAL piles up in `pg_wal` (29 GB free on the 80Gi volume): about 5 days at the average rate, about 6 hours at a migration burst. The alerts in step 5 must fire well before that.
- The SAS pool runs closer to full: if it filled, both Postgres instances, MySQL, the Immich Postgres and Redis would stop together.
- A physical backup restores the whole cluster, not one database. Single-database restores come from the weekly dump or from a PITR into a scratch cluster followed by `pg_dump` of that database.
