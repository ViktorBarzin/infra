# -----------------------------------------------------------------------------
# WAL archive and base backups of pg-cluster-v18 (plan:
# docs/plans/2026-12-26-postgres-wal-archive.md; restore:
# docs/runbooks/restore-postgresql.md).
#
#   pg-cluster-v18 primary
#     └─ plugin-barman-cloud sidecar (injected by the plugin, stacks/cnpg)
#          ├─ each WAL segment as it is closed (archive_timeout 5min)
#          └─ base backups (ScheduledBackup below, and Backup objects)
#               ──> Garage bucket pg-cluster-v18-wal (stacks/garage, 160 GiB)
#                    ──> garage-backup, nightly chain ──> /srv/nfs/cloud-buckets
#                         ──> sda ──> Synology
#
# The Cluster names this ObjectStore in spec.plugins (null_resource
# pg_cluster_v18 in main.tf, isWALArchiver: true). The ObjectStore keeps a
# 14-day recovery window: barman deletes a base backup, and the WAL before it,
# once a newer base still covers the 14 days. So up to 4 weekly bases and 28
# days of WAL stay, about 130 GB at 45 GB of databases.
# -----------------------------------------------------------------------------

locals {
  wal_archive_bucket = "pg-cluster-v18-wal"
  wal_archive_secret = "pg-cluster-v18-wal-s3"
}

# The bucket's key and settings, which stacks/garage writes to Vault
# secret/garage-apps/pg-cluster-v18-wal. A rotated key (key_version there)
# reaches the sidecar within the refresh interval: barman-cloud reads the
# Secret on every call.
resource "kubernetes_manifest" "wal_archive_s3" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.wal_archive_secret
      namespace = kubernetes_namespace.dbaas.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target          = { name = local.wal_archive_secret }
      data = [
        for name in ["S3_ACCESS_KEY_ID", "S3_SECRET_ACCESS_KEY", "S3_REGION"] : {
          secretKey = name
          remoteRef = { key = "garage-apps/${local.wal_archive_bucket}", property = name }
        }
      ]
    }
  }
}

resource "kubernetes_manifest" "wal_archive_store" {
  manifest = {
    apiVersion = "barmancloud.cnpg.io/v1"
    kind       = "ObjectStore"
    metadata = {
      name      = local.wal_archive_bucket
      namespace = kubernetes_namespace.dbaas.metadata[0].name
    }
    spec = {
      retentionPolicy = "14d"
      configuration = {
        destinationPath = "s3://${local.wal_archive_bucket}/"
        endpointURL     = "http://garage.garage.svc.cluster.local:3900"
        s3Credentials = {
          accessKeyId     = { name = local.wal_archive_secret, key = "S3_ACCESS_KEY_ID" }
          secretAccessKey = { name = local.wal_archive_secret, key = "S3_SECRET_ACCESS_KEY" }
          # "garage" (garage.toml s3_region); botocore signs with it.
          region = { name = local.wal_archive_secret, key = "S3_REGION" }
        }
        wal = {
          # Measured on the first segments (2026-12-26): a 16 MB segment
          # stores as 6-13 MB. Postgres already compresses full-page images
          # (wal_compression zstd), so there is little left to gain.
          compression = "zstd"
        }
        data = {
          compression = "zstd"
          # Start the base backup with an immediate checkpoint. With the
          # default spread checkpoint it would wait up to 54 min
          # (checkpoint_timeout 60min x completion target 0.9) before copying
          # anything. The checkpoint writes the dirty part of the 3 GB
          # shared_buffers once, by day (ScheduledBackup below).
          immediateCheckpoint = true
          # Two parallel uploads: the read side is the SAS pair that every
          # database shares.
          jobs = 2
        }
      }
      instanceSidecarConfiguration = {
        # Checksums only when an API requires one: the plugin docs' fix for
        # the "x-amz-content-sha256" errors that S3-compatible stores give
        # boto3 1.36 and later ("Object stores"). On 2026-12-26 a single PUT,
        # GET and DELETE on this bucket with the sidecar's boto3 1.43.126
        # worked with and without these; they stay for the multipart uploads
        # of a base backup, which that test did not cover.
        env = [
          { name = "AWS_REQUEST_CHECKSUM_CALCULATION", value = "when_required" },
          { name = "AWS_RESPONSE_CHECKSUM_VALIDATION", value = "when_required" },
        ]
        # The sidecar runs barman-cloud-wal-archive per segment and
        # barman-cloud-backup (tar + zstd, streamed) for a base backup.
        resources = {
          requests = { cpu = "50m", memory = "256Mi" }
          limits   = { memory = "1Gi" }
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.wal_archive_s3]
}

# Weekly base backup, Wednesday 13:00 UTC (CNPG cron has a seconds field).
# By day and mid-week: away from the nightly chain (00:00-03:00 UTC, sdd 59-90%
# busy then, 20-25% by day) and from the Sunday dumps. The garage-backup run of
# the following night copies it off the SAS pool, and the restore test reads
# that copy on Thursday. It runs on the standby when one is up (CNPG's
# prefer-standby default), so the primary only does the start checkpoint.
resource "kubernetes_manifest" "wal_archive_weekly_base" {
  manifest = {
    apiVersion = "postgresql.cnpg.io/v1"
    kind       = "ScheduledBackup"
    metadata = {
      name      = "pg-cluster-v18-weekly"
      namespace = kubernetes_namespace.dbaas.metadata[0].name
    }
    spec = {
      schedule = "0 0 13 * * 3"
      cluster  = { name = "pg-cluster-v18" }
      method   = "plugin"
      pluginConfiguration = {
        name = "barman-cloud.cloudnative-pg.io"
      }
      # Backup objects stay when the ScheduledBackup goes; barman's 14-day
      # retention deletes the data in the bucket, not these records.
      backupOwnerReference = "none"
    }
  }
  depends_on = [kubernetes_manifest.wal_archive_store]
}

# No base backup after a failover or switchover. A restore crosses timelines
# from the weekly base: the archive holds each new timeline's .history file
# and the WAL on both sides of the switch. Tested on 2026-12-29 with a scratch
# cluster on this operator and plugin: a restore from a timeline-1 base
# replayed two switchovers and a failover (timelines 1 to 4) and kept every
# row. That needs every old-timeline segment in the archive. CNPG archives a
# former primary's leftover WAL before it rejoins, so the one gap is a
# primary lost with its volume while archiving lagged: then take a Backup by
# hand (docs/runbooks/restore-postgresql.md, "Point-in-time restore").
