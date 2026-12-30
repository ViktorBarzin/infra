variable "tls_secret_name" {
  type      = string
  sensitive = true
}
locals {
  # The Immich Postgres server image. The weekly base backup runs the same
  # image and records it: a physical base restores only on the same build.
  immich_postgres_image = "ghcr.io/immich-app/postgres:15-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf0e3c6a35df94ee8cd7ad413b5d1a5a0ff18fead0bb241b413f6d664110310"
  # Immich owner ids. Used by the thumbnail reconciler, which has to route each
  # repair to its owner's API key: POST /api/assets/jobs checks asset.update per
  # asset and admin does not inherit that across users.
  immich_owner_viktor = "2a2ab475-dc9b-48d5-9f47-9f60931a8bcf"
  immich_owner_anca   = "c10358bf-1412-4358-94f6-e5950f259912"
}


variable "immich_version" {
  type = string
  # Terraform owns the Immich version; Renovate proposes bumps from the
  # immich-server tags. One value drives immich-worker, immich-api,
  # immich-machine-learning (with the -cuda suffix) and the
  # thumbnail-reconcile CronJob, so they always move together.
  # renovate: datasource=docker depName=ghcr.io/immich-app/immich-server
  default = "v4.0.1"
}
variable "proxmox_host" { type = string }
variable "redis_host" { type = string }


# NFS volumes on Proxmox host (migrated from TrueNAS 2026-04-13)
#
# The photo volumes mount as NFS 4.1, not 4.2 (2026-11-02). Immich moves each
# upload from upload/ to library/ (storage template), and across two mounts that
# is a copy. Over 4.2 the kernel turns the copy into a server-side COPY, and
# since the Proxmox host's 7.0.14-25 kernel (booted 2026-10-23) that call never
# returns. One hung move held the storage-template queue, which runs one job at
# a time, so new uploads got no thumbnail until the midnight "missing
# thumbnails" task, for 10 days. Details: modules/kubernetes/nfs_volume
# var.nfs_version and docs/post-mortems/2026-11-02-immich-thumbnails-nfs-copy-hang.md.

module "nfs_backups_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-backups-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/backups"
  storage_class_name = "nfs-pve"
  nfs_version        = "4.1"
}

module "nfs_encoded_video_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-encoded-video-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/encoded-video"
  storage_class_name = "nfs-pve"
  nfs_version        = "4.1"
}

module "nfs_library_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-library-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/library"
  storage_class_name = "nfs-pve"
  nfs_version        = "4.1"
}

module "nfs_profile_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-profile-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/profile"
  storage_class_name = "nfs-pve"
  nfs_version        = "4.1"
}

module "nfs_thumbs_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-thumbs-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs-ssd/immich/thumbs"
  storage_class_name = "nfs-pve"
  nfs_version        = "4.1"
}

module "nfs_upload_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-upload-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/upload"
  storage_class_name = "nfs-pve"
  nfs_version        = "4.1"
}

module "nfs_postgresql_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-postgresql-data-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/postgresql"
  storage_class_name = "nfs-pve"
}

# WAL archive of the Immich Postgres (2026-12-27). Postgres's archive_command,
# files/archive-wal.sh, writes each finished WAL segment here compressed; the
# weekly base backup and this archive cover the days between the weekly pg_dumpall
# (docs/plans/2026-12-27-mysql-immich-delta-backups.md). Under /srv/nfs/immich/,
# so it reaches the Synology straight from NFS like the dumps, skipping sda.
# The directory is made by hand once, owned by the image's postgres uid:
#   ssh root@192.168.1.127 'mkdir -p /srv/nfs/immich/postgresql-wal && chown 999:33 /srv/nfs/immich/postgresql-wal && chmod 2770 /srv/nfs/immich/postgresql-wal'
module "nfs_postgresql_wal" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-postgresql-wal"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/postgresql-wal"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_config_map" "immich_postgresql_archive" {
  metadata {
    name      = "immich-postgresql-archive"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  data = {
    "archive-wal.sh" = file("${path.module}/files/archive-wal.sh")
  }
}

# Weekly physical base backups of the Immich Postgres (2026-12-27), one
# directory per base, written by files/base-backup.sh. Made by hand once:
#   ssh root@192.168.1.127 'mkdir -p /srv/nfs/immich/postgresql-base && chown 999:33 /srv/nfs/immich/postgresql-base && chmod 2770 /srv/nfs/immich/postgresql-base'
module "nfs_postgresql_base" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-postgresql-base"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich/postgresql-base"
  storage_class_name = "nfs-pve"
}

# The Synology's copy of the archive folders, pulled back to the host by
# immich-synology-pull (scripts/, first Friday 12:00 UTC) for the monthly
# restore test from the off-host copy. The cluster cannot mount the
# Synology's Backup share: its export squashes every uid. Every restore-test
# pod mounts it, so the directory exists from the start, made by hand once:
#   ssh root@192.168.1.127 'mkdir -p /srv/nfs/immich-synology-copy && chown 999:33 /srv/nfs/immich-synology-copy && chmod 2770 /srv/nfs/immich-synology-copy'
module "nfs_synology_immich_copy" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-synology-pulled"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs/immich-synology-copy"
  storage_class_name = "nfs-pve"
}

# Scripts of the base backup, archive probe and restore test CronJobs. A ConfigMap apart
# from immich-postgresql-archive, which the Postgres pod mounts, so changing
# them never restarts Postgres.
resource "kubernetes_config_map" "immich_postgresql_backup_scripts" {
  metadata {
    name      = "immich-postgresql-backup-scripts"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  data = {
    "base-backup.sh"   = file("${path.module}/files/base-backup.sh")
    "archive-probe.sh" = file("${path.module}/files/archive-probe.sh")
    "restore-test.sh"  = file("${path.module}/files/restore-test.sh")
  }
}

# Migrated 2026-04-25: PG live data moved off NFS to LUKS-encrypted block.
# WAL fsync per commit on NFS contributed to the 2026-04-22 NFS writeback storm
# (see post-mortems/2026-04-22-vault-raft-leader-deadlock.md).
# Backup CronJob still writes to module.nfs_postgresql_host (NFS append-only).
resource "kubernetes_persistent_volume_claim" "immich_postgresql_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "immich-postgresql-data-encrypted"
    namespace = kubernetes_namespace.immich.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "20Gi"
    }
  }
  spec {
    access_modes = ["ReadWriteOnce"]
    # SAS pool since 2026-11-03 (database engines live there), moved by copy +
    # rebind under the same PVC name, so Terraform adopts it without a diff.
    storage_class_name = "proxmox-lvm-encrypted-sas"
    resources {
      requests = { storage = "10Gi" }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

module "nfs_ml_cache_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "immich-ml-cache-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.proxmox_host
  nfs_path           = "/srv/nfs-ssd/immich/machine-learning"
  storage_class_name = "nfs-pve"
}

locals {
  rg = local.restart_groups.user_facing # the restart group of every namespace and pod here
}

resource "kubernetes_namespace" "immich" {
  metadata {
    name = "immich"
    labels = merge({
      # Opts immich out of kyverno's `quota-tier-2-gpu` generation rule
      # so this stack can own the tier-quota with a higher memory cap.
      "resource-governance/custom-quota" = "true"
      tier                               = local.tiers.gpu
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Override the kyverno-generated tier-2-gpu quota (12Gi requests.memory).
# Immich-server needs 8Gi to absorb face-detection burst spikes (OOM 2026-04-26)
# without OOM. Plus immich-machine-learning (3.5Gi) + immich-postgresql (3Gi) +
# backup CronJobs ≈ 15.5Gi. 24Gi gives ~8Gi headroom (raised 2026-05-26 — was at
# 88% with VPA bumps creeping up on immich-server burst behaviour).
# limits.memory 40Gi -> 48Gi on 2026-11-09: 33,024Mi used sat at 81%, over the
# health check's 80% warning, with nothing blocked; 48Gi puts it near 69%.
resource "kubernetes_resource_quota" "immich" {
  metadata {
    name      = "tier-quota"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  spec {
    hard = {
      "requests.cpu"    = "8"
      "requests.memory" = "24Gi"
      "limits.memory"   = "48Gi"
      pods              = "40"
    }
  }
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "immich-secrets"
      namespace = "immich"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "immich-secrets"
      }
      dataFrom = [{
        extract = {
          key = "immich"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.immich]
}

# The info@ mailbox password Immich's email notifications log in with, read
# from the mailserver's own account list so a rotation reaches Immich. Immich
# keeps its SMTP settings in the admin config (system_metadata 'system-config'
# in its database), and that copy was typed in by hand: when the info@ password
# was rotated on 2026-12-06, every album notification failed with 535 until
# InternalMailAuthFailure fired on 2026-12-13. The worker's seed-smtp-password
# init container writes this value into the stored config on every start, and
# Reloader restarts the worker when the Secret changes.
resource "kubernetes_manifest" "smtp_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "immich-smtp"
      namespace = "immich"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "immich-smtp"
        template = {
          engineVersion = "v2"
          data = {
            smtp_password = "{{ .accounts | fromJson | dig \"info@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      data = [
        { secretKey = "accounts", remoteRef = { key = "platform", property = "mailserver_accounts" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.immich]
}

# The frame and frame-sync API keys, one Secret each, filled by ESO from Vault
# so no key sits in the stack state. The Secret names and keys are the ones
# the CronJobs and frame-milka's init container read.
locals {
  frame_key_secrets = {
    "frame-milka-key"   = { secret_key = "key", vault_key = "emo/immich_api_key_milka", property = "key" }
    "frame-sync-emo"    = { secret_key = "immich_api_key", vault_key = "immich", property = "frame_api_key_emo" }
    "frame-sync-milka"  = { secret_key = "immich_api_key", vault_key = "emo/immich_sync_key_milka", property = "key" }
    "frame-sync-viktor" = { secret_key = "immich_api_key", vault_key = "immich", property = "frame_api_key" }
  }
}

resource "kubernetes_manifest" "frame_key_external_secret" {
  for_each = local.frame_key_secrets
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = each.key
      namespace = "immich"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name     = each.key
        template = { type = "Opaque" }
      }
      data = [{
        secretKey = each.value.secret_key
        remoteRef = { key = each.value.vault_key, property = each.value.property }
      }]
    }
  }
  depends_on = [kubernetes_namespace.immich]
}

# The shared Redis ACL user immich: only this namespace's own key of Vault
# secret/redis/users (docs/runbooks/redis-acl.md). Read by immich-worker and
# immich-api as REDIS_PASSWORD (BullMQ queues in db 0, unchanged) and by the
# thumbnail-reconcile queue step as REDISCLI_AUTH. The match annotation lets
# Reloader, in search mode on both Deployments, restart them when the password
# changes.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "immich-redis"
      namespace = "immich"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "immich-redis"
        template = {
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            password = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "immich"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.immich]
}

# Job tier of the worker split (docs/plans/2026-07-12-immich-horizontal-scaling-design.md):
# runs EVERY background job (thumbnails, metadata, ML fan-out, transcoding —
# job-based AND real-time HLS ffmpeg) via IMMICH_WORKERS_EXCLUDE=api. Exactly
# 1 replica: BullMQ concurrency is per-worker-process (upstream #28051), so a
# second worker would double every queue and race face-clustering. Client
# traffic is served by immich-api; this pod has no HTTP surface.
resource "kubernetes_deployment" "immich_server" {
  depends_on = [kubernetes_manifest.redis_external_secret, kubernetes_manifest.smtp_external_secret]
  metadata {
    name      = "immich-worker"
    namespace = kubernetes_namespace.immich.metadata[0].name

    labels = {
      app  = "immich-worker"
      tier = local.tiers.gpu
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }

  spec {
    replicas                  = 1
    progress_deadline_seconds = 600

    selector {
      match_labels = {
        app = "immich-worker"
      }
    }

    strategy {
      # Never two job workers concurrently (#28051) — Recreate swaps the single
      # worker with a ~1 min job pause; the queue buffers in Redis meanwhile.
      type = "Recreate"
    }

    template {
      metadata {
        labels = {
          app = "immich-worker"
        }
        annotations = {
          "reloader.stakater.com/auto" = "true"
        }
      }

      spec {
        priority_class_name = local.rg.gpu_class
        # Pinned to the GPU node for NVENC hardware video transcoding (Tesla T4,
        # time-sliced). The immich-server image's ffmpeg ships h264/hevc_nvenc;
        # activation is via system-config ffmpeg.accel=nvenc.
        node_selector = {
          "nvidia.com/gpu.present" : "true"
        }
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        # Writes the info@ password from the immich-smtp Secret into Immich's
        # stored SMTP settings before the worker starts; the worker runs the
        # SendMail jobs and loads the config at startup. It touches only the
        # password, only when the configured login is info@, and only when the
        # stored value differs. It never blocks the worker: on any error it
        # logs and exits 0. Alert on the failure mode:
        # InternalMailAuthFailure (stacks/monitoring/modules/monitoring/loki.tf).
        init_container {
          name  = "seed-smtp-password"
          image = "ghcr.io/immich-app/postgres:15-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf0e3c6a35df94ee8cd7ad413b5d1a5a0ff18fead0bb241b413f6d664110310"
          command = ["/bin/sh", "-c", <<-EOT
            if [ -z "$SMTP_PASSWORD" ]; then
              echo "[seed-smtp-password] SMTP_PASSWORD is empty; leaving the stored value alone"
              exit 0
            fi
            psql -v ON_ERROR_STOP=1 -v pw="$SMTP_PASSWORD" -qAt <<'SQL' || echo "[seed-smtp-password] update failed; worker starts with the stored value"
            WITH u AS (
              UPDATE system_metadata
                 SET value = jsonb_set(value, '{notifications,smtp,transport,password}', to_jsonb(:'pw'::text))
               WHERE key = 'system-config'
                 AND value #>> '{notifications,smtp,transport,username}' = 'info@viktorbarzin.me'
                 AND value #>> '{notifications,smtp,transport,password}' IS DISTINCT FROM :'pw'
              RETURNING 1)
            SELECT '[seed-smtp-password] rows updated: ' || count(*) FROM u;
            SQL
            exit 0
          EOT
          ]
          env {
            name  = "PGHOST"
            value = "immich-postgresql.immich.svc.cluster.local"
          }
          env {
            name  = "PGDATABASE"
            value = "immich"
          }
          env {
            name  = "PGUSER"
            value = "immich"
          }
          env {
            name  = "PGCONNECT_TIMEOUT"
            value = "10"
          }
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = "immich-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name = "SMTP_PASSWORD"
            value_from {
              secret_key_ref {
                name     = "immich-smtp"
                key      = "smtp_password"
                optional = true
              }
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        container {
          name  = "immich-worker"
          image = "ghcr.io/immich-app/immich-server:${var.immich_version}"

          env {
            # Everything except the api worker = the microservices role.
            # docs.immich.app/administration/jobs-workers
            name  = "IMMICH_WORKERS_EXCLUDE"
            value = "api"
          }
          env {
            name  = "DB_DATABASE_NAME"
            value = "immich"
          }
          env {
            name  = "DB_HOSTNAME"
            value = "immich-postgresql.immich.svc.cluster.local"
          }
          env {
            name  = "DB_USERNAME"
            value = "immich"
          }
          env {
            name = "DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = "immich-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "IMMICH_MACHINE_LEARNING_URL"
            value = "http://immich-machine-learning:3003"
          }
          env {
            name  = "REDIS_HOSTNAME"
            value = var.redis_host
          }
          # The shared Redis ACL user immich (redis_external_secret). Not
          # optional: a pod started before ESO has written the key waits.
          env {
            name  = "REDIS_USERNAME"
            value = "immich"
          }
          env {
            name = "REDIS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "immich-redis"
                key  = "password"
              }
            }
          }

          # NO HTTP probes and NO port: the microservices worker binds an
          # EPHEMERAL port (app.listen(0) in workers/microservices.ts @ v3.0.2)
          # and serves no HTTP, so any httpGet probe would crash-loop it.
          # Upstream's own immich-healthcheck exits 0 unconditionally when the
          # api worker is excluded — the health contract is "process alive"
          # (k8s restarts on exit) plus the Loki alert on the api pods'
          # checkWorkers() warning ("No microservices worker is connected").
          # The 2026-05-24 startup-probe lesson (1h vector reindex after a PG
          # restart) moved to immich-api, which kept the HTTP probes.
          #
          # "Process alive" turned out not to be enough (2026-11-02). At 00:01
          # UTC the worker lost its Postgres connection, logged "microservices
          # worker error", and its job thread died while the main process kept
          # running. The pod stayed Running with zero Redis connections for 22
          # hours, and the api pods' warning (ImmichNoJobWorker) stopped after
          # about 2.5 hours, so nothing noticed. A live worker holds ~60 BullMQ
          # connections to Redis on 6379 (hex 18EB); this probe restarts the
          # pod when it holds none. tcp6 is read too so the check survives the
          # cluster moving to IPv6. Five failed minutes tolerate a Redis restart.
          liveness_probe {
            exec {
              command = ["/bin/sh", "-c", "cat /proc/net/tcp /proc/net/tcp6 | grep -q ':18EB 01 '"]
            }
            initial_delay_seconds = 120
            period_seconds        = 60
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          # Up to 10 min to start; liveness waits for it. On the 2026-12-26 and
          # 2026-12-30 cold starts liveness killed the worker at 359-400 s, before
          # it had opened its Redis connections on the slow disk (71 s warm).
          startup_probe {
            exec {
              command = ["/bin/sh", "-c", "cat /proc/net/tcp /proc/net/tcp6 | grep -q ':18EB 01 '"]
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 120
          }

          # volume_mount {
          #   name       = "library-old"
          #   mount_path = "/usr/src/app/upload"
          # }

          # Mount them 1 by 1 to enable thumbs in ssd
          volume_mount {
            name       = "backups"
            mount_path = "/usr/src/app/upload/backups"
          }
          volume_mount {
            name       = "encoded-video"
            mount_path = "/usr/src/app/upload/encoded-video"
          }
          volume_mount {
            name       = "library"
            mount_path = "/usr/src/app/upload/library"
          }
          volume_mount {
            name       = "profile"
            mount_path = "/usr/src/app/upload/profile"
          }
          volume_mount {
            name       = "thumbs"
            mount_path = "/usr/src/app/upload/thumbs"
          }
          volume_mount {
            name       = "upload"
            mount_path = "/usr/src/app/upload/upload"
          }
          resources {
            requests = {
              cpu = "100m"
              # 14d median ~2.9Gi / peak ~8.6Gi. Request lowered 7Gi->3584Mi 2026-07-26 —
              # REVERSES the 2026-07-06 reserve-peak call: reserving peak on every worker
              # over-sums the N-1 total and fired ClusterCannotTolerateNonGpuNodeLoss (+ the
              # code-j3tx node1-reboot starvation). Spikes ride the 10Gi limit below
              # (Burstable); node-OOM risk unchanged (limit untouched).
              memory = "3584Mi"
            }
            limits = {
              # 30d peak is 8.1Gi and the 7Gi req=lim cut OOMKilled it 2026-07-12;
              # limit decoupled from request so ingest/job spikes fit without
              # raising the scheduler reservation. docs/research/immich-front-cache.md
              memory           = "10Gi"
              "nvidia.com/gpu" = "1"
              # GPU VRAM budget (ADR-0016): NVENC transcode footprint. 7-day
              # measured peak 1251 MiB (2026-08-31), so 1500 carries ~20%
              # margin. Was 3000, which reserved ~1.5 GiB this never used.
              "viktorbarzin.me/gpumem" = "1500"
            }
          }
        }

        # volume {
        #   name = "library-old"
        #   nfs {
        #     server = var.nfs_server
        #     path   = "/mnt/main/immich/immich/"
        #   }
        # }

        volume {
          name = "backups"
          persistent_volume_claim {
            claim_name = module.nfs_backups_host.claim_name
          }
        }
        volume {
          name = "encoded-video"
          persistent_volume_claim {
            claim_name = module.nfs_encoded_video_host.claim_name
          }
        }
        volume {
          name = "library"
          persistent_volume_claim {
            claim_name = module.nfs_library_host.claim_name
          }
        }
        volume {
          name = "profile"
          persistent_volume_claim {
            claim_name = module.nfs_profile_host.claim_name
          }
        }
        volume {
          name = "thumbs"
          persistent_volume_claim {
            claim_name = module.nfs_thumbs_host.claim_name
          }
        }
        volume {
          name = "upload"
          persistent_volume_claim {
            claim_name = module.nfs_upload_host.claim_name
          }
        }
      }
    }
  }
}

# API tier of the worker split (docs/plans/2026-07-12-immich-horizontal-scaling-design.md):
# serves ALL client traffic (HTTP + websockets — multi-node native via Immich's
# socket.io Redis adapter, no sticky sessions). Runs NO background jobs and
# needs NO GPU, so replicas spread across nodes for node-loss HA. Background
# jobs + NVENC live in the single immich-worker (upstream #28051 caps that
# tier at 1 replica).
resource "kubernetes_deployment" "immich_api" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "immich-api"
    namespace = kubernetes_namespace.immich.metadata[0].name

    labels = {
      app  = "immich-api"
      tier = local.tiers.gpu
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
      # Runs the same image as immich-worker; both read var.immich_version.
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }

  spec {
    replicas                  = 3
    progress_deadline_seconds = 600

    selector {
      match_labels = {
        app = "immich-api"
      }
    }

    strategy {
      type = "RollingUpdate"
      rolling_update {
        # maxSurge MUST stay 0: a surge pod's 1.5Gi request would push the
        # namespace past its 24Gi request quota and wedge the roll (plan §5).
        # 2 of 3 replicas always serve.
        max_surge       = "0"
        max_unavailable = "1"
      }
    }

    template {
      metadata {
        labels = {
          app = "immich-api"
        }
        annotations = {
          "reloader.stakater.com/auto" = "true"
        }
      }

      spec {
        priority_class_name = local.rg.class
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "DoNotSchedule"
          label_selector {
            match_labels = {
              app = "immich-api"
            }
          }
        }
        container {
          name  = "immich-api"
          image = "ghcr.io/immich-app/immich-server:${var.immich_version}"

          port {
            name           = "http"
            container_port = 2283
            protocol       = "TCP"
          }

          env {
            # api worker only: HTTP/websocket serving + job enqueue; every
            # background job (thumbs, transcode, ML fan-out) runs in
            # immich-worker. docs.immich.app/administration/jobs-workers
            name  = "IMMICH_WORKERS_INCLUDE"
            value = "api"
          }
          env {
            name  = "DB_DATABASE_NAME"
            value = "immich"
          }
          env {
            name  = "DB_HOSTNAME"
            value = "immich-postgresql.immich.svc.cluster.local"
          }
          env {
            name  = "DB_USERNAME"
            value = "immich"
          }
          env {
            name = "DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = "immich-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "IMMICH_MACHINE_LEARNING_URL"
            value = "http://immich-machine-learning:3003"
          }
          env {
            name  = "REDIS_HOSTNAME"
            value = var.redis_host
          }
          # The shared Redis ACL user immich (redis_external_secret). Not
          # optional: a pod started before ESO has written the key waits.
          env {
            name  = "REDIS_USERNAME"
            value = "immich"
          }
          env {
            name = "REDIS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "immich-redis"
                key  = "password"
              }
            }
          }

          liveness_probe {
            http_get {
              path = "/api/server/ping"
              port = "http"
            }
            initial_delay_seconds = 0
            period_seconds        = 10
            # 5s, up from 1s on 2026-12-05 (infra#257): the kubelet restarted
            # two of the three api pods within two minutes, each mid-request,
            # and a restart costs ~2 min of startup. A ping that is a few
            # seconds slow is not a dead process; a truly hung one still fails
            # 3 x 10s and is restarted at the same pace as before.
            timeout_seconds   = 5
            failure_threshold = 3
            success_threshold = 1
          }

          readiness_probe {
            http_get {
              path = "/api/server/ping"
              port = "http"
            }
            period_seconds    = 10
            timeout_seconds   = 1
            failure_threshold = 3
            success_threshold = 1
          }

          startup_probe {
            http_get {
              path = "/api/server/ping"
              port = "http"
            }
            period_seconds  = 10
            timeout_seconds = 1
            # Same 1h ceiling as the old combined pod: after a PG restart the
            # startup path can wait on vector-table reindexing (2026-05-24).
            failure_threshold = 360
            success_threshold = 1
          }

          volume_mount {
            name       = "backups"
            mount_path = "/usr/src/app/upload/backups"
          }
          volume_mount {
            name       = "encoded-video"
            mount_path = "/usr/src/app/upload/encoded-video"
          }
          volume_mount {
            name       = "library"
            mount_path = "/usr/src/app/upload/library"
          }
          volume_mount {
            name       = "profile"
            mount_path = "/usr/src/app/upload/profile"
          }
          volume_mount {
            name       = "thumbs"
            mount_path = "/usr/src/app/upload/thumbs"
          }
          volume_mount {
            name       = "upload"
            mount_path = "/usr/src/app/upload/upload"
          }
          resources {
            requests = {
              # 100m -> 500m (2026-09-06). Serving 40 concurrent thumbnails
              # measured 1.58 cores on one pod, so the old request was 16x under
              # what a routine grid scroll asks for. CPU requests set the CFS
              # share a cgroup gets when a node is contended, so a 100m request
              # meant this pod was entitled to a tenth of a core at exactly the
              # moment a user was waiting on a burst of images. The 30d
              # Prometheus peak reads only 0.58 cores, but that is
              # rate(...[5m]) and cannot see a 565ms burst; do not size this
              # from that series. No CPU limit on purpose, so bursts stay free
              # on an idle node. 3 replicas x 500m = 1.5 cores of new requests,
              # and the busiest node was at 60%.
              #
              # This is right-sizing, NOT a fix for slow thumbnails. That
              # symptom is still open: production thumbnail latency is p50 107ms
              # and p90 823ms, and it is backend time (Traefik OriginDuration
              # equals Duration to within 2ms, so it is not the client link).
              # What has been RULED OUT by measurement, so nobody re-tests it:
              # storage is fine (32 concurrent raw reads off the NFS mount in
              # 18ms); the pod is not CPU-capped (1.58 of 8 visible cores, no
              # limit); and libuv's threadpool is not the ceiling - setting
              # UV_THREADPOOL_SIZE=16 was tried here and reverted because the
              # concurrency curve was unchanged (4/8/16/32 concurrent ran
              # 34/49/88/181 ms before and 30-37/48-55/80-117/189-245 ms after).
              # A clean single-process harness also shows no collapse at all:
              # one pod serves 242-460 thumbnails/s locally against a measured
              # production peak of 64/s across three pods. The unexplained gap
              # is between in-pod localhost (~4ms/req) and the same request
              # through Traefik (70ms single, up to 590ms under parallelism).
              cpu = "500m"
              # API-only profile — the old 6.9Gi peaks belong to jobs (now in
              # immich-worker). Lean so 3 replicas + cronjobs fit the 24Gi ns
              # quota; re-measure after a week (plan §7).
              memory = "1536Mi"
            }
            limits = {
              memory = "4Gi"
            }
          }
        }

        volume {
          name = "backups"
          persistent_volume_claim {
            claim_name = module.nfs_backups_host.claim_name
          }
        }
        volume {
          name = "encoded-video"
          persistent_volume_claim {
            claim_name = module.nfs_encoded_video_host.claim_name
          }
        }
        volume {
          name = "library"
          persistent_volume_claim {
            claim_name = module.nfs_library_host.claim_name
          }
        }
        volume {
          name = "profile"
          persistent_volume_claim {
            claim_name = module.nfs_profile_host.claim_name
          }
        }
        volume {
          name = "thumbs"
          persistent_volume_claim {
            claim_name = module.nfs_thumbs_host.claim_name
          }
        }
        volume {
          name = "upload"
          persistent_volume_claim {
            claim_name = module.nfs_upload_host.claim_name
          }
        }
      }
    }
  }
}

resource "kubernetes_pod_disruption_budget_v1" "immich_api" {
  metadata {
    name      = "immich-api"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  spec {
    min_available = "2"
    selector {
      match_labels = { app = "immich-api" }
    }
  }
}

resource "kubernetes_service" "immich-server" {
  metadata {
    name      = "immich-server"
    namespace = kubernetes_namespace.immich.metadata[0].name
    labels = {
      "app" = "immich-server"
    }
  }

  spec {
    selector = {
      # Serves from the api tier since the 2026-07-12 worker split; the name
      # stays "immich-server" so the ingress and ImmichFrame kiosks are
      # untouched. immich-worker has no HTTP to serve.
      app = "immich-api"
    }
    port {
      port = 2283
    }
  }
}

resource "kubernetes_deployment" "immich-postgres" {
  metadata {
    name      = "immich-postgresql"
    namespace = kubernetes_namespace.immich.metadata[0].name
    labels = {
      tier = local.tiers.gpu
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }

  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "immich-postgresql"
      }
    }
    strategy {
      type = "Recreate"
    }
    template {
      metadata {
        labels = {
          app = "immich-postgresql"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = local.immich_postgres_image
          name  = "immich-postgresql"
          port {
            container_port = 5432
            protocol       = "TCP"
            name           = "postgresql"
          }
          env {
            name = "POSTGRES_PASSWORD"
            value_from {
              secret_key_ref {
                name = "immich-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "POSTGRES_USER"
            value = "immich"
          }
          env {
            name  = "POSTGRES_DB"
            value = "immich"
          }
          env {
            name  = "DB_STORAGE_TYPE"
            value = "SSD"
          }
          volume_mount {
            name       = "postgresql-persistent-storage"
            mount_path = "/var/lib/postgresql/data"
          }
          volume_mount {
            name       = "wal-archive"
            mount_path = "/wal-archive"
          }
          volume_mount {
            name       = "archive-script"
            mount_path = "/scripts"
            read_only  = true
          }
          lifecycle {
            post_start {
              exec {
                command = ["/bin/sh", "-c", <<-EOT
                  # Wait for PG to accept connections, then prewarm vector search tables
                  for i in $(seq 1 60); do
                    if pg_isready -U postgres > /dev/null 2>&1; then
                      # pg_prewarm does NOT follow a table into its TOAST. The
                      # vectors vchordrq re-ranks on live in smart_search's TOAST
                      # (~706MB); the smart_search main fork is a ~13MB stub. Warming
                      # the stub alone leaves the re-rank cold. reltoastrelid keeps
                      # this OID-stable — the pg_toast_NNNNN name changes on restore.
                      psql -U postgres -d immich -c "CREATE EXTENSION IF NOT EXISTS pg_prewarm; SELECT pg_prewarm('clip_index'); SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='smart_search' AND relnamespace='public'::regnamespace; SELECT pg_prewarm('smart_search'); SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='face_search' AND relnamespace='public'::regnamespace;" > /dev/null 2>&1
                      break
                    fi
                    sleep 1
                  done
                EOT
                ]
              }
            }
          }
          resources {
            requests = {
              cpu = "100m"
              # 14d median ~2.3Gi / peak ~3.6Gi. Request lowered 4Gi->3Gi 2026-07-26
              # (reverses the 2026-07-06 reserve-peak call) to free N-1 scheduler headroom;
              # 3Gi req stays above observed peak, spikes ride the 4Gi limit (Burstable).
              # Request stays 3Gi: node3 memory REQUESTS are already at 97% of
              # allocatable, so raising it makes the pod unschedulable. Actual node
              # memory is far less committed (13Gi free), so the 5Gi limit is real
              # headroom, but this pod now sits above its request and is therefore
              # an eviction candidate if node3 ever comes under genuine pressure.
              memory = "3Gi"
            }
            limits = {
              # 4Gi -> 5Gi to cover shared_buffers 2048MB -> 3072MB. Measured RSS
              # was 2255Mi at 2048MB shared_buffers, so expect ~3.3Gi steady.
              # 5Gi -> 6Gi with shared_buffers 3072MB -> 4096MB (2026-12-13):
              # RSS was 3483Mi at 3072MB, so expect ~4.5Gi steady.
              memory = "6Gi"
            }
          }
        }
        init_container {
          name  = "write-pg-override-conf"
          image = "busybox:1.38"
          command = ["sh", "-c", <<-EOT
            # Skip write on uninitialised PGDATA — initdb refuses non-empty dirs.
            # On first boot the override is absent; trigger a pod restart after
            # initdb completes so the override is applied before extension load.
            if [ ! -f /data/PG_VERSION ]; then
              echo "PGDATA uninitialised, skipping override conf (will write on next pod start)"
              exit 0
            fi
            cat > /data/postgresql.override.conf <<'PGCONF'
            # Immich vector search performance tuning
            # 2048MB could not hold the hot set: clip_index 743MB +
            # smart_search TOAST 706MB + face_search TOAST 630MB = 2079MB, so they
            # evicted each other and the nightly postgresql-backup seq-scan tipped
            # it over every night (measured 2026-09-06). 3072MB then fit all three.
            # 3072MB -> 4096MB on 2026-12-13 (ImmichSmartSearchIndexSlow at
            # 00:00Z): the set grew and the 2026-09 budget left out face_index.
            # Measured: clip_index 805MB + smart_search TOAST 768MB + face_index
            # 708MB + face_search TOAST 670MB = 2951MB, plus ~330MB of asset
            # tables, against 3072MB with 0 free buffers. Immich's 00:00 nightly
            # jobs pushed clip_index 100% -> 84.5% resident and the indexed ANN
            # probe 0.14s -> 2.67s. 4096MB leaves ~800MB of headroom.
            shared_buffers = 4096MB
            effective_cache_size = 4608MB
            work_mem = 64MB
            shared_preload_libraries = 'vchord.so, vectors.so, pg_prewarm'
            pg_prewarm.autoprewarm = on
            pg_prewarm.autoprewarm_interval = 300
            # WAL archive (2026-12-27): each finished segment goes to the NFS
            # archive; a quiet database still closes a segment every 15 min,
            # so at most 15 min of commits are outside the archive.
            archive_mode = on
            archive_command = 'sh /scripts/archive-wal.sh %p %f'
            archive_timeout = 15min
            PGCONF
            # pg_basebackup for the weekly base backup connects over the pod
            # network as immich; the image's pg_hba allows replication only
            # from localhost. pg_hba.conf lives in PGDATA, so add the line here.
            grep -q '^host replication immich all scram-sha-256$' /data/pg_hba.conf \
              || echo 'host replication immich all scram-sha-256' >> /data/pg_hba.conf
          EOT
          ]
          volume_mount {
            name       = "postgresql-persistent-storage"
            mount_path = "/data"
          }
        }
        volume {
          name = "postgresql-persistent-storage"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.immich_postgresql_encrypted.metadata[0].name
          }
        }
        volume {
          name = "wal-archive"
          persistent_volume_claim {
            claim_name = module.nfs_postgresql_wal.claim_name
          }
        }
        volume {
          name = "archive-script"
          config_map {
            name = kubernetes_config_map.immich_postgresql_archive.metadata[0].name
          }
        }
      }
    }
  }
}


resource "kubernetes_service" "immich-postgresql" {
  metadata {
    name      = "immich-postgresql"
    namespace = kubernetes_namespace.immich.metadata[0].name
    labels = {
      "app" = "immich-postgresql"
    }
  }

  spec {
    selector = {
      app = "immich-postgresql"
    }
    port {
      port = 5432
    }
  }
}


# If you're having issuewith typesens container exiting prematurely, increase liveliness check
# resource "helm_release" "immich" {
#  namespace = kubernetes_namespace.immich.metadata[0].name
#   name      = "immich"

#   repository = "https://immich-app.github.io/immich-charts"
#   chart      = "immich"
#   atomic     = true
#   version    = "0.9.3"
#   timeout    = 6000

#   values = [templatefile("${path.module}/chart_values.tpl", { postgresql_password = data.vault_kv_secret_v2.secrets.data["db_password"], version = var.immich_version })]
# }

# The helm one cannot be customized to use affinity settings to use the gpu node
resource "kubernetes_deployment" "immich-machine-learning" {
  metadata {
    name      = "immich-machine-learning"
    namespace = kubernetes_namespace.immich.metadata[0].name
    labels = {
      tier = local.tiers.gpu
    }
    # The image follows var.immich_version with the -cuda suffix. Renovate
    # reads the version from immich-server: this repo has 150k+ per-commit,
    # per-accelerator and PR tags, and a registry lookup on it returns nothing.
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }

  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "immich-machine-learning"
      }
    }
    strategy {
      type = "Recreate"
    }
    template {
      metadata {
        labels = {
          app = "immich-machine-learning"
        }
      }
      spec {
        priority_class_name = local.rg.gpu_class
        node_selector = {
          "nvidia.com/gpu.present" : "true"
        }
        toleration {
          key      = "nvidia.com/gpu"
          operator = "Equal"
          value    = "true"
          effect   = "NoSchedule"
        }
        container {
          # image = "ghcr.io/immich-app/immich-machine-learning:${var.immich_version}"
          image = "ghcr.io/immich-app/immich-machine-learning:${var.immich_version}-cuda"
          name  = "immich-machine-learning"
          port {
            container_port = 3003
            protocol       = "TCP"
            name           = "immich-ml"
          }
          # Idle models unload after 600s, returning VRAM to the shared T4.
          # MUST stay > 0: at 0 nothing ever unloads and onnxruntime's CUDA
          # arena (OCR's dynamic input shapes balloon it to ~10GB) is held
          # forever, starving llama-swap (qwen3-8b) on the same time-sliced
          # GPU and silently breaking recruiter-responder triage.
          env {
            name  = "MACHINE_LEARNING_MODEL_TTL"
            value = "600"
          }
          # v3.3.0 opt-in: fetch the optimized "v2" model exports (fp16 on
          # GPU, bucketed input shapes, mmap). Outputs are numerically
          # equivalent to the old exports, so no re-indexing; upstream says
          # this becomes the default in a later release.
          env {
            name  = "MACHINE_LEARNING_MODEL_REVISION"
            value = "v2"
          }
          env {
            name  = "TRANSFORMERS_CACHE"
            value = "/cache"
          }
          env {
            name  = "HF_XET_CACHE"
            value = "/cache/huggingface-xet"
          }
          env {
            name  = "MPLCONFIGDIR"
            value = "/cache/matplotlib-config"
          }
          # Preload CLIP models (for smart search)
          env {
            name  = "MACHINE_LEARNING_PRELOAD__CLIP__TEXTUAL"
            value = "ViT-B-16-SigLIP2__webli"
          }
          env {
            name  = "MACHINE_LEARNING_PRELOAD__CLIP__VISUAL"
            value = "ViT-B-16-SigLIP2__webli"
          }
          # Preload facial recognition models
          env {
            name  = "MACHINE_LEARNING_PRELOAD__FACIAL_RECOGNITION__DETECTION"
            value = "buffalo_l"
          }
          env {
            name  = "MACHINE_LEARNING_PRELOAD__FACIAL_RECOGNITION__RECOGNITION"
            value = "buffalo_l"
          }

          volume_mount {
            name       = "cache"
            mount_path = "/cache"
          }
          resources {
            requests = {
              cpu    = "100m"
              memory = "3584Mi"
            }
            limits = {
              # Sat pinned at 3571/3584Mi with 6 OOMKills in 2.5d (2026-07-12);
              # limit-only raise — request unchanged to avoid over-reserving.
              memory           = "4608Mi"
              "nvidia.com/gpu" = "1"
              # GPU VRAM budget (ADR-0016): schedule-time reservation + the
              # gpu-vram-watchdog recycle threshold. Set from the FRESH
              # footprint (1958 MiB with all four preloads resident, measured
              # 2026-08-31), not the plateau: onnxruntime's BFC arena grows to
              # serve each peak and never releases, so a pod days old reads
              # 5900+ MiB and one 1.94 GiB allocation took it to 12044. Budget
              # at fresh + margin and let the watchdog reclaim the ratchet under
              # contention. Bounds the runaway that starved llama-swap on
              # 2026-06-02 and again on 2026-08-31.
              "viktorbarzin.me/gpumem" = "2500"
            }
          }
          # Up to 10 min to start; liveness waits for it. On the 2026-12-26 and
          # 2026-12-30 cold starts liveness killed machine-learning at 183-293 s
          # while it was still loading models (97 s warm).
          startup_probe {
            http_get {
              path = "/ping"
              port = 3003
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 120
          }
          liveness_probe {
            http_get {
              path = "/ping"
              port = 3003
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/ping"
              port = 3003
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
        }
        # Keeps the CLIP *textual* (smart-search) model resident on the shared
        # T4. MACHINE_LEARNING_MODEL_TTL=600 is one GLOBAL knob (immich has no
        # per-model pin), so without traffic CLIP unloads after 600 s idle like
        # OCR and face, and the next search pays the cold load. A ping every
        # 300 s keeps it loaded while idle OCR/face still free their VRAM. The
        # TTL must stay > 0: at 0 nothing unloads and onnxruntime's arena
        # starved the shared T4 (2026-06-02, commit 579974bea).
        #
        # A sidecar since 2026-12-27 (Viktor, R730 disk-operations plan). It
        # was the warmup container of the immich-search-probe CronJob, which
        # had to run every 9 minutes only to beat the TTL; before 2026-08-16 it
        # was its own clip-keepalive CronJob (commit 4ebb412fb). Textual only:
        # smart search is text -> embedding -> vector index, and the visual
        # encoder is import-time and left to unload. The modelName MUST match
        # MACHINE_LEARNING_PRELOAD__CLIP__TEXTUAL above. A failed ping is logged
        # and retried on the next loop: ImmichSmartSearchSlow covers the effect.
        container {
          name  = "clip-keepalive"
          image = "docker.io/curlimages/curl:8.24.0"
          command = ["/bin/sh", "-c", <<-EOT
            while true; do
              sleep 300
              curl -sf -m 30 -o /dev/null \
                -F 'entries={"clip":{"textual":{"modelName":"ViT-B-16-SigLIP2__webli"}}}' \
                -F 'text=keepalive' \
                http://127.0.0.1:3003/predict || echo "$(date -u +%FT%TZ) clip keepalive ping failed"
            done
          EOT
          ]
          resources {
            requests = { cpu = "5m", memory = "8Mi" }
            limits   = { memory = "32Mi" }
          }
        }
        volume {
          name = "cache"
          persistent_volume_claim {
            claim_name = module.nfs_ml_cache_host.claim_name
          }
        }
      }
    }
  }
}

resource "kubernetes_service" "immich-machine-learning" {
  metadata {
    name      = "immich-machine-learning"
    namespace = kubernetes_namespace.immich.metadata[0].name
    labels = {
      "app" = "immich-machine-learning"
    }
  }

  spec {
    selector = {
      app = "immich-machine-learning"
    }
    port {
      port = 3003
    }
  }
}

# Smart-search maintenance + probe: prewarms the vector working set and times
# a real search, every 4 hours.
#
# Every 4 hours since 2026-12-27 (was */9; Viktor, R730 disk-operations plan,
# docs/plans/2026-12-27-iops-ci-programme.md). The CLIP keep-alive ping that
# needed a run inside the 600 s model TTL moved to the clip-keepalive sidecar
# of the immich-machine-learning Deployment above, so this job no longer has a
# reason to run often: the index decays out of shared_buffers over days, and
# the residency and latency alerts read the last pushed value.
#
# Consolidated 2026-08-16 from three separate */5 CronJobs — clip-index-prewarm,
# clip-keepalive and immich-search-probe — which fired on the same tick against
# the same two services and between them cost 864 pod creations a day for one
# namespace. Each pod create/destroy writes containerd overlay layers, a kubelet
# pod dir, /var/log/pods and a systemd transient scope plus the ext4 journal
# metadata for all of it: small random writes, which is exactly what the shared
# sdc spindle is short of. Merging them costs nothing in cadence or latency and
# takes that to 288/day.
#
# The name is kept (rather than something more descriptive) because the
# Pushgateway job label, the ImmichSmartSearchSlow / ImmichClipIndexColdCache
# alerts and cluster-health check #46 all key on it; renaming would move metrics
# for no benefit.
#
# Per run:
#   init  measure  (postgres image — has psql)
#         · re-prewarms clip_index, the smart_search TOAST, smart_search and
#           the face_search TOAST
#         · times a representative random-vector ANN query two ways: what
#           Postgres says the query took (the alerting series) and how long
#           the psql process took end to end (context only)
#         · reads clip_index AND smart_search (heap + TOAST) residency from
#           pg_buffercache. Both matter: clip_index holds the quantized codes
#           vchordrq scans, smart_search holds the full-precision vectors it
#           re-ranks with (in the TOAST up to Immich v3.x, inline in the heap
#           as halfvec from v4.0.0).
#         · writes Prometheus exposition text to a shared emptyDir
#   then:
#     push    (curl image) — POSTs those metrics to the Pushgateway
#
# A random probe vector each run samples different vchord lists, so the metric
# reflects true cache warmth rather than one hot list. Stock images only — never
# apt/pip install at runtime (see the status-page-pusher disk-write incident).
#
# The probe's own health is reported by immich_smart_search_probe_success in
# the metrics, not by the Job's exit code.
resource "kubernetes_cron_job_v1" "immich-search-probe" {
  metadata {
    name      = "immich-search-probe"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 1
    schedule                      = "23 */4 * * *" # every 4 hours since 2026-12-27 (was */9, */5 until 2026-11-03)
    starting_deadline_seconds     = 900            # a missed start waits 4 hours otherwise
    job_template {
      metadata {}
      spec {
        backoff_limit = 1
        # 180s, up from 120: the pod now also runs pg_prewarm over a ~665MB
        # index on the :00/:30 ticks, on top of the ANN probe.
        active_deadline_seconds    = 180
        ttl_seconds_after_finished = 120
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            volume {
              name = "shared"
              empty_dir {}
            }
            init_container {
              name  = "measure"
              image = "ghcr.io/immich-app/postgres:15-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf0e3c6a35df94ee8cd7ad413b5d1a5a0ff18fead0bb241b413f6d664110310"
              command = ["/bin/bash", "-c", <<-EOT
                set -uo pipefail
                OUT=/shared/metrics.prom

                # Re-prewarm the ~665MB vchord clip_index (was its own
                # clip-index-prewarm CronJob on */5 until 2026-08-16). The index
                # decays out of PG shared_buffers over DAYS under buffer
                # pressure from thumbnail/OCR/library jobs — the postgres
                # postStart hook prewarms once at pod start and
                # pg_prewarm.autoprewarm only reloads at startup, so nothing
                # else re-warms it during runtime. Every run since 2026-12-27
                # (6 a day; 48 on the :00/:30 ticks before), still far more
                # often than that decay needs. ImmichClipIndexColdCache
                # watches the actual residency percentage and is the backstop
                # if that assumption is ever wrong.
                #
                # Ordered deliberately: clip_index and the smart_search TOAST
                # are the smart-search read path and go in first, so that under
                # buffer pressure face_search's TOAST is the one that loses.
                # pg_prewarm does NOT descend into TOAST (proven 2026-09-06:
                # pg_prewarm('smart_search') warms 1,632 blocks of a 13MB stub and
                # 0 of the 88,320 TOAST blocks holding the vectors), which is why
                # a 100% clip_index residency reading could sit next to a 19.3s
                # query. reltoastrelid, not the pg_toast_NNNNN name, which is
                # OID-derived and changes across a dump/restore.
                if psql -v ON_ERROR_STOP=1 \
                    -c "SELECT pg_prewarm('clip_index');" \
                    -c "SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='smart_search' AND relnamespace='public'::regnamespace;" \
                    -c "SELECT pg_prewarm('smart_search');" \
                    -c "SELECT pg_prewarm(reltoastrelid) FROM pg_class WHERE relname='face_search' AND relnamespace='public'::regnamespace;" \
                    >/dev/null 2>&1; then
                  echo "prewarm ok"
                else
                  echo "prewarm FAILED" >&2
                fi

                # Two numbers, deliberately separate (2026-09-04, bead code-9hb8):
                #
                #   db_seconds   what POSTGRES says the query took. The outer
                #                projection runs once the sub-select below it has
                #                produced its row, so clock_timestamp() there minus
                #                statement_timestamp() (fixed when the backend
                #                received the statement) is the server-side elapsed
                #                time, parse and plan included. This is the series
                #                ImmichSmartSearchSlow and cluster-health check #46
                #                read, and it is what their thresholds were always
                #                meant to judge.
                #
                #   wall_seconds the old number: how long the psql PROCESS took,
                #                start to exit. Kept because it is the only evidence
                #                that the probe pod itself burns seconds, which is
                #                still unexplained. No alert reads it.
                #
                # Until now db_seconds carried the wall-clock value, so the alert
                # judged psql startup, DNS, TCP connect and pod scheduling against a
                # threshold named after query time. Measured over 8 days: the query
                # ran 0.085-0.600 s server-side while the probe reported up to
                # 19.52 s on days nothing was wrong. Post-mortem:
                # docs/post-mortems/2026-09-03-immich-smart-search-probe-measures-wall-clock.md
                success=1
                start=$(date +%s%3N)
                # THE QUERY SHAPE MATTERS MORE THAN THE TIMING METHOD (2026-09-06).
                # Until now this timed a bare ANN scan: no owner filter, no join,
                # no tiebreaker. That shape uses the vchordrq index and returns in
                # 70-94 ms. Immich never runs it. The real searchSmart query joins
                # asset, filters ownerId/visibility/deletedAt, and ends
                #   ORDER BY smart_search.embedding <=> $1, asset.id ASC
                # (server/src/repositories/search.repository.ts, still on upstream
                # main). That SECOND sort key means the index cannot satisfy the
                # ordering, so Postgres computes the distance for EVERY asset the
                # owner has and top-N sorts. Measured on a 59k-asset account, same
                # data, three query vectors: 1279/1321/1090 ms with the tiebreaker
                # against 10/15/20 ms without it. So the old gauge under-reported
                # what a user actually waits for by roughly 15x, and the 1 s alert
                # threshold was calibrated against a query nobody issues.
                #
                # Now timed against the LARGEST library on the instance, because
                # cost scales with the owner's asset count and the worst account is
                # the one worth alerting on. Picking it by count rather than by
                # name keeps this correct as libraries grow.
                q_ms=$(psql -v ON_ERROR_STOP=1 -tA -c "SELECT round(extract(epoch from clock_timestamp() - statement_timestamp()) * 1000) FROM (SELECT count(*) FROM (SELECT a.id FROM asset a INNER JOIN smart_search s ON a.id = s.\"assetId\" WHERE a.visibility != 'hidden' AND a.\"ownerId\" = (SELECT u.id FROM \"user\" u JOIN asset a2 ON a2.\"ownerId\" = u.id AND a2.\"deletedAt\" IS NULL GROUP BY u.id ORDER BY count(a2.id) DESC LIMIT 1) AND a.\"deletedAt\" IS NULL ORDER BY s.embedding <=> (SELECT embedding FROM smart_search ORDER BY random() LIMIT 1), a.id ASC LIMIT 21) t) q" 2>/tmp/err)
                rc=$?
                end=$(date +%s%3N)
                wall_ms=$((end - start))
                # Anything but a clean integer means the query did not finish. Fall
                # back to the wall clock so the series never goes missing (the
                # Pushgateway would otherwise keep serving the last good value and
                # hide the failure), and let probe_success carry the truth.
                if [ $rc -ne 0 ] || ! [[ $q_ms =~ ^[0-9]+$ ]]; then
                  success=0
                  cat /tmp/err >&2
                  q_ms=$wall_ms
                fi
                # The OLD shape, kept as a separate signal. It is the one query
                # that does use the vchordrq index, so it isolates index and cache
                # health from the plan problem above. Both slow means the index or
                # the buffer cache; only db_seconds slow means the plan.
                idx_ms=$(psql -tA -c "SELECT round(extract(epoch from clock_timestamp() - statement_timestamp()) * 1000) FROM (SELECT count(*) FROM (SELECT \"assetId\" FROM smart_search ORDER BY embedding <=> (SELECT embedding FROM smart_search ORDER BY random() LIMIT 1) LIMIT 100) s) q" 2>/dev/null)
                if [[ $idx_ms =~ ^[0-9]+$ ]]; then
                  idx=$(printf '%d.%03d' $((idx_ms/1000)) $((idx_ms%1000)))
                else
                  idx=-1
                fi
                dur=$(printf '%d.%03d' $((q_ms/1000)) $((q_ms%1000)))
                wall=$(printf '%d.%03d' $((wall_ms/1000)) $((wall_ms%1000)))
                pct=$(psql -tA -c "SELECT COALESCE(round(100.0*count(*)*8192/greatest(pg_relation_size('clip_index'::regclass),1),1),0) FROM pg_buffercache b JOIN pg_class c ON b.relfilenode=pg_relation_filenode(c.oid) WHERE c.relname='clip_index'" 2>/dev/null)
                if [ -z "$pct" ]; then pct=-1; fi
                # The other half of the smart-search read path. vchordrq scans the
                # quantized codes in clip_index, then RE-RANKS by reading the
                # full-precision vectors from smart_search. Until 2026-09-06
                # nothing measured them, so clip_index at 100% was read as "the
                # cache is fine" while the re-rank ran cold.
                # Where the vectors live depends on the schema: up to v3.x they
                # were vector(768) (3 KB, TOASTed, ~770MB of TOAST and a 13MB
                # heap stub); from v4.0.0 they are halfvec(768) (1.5 KB, stored
                # inline, a ~300MB heap and an empty TOAST) and clip_index is
                # built with rerank_in_table. So this measures the heap and its
                # TOAST together: measuring the TOAST alone read 0% (0 of 0
                # bytes) from the v4.0.0 upgrade on, with the heap 100% resident.
                # relforknumber=0: the sizes are main-fork sizes, so FSM/VM
                # buffers must not count.
                toast_pct=$(psql -tA -c "SELECT round(100.0*count(b.bufferid)*8192/greatest(pg_relation_size(c.oid)+COALESCE(pg_relation_size(NULLIF(c.reltoastrelid,0)),0),1),1) FROM pg_class c LEFT JOIN pg_buffercache b ON b.relfilenode IN (pg_relation_filenode(c.oid), pg_relation_filenode(NULLIF(c.reltoastrelid,0))) AND b.relforknumber=0 AND b.reldatabase=(SELECT oid FROM pg_database WHERE datname=current_database()) WHERE c.relname='smart_search' AND c.relnamespace='public'::regnamespace GROUP BY c.oid" 2>/dev/null)
                if [ -z "$toast_pct" ]; then toast_pct=-1; fi
                {
                  echo "# HELP immich_smart_search_db_seconds Postgres-reported elapsed time of Immich's ACTUAL searchSmart query (asset join, owner/visibility/deletedAt filters, and the asset.id tiebreaker) against the largest library on the instance."
                  echo "# TYPE immich_smart_search_db_seconds gauge"
                  echo "immich_smart_search_db_seconds $dur"
                  echo "# HELP immich_smart_search_probe_wall_seconds End-to-end wall clock of the probe psql process, including startup, DNS and connect. Context only, no alert reads it."
                  echo "# TYPE immich_smart_search_probe_wall_seconds gauge"
                  echo "immich_smart_search_probe_wall_seconds $wall"
                  echo "# HELP immich_clip_index_cached_pct Percent of clip_index vchord index resident in PG shared_buffers."
                  echo "# TYPE immich_clip_index_cached_pct gauge"
                  echo "immich_clip_index_cached_pct $pct"
                  # Consumed by ImmichSmartSearchToastColdCache in
                  # stacks/monitoring/modules/monitoring/alert_rules/immich-smart-search.yaml.
                  # Renaming this gauge without changing that alert leaves the
                  # alert silently never firing, so the two move together.
                  echo "# HELP immich_smart_search_index_seconds Postgres-reported time of a bare ANN scan that DOES use the vchordrq index (no owner filter, no tiebreaker). Index and cache health only; not what a user waits for. -1 means the query failed."
                  echo "# TYPE immich_smart_search_index_seconds gauge"
                  echo "immich_smart_search_index_seconds $idx"
                  echo "# HELP immich_smart_search_toast_cached_pct Percent of smart_search (heap plus its TOAST: the full-precision vectors the vchordrq re-rank reads) resident in PG shared_buffers. The name predates Immich v4, which moved the vectors inline into the heap."
                  echo "# TYPE immich_smart_search_toast_cached_pct gauge"
                  echo "immich_smart_search_toast_cached_pct $toast_pct"
                  echo "# HELP immich_smart_search_probe_success 1 if the probe ANN query succeeded."
                  echo "# TYPE immich_smart_search_probe_success gauge"
                  echo "immich_smart_search_probe_success $success"
                  echo "# HELP immich_smart_search_probe_last_run_timestamp Unix time of last probe run."
                  echo "# TYPE immich_smart_search_probe_last_run_timestamp gauge"
                  echo "immich_smart_search_probe_last_run_timestamp $(date +%s)"
                } > "$OUT"
                echo "probe dur=$dur wall=$wall idx=$idx pct=$pct toast_pct=$toast_pct success=$success"
                exit 0
              EOT
              ]
              env {
                name  = "PGHOST"
                value = "immich-postgresql.immich.svc.cluster.local"
              }
              env {
                name  = "PGUSER"
                value = "immich"
              }
              env {
                name  = "PGDATABASE"
                value = "immich"
              }
              env {
                name  = "PGCONNECT_TIMEOUT"
                value = "10"
              }
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "immich-secrets"
                    key  = "db_password"
                  }
                }
              }
              volume_mount {
                name       = "shared"
                mount_path = "/shared"
              }
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "64Mi" }
              }
            }
            container {
              name  = "push"
              image = "docker.io/curlimages/curl:8.24.0"
              command = [
                "curl", "-sf", "-m", "20", "--data-binary", "@/shared/metrics.prom",
                "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/immich-search-probe",
              ]
              volume_mount {
                name       = "shared"
                mount_path = "/shared"
              }
              resources {
                requests = { cpu = "10m", memory = "16Mi" }
                limits   = { memory = "32Mi" }
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Public share links (/share/<key>, /s/<slug>) are what strangers and crawlers
# reach, opened in a real browser, so they get the Turnstile gate. The rest of
# Immich stays on module.ingress-immich without it: the mobile app logs in
# through an in-app browser. More specific paths win in Traefik.
module "ingress-immich-shares" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": Immich checks the share key itself
  auth                    = "app"
  dns_type                = "none" # module.ingress-immich owns the record
  namespace               = kubernetes_namespace.immich.metadata[0].name
  name                    = "immich-shares"
  full_host               = "immich.viktorbarzin.me"
  ingress_path            = ["/share/", "/s/"]
  turnstile               = true
  service_name            = "immich-server"
  port                    = 2283
  tls_secret_name         = var.tls_secret_name
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-immich-rate-limit@kubernetescrd"]
  anti_ai_scraping        = false
  homepage_enabled        = false
  external_monitor        = false
}

module "ingress-immich" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": Immich has its own user auth + bearer-token API. Authentik
  # forward-auth on `/api/*` was 302-ing the iOS/Android Immich app and any
  # external API consumer. App-level auth is the gate now.
  auth      = "app"
  dns_type  = "non-proxied"
  namespace = kubernetes_namespace.immich.metadata[0].name
  name      = "immich"
  # No Turnstile gate: the mobile app logs in through an in-app browser (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile               = false
  service_name            = "immich-server"
  port                    = 2283
  tls_secret_name         = var.tls_secret_name
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-immich-rate-limit@kubernetescrd"]
  anti_ai_scraping        = false
  extra_annotations = {
    "gethomepage.dev/enabled"        = "true"
    "gethomepage.dev/description"    = "Photos library"
    "gethomepage.dev/icon"           = "immich.png"
    "gethomepage.dev/name"           = "Immich"
    "gethomepage.dev/group"          = "Media & Entertainment"
    "gethomepage.dev/widget.type"    = "immich"
    "gethomepage.dev/widget.url"     = "http://immich-server.immich.svc.cluster.local:2283"
    "gethomepage.dev/widget.version" = "2"
    "gethomepage.dev/pod-selector"   = ""
    # Homepage fills this in from its env (homepage-widget-secrets, stacks/homepage).
    "gethomepage.dev/widget.key" = "{{HOMEPAGE_VAR_IMMICH_TOKEN}}"
  }
}


resource "kubernetes_cron_job_v1" "postgresql-backup" {
  metadata {
    name      = "postgresql-backup"
    namespace = kubernetes_namespace.immich.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC). Weekly
    # since 2026-12-28 (plan docs/plans/2026-12-27-mysql-immich-delta-backups.md,
    # step 7, which planned monthly; Viktor chose weekly, with the main
    # Postgres): the WAL archive and the Thursday base cover the days between,
    # and the Friday postgresql-restore-test checks them.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    concurrency_policy        = "Replace"
    failed_jobs_history_limit = 5
    schedule                  = "0 0 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend = true
    # schedule                      = "* * * * *"
    # 600s (was 10s), as on the dbaas backup CronJobs: a 10s deadline dropped
    # the dbaas 00:00 run on 2026-06-13 when the CronJob controller was late
    # at the midnight backup tick, and this job shares that window.
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 10
    job_template {
      metadata {}
      spec {
        backoff_limit              = 3
        ttl_seconds_after_finished = 10
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            container {
              name  = "postgresql-backup"
              image = "docker.io/library/postgres:16.16-trixie"
              command = ["/bin/bash", "-c", <<-EOT
                set -euo pipefail
                # Push to the Pushgateway with Perl's core HTTP::Tiny: the image has no curl
                # or wget, and installing one at run time broke when bullseye-pgdg left apt.
                push_metrics() {
                  perl -MHTTP::Tiny -e 'local $/; my $b = <STDIN>; my $r = HTTP::Tiny->new(timeout => 30)->post($ARGV[0], {content => $b, headers => {"Content-Type" => "text/plain"}}); print STDERR "pushgateway: $r->{status} $r->{reason}\n"; exit($r->{success} ? 0 : 1)' "$1"
                }
                _t0=$(date +%s)
                _rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)

                export now=$(date +"%Y_%m_%d_%H_%M")
                # gzip, and a .partial name until the dump is complete (2026-10-20).
                # The plain 3.5 GB .sql went to NFS faster than writeback drained
                # it, and the dirty page cache counted against the 1Gi memory
                # limit: the memcg OOM killer took pg_dump on 10-19 and 10-20
                # (KernelOOMKiller), the Job retried, and each kill left a
                # truncated dump_*.sql behind. set -euo pipefail makes a failed
                # dump fail the pod instead of pushing a success timestamp.
                out=/backup/dump_$now.sql.gz
                trap 'rm -f "$out.partial"' EXIT
                pg_dumpall -h immich-postgresql -U immich | gzip -6 > "$out.partial"
                mv "$out.partial" "$out"
                trap - EXIT

                # 28 day retention: four weekly dumps. dump_*.sql are the
                # uncompressed dumps from before 2026-10-20; they age out under
                # the same rule.
                cd /backup
                find . -name "dump_*.sql" -type f -mtime +28 -delete
                find . -name "dump_*.sql.gz" -type f -mtime +28 -delete
                # A SIGKILLed run (OOM, node loss) skips the EXIT trap and leaves
                # its .partial. The patterns above never match it, so clear those
                # older than a day; the running dump's .partial is minutes old.
                find . -name "dump_*.sql.gz.partial" -type f -mtime +0 -delete

                _dur=$(($(date +%s) - _t0))
                _rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                echo "=== Backup IO Stats ==="
                echo "duration: $${_dur}s"
                echo "read:    $(( (_rb1 - _rb0) / 1048576 )) MiB"
                echo "written: $(( (_wb1 - _wb0) / 1048576 )) MiB"
                echo "output:  $(ls -lh "$out" | awk '{print $5}')"

                _out_bytes=$(stat -c%s "$out")
                push_metrics "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/immich-postgresql-backup" <<PGEOF || true
                backup_duration_seconds $${_dur}
                backup_read_bytes $(( _rb1 - _rb0 ))
                backup_written_bytes $(( _wb1 - _wb0 ))
                backup_output_bytes $${_out_bytes}
                backup_last_success_timestamp $(date +%s)
                PGEOF
              EOT
              ]
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "immich-secrets"
                    key  = "db_password"
                  }
                }
              }
              # Was the namespace LimitRange default (1Gi request and limit).
              resources {
                requests = {
                  cpu    = "100m"
                  memory = "256Mi"
                }
                limits = {
                  memory = "1Gi"
                }
              }
              volume_mount {
                name       = "postgresql-backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "postgresql-backup"
              persistent_volume_claim {
                claim_name = module.nfs_postgresql_host.claim_name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Weekly base backup for the WAL archive (plan step 2). Outside the nightly
# chain: Thursday 13:00 UTC, away from the Wednesday 13:00 CNPG base and the
# Tuesday 10:00 password rotation. Runs the server's own image, as the
# server's postgres uid, so pg_basebackup matches the server and the files
# match the archive's owner.
resource "kubernetes_cron_job_v1" "postgresql_base" {
  metadata {
    name      = "postgresql-base"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    schedule                      = "0 13 * * 4"
    starting_deadline_seconds     = 3600
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 3
    job_template {
      metadata {}
      spec {
        # One retry: a second base is harmless, and a failed push of the
        # success metric must show as a failed Job.
        backoff_limit = 1
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            security_context {
              run_as_user  = 999
              run_as_group = 999
            }
            container {
              name    = "postgresql-base"
              image   = local.immich_postgres_image
              command = ["bash", "/scripts/base-backup.sh"]
              env {
                name  = "PGHOST"
                value = "immich-postgresql"
              }
              env {
                name  = "PGUSER"
                value = "immich"
              }
              env {
                name  = "PGDATABASE"
                value = "immich"
              }
              env {
                name  = "POSTGRES_IMAGE"
                value = local.immich_postgres_image
              }
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "immich-secrets"
                    key  = "db_password"
                  }
                }
              }
              resources {
                requests = {
                  cpu    = "100m"
                  memory = "256Mi"
                }
                limits = {
                  memory = "1Gi"
                }
              }
              volume_mount {
                name       = "base"
                mount_path = "/base"
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
            }
            volume {
              name = "base"
              persistent_volume_claim {
                claim_name = module.nfs_postgresql_base.claim_name
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.immich_postgresql_backup_scripts.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Hourly (every 15 min until 2026-12-27; Viktor, R730 disk-operations plan): a
# restore marker for the weekly restore test, and the WAL archiver's state for
# the ImmichWal* alerts (files/archive-probe.sh). The marker is also the WAL
# activity that makes archive_timeout close a segment on an idle database, so
# ImmichWalArchivingFailing compares the newest archive with this probe's own
# run time, not with now.
resource "kubernetes_cron_job_v1" "postgresql_archive_probe" {
  metadata {
    name      = "postgresql-archive-probe"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    schedule                      = "17 * * * *"
    starting_deadline_seconds     = 300
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 1
    job_template {
      metadata {}
      spec {
        backoff_limit           = 0
        active_deadline_seconds = 900
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            security_context {
              run_as_user  = 999
              run_as_group = 999
            }
            container {
              name    = "postgresql-archive-probe"
              image   = local.immich_postgres_image
              command = ["bash", "/scripts/archive-probe.sh"]
              env {
                name  = "PGHOST"
                value = "immich-postgresql"
              }
              env {
                name  = "PGUSER"
                value = "immich"
              }
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "immich-secrets"
                    key  = "db_password"
                  }
                }
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.immich_postgresql_backup_scripts.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# Weekly restore test of the WAL archive (files/restore-test.sh, plan step
# 5), Friday 13:00 UTC, the day after the base. The init container restores
# the newest base and replays the archive to a marker of
# postgresql-archive-probe, with every source mounted read-only; the host
# copy on most Fridays, the Synology copy on the first Friday of a month.
# Only after it passes does the prune container delete bases older than the
# one before the tested base, and the WAL before that.
resource "kubernetes_cron_job_v1" "postgresql_restore_test" {
  metadata {
    name      = "postgresql-restore-test"
    namespace = kubernetes_namespace.immich.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    schedule                      = "0 13 * * 5"
    starting_deadline_seconds     = 3600
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 3
    job_template {
      metadata {}
      spec {
        backoff_limit           = 0
        active_deadline_seconds = 14400
        # The pod's scratch volume (10Gi) lives until the pod is deleted;
        # the Job and its logs go after 3 days (logs stay in Loki).
        ttl_seconds_after_finished = 259200
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            security_context {
              run_as_user  = 999
              run_as_group = 999
              fs_group     = 999
            }
            init_container {
              name    = "restore"
              image   = local.immich_postgres_image
              command = ["bash", "/scripts/restore-test.sh", "restore"]
              env {
                name  = "LIVE_HOST"
                value = "immich-postgresql"
              }
              env {
                name  = "PGUSER"
                value = "immich"
              }
              env {
                name  = "POSTGRES_IMAGE"
                value = local.immich_postgres_image
              }
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "immich-secrets"
                    key  = "db_password"
                  }
                }
              }
              resources {
                requests = {
                  cpu    = "200m"
                  memory = "1Gi"
                }
                limits = {
                  memory = "2Gi"
                }
              }
              volume_mount {
                name       = "scratch"
                mount_path = "/scratch"
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              volume_mount {
                name       = "base"
                mount_path = "/src/host/postgresql-base"
                read_only  = true
              }
              volume_mount {
                name       = "wal"
                mount_path = "/src/host/postgresql-wal"
                read_only  = true
              }
              volume_mount {
                name       = "synology"
                mount_path = "/src/synology"
                read_only  = true
              }
            }
            container {
              name    = "prune"
              image   = local.immich_postgres_image
              command = ["bash", "/scripts/restore-test.sh", "prune"]
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
              volume_mount {
                name       = "scratch"
                mount_path = "/scratch"
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              volume_mount {
                name       = "base"
                mount_path = "/prune/postgresql-base"
              }
              volume_mount {
                name       = "wal"
                mount_path = "/prune/postgresql-wal"
              }
            }
            volume {
              name = "scratch"
              ephemeral {
                volume_claim_template {
                  metadata {}
                  spec {
                    access_modes       = ["ReadWriteOnce"]
                    storage_class_name = "proxmox-lvm-encrypted-sas-scratch"
                    resources {
                      requests = {
                        storage = "10Gi"
                      }
                    }
                  }
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.immich_postgresql_backup_scripts.metadata[0].name
              }
            }
            volume {
              name = "base"
              persistent_volume_claim {
                claim_name = module.nfs_postgresql_base.claim_name
              }
            }
            volume {
              name = "wal"
              persistent_volume_claim {
                claim_name = module.nfs_postgresql_wal.claim_name
              }
            }
            volume {
              name = "synology"
              persistent_volume_claim {
                claim_name = module.nfs_synology_immich_copy.claim_name
                read_only  = true
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# POWER TOOLS

# resource "kubernetes_deployment" "powertools" {
#   metadata {
#     name      = "immich-powertools"
#    namespace = kubernetes_namespace.immich.metadata[0].name
#     labels = {
#       app = "immich-powertools"
#     }
#     annotations = {
#       "reloader.stakater.com/search" = "true"
#     }
#   }
#   spec {
#     replicas = 1
#     strategy {
#       type = "Recreate"
#     }
#     selector {
#       match_labels = {
#         app = "immich-powertools"
#       }
#     }
#     template {
#       metadata {
#         labels = {
#           app = "immich-powertools"
#         }
#         annotations = {
#         }
#       }
#       spec {

#         container {
#           image = "ghcr.io/varun-raj/immich-power-tools:latest"
#           name  = "owntracks"
#           port {
#             name           = "http"
#             container_port = 3000
#           }
#           env {
#             name  = "IMMICH_API_KEY"
#             value = "<change me>"
#           }
#           env {
#             name = "IMMICH_URL"
#             value = "http://immich-server.immich.svc.cluster.local"
#           }
#           env {
#             name  = "EXTERNAL_IMMICH_URL"
#             value = "https://immich.viktorbarzin.me"
#           }
#           env {
#             name  = "DB_USERNAME"
#             value = "immich"
#           }
#           env {
#             name  = "DB_PASSWORD"
#             value = data.vault_kv_secret_v2.secrets.data["db_password"]
#           }
#           env {
#             name = "DB_HOST"
#             value = "immich-postgresql.immich.svc.cluster.local"
#           }
#           # env {
#           #   name  = "DB_PORT"
#           #   value = "5432"
#           # }
#           env {
#             name  = "DB_DATABASE_NAME"
#             value = "immich"
#           }
#           env {
#             name  = "NODE_ENV"
#             value = "development"
#           }

#         }
#       }
#     }
#   }
# }


# resource "kubernetes_service" "powertools" {
#   metadata {
#     name      = "immich-powertools"
#    namespace = kubernetes_namespace.immich.metadata[0].name
#     labels = {
#       "app" = "immich-powertools"
#     }
#   }

#   spec {
#     selector = {
#       app = "immich-powertools"
#     }
#     port {
#       name        = "http"
#       port        = 80
#       target_port = 3000
#       protocol    = "TCP"
#     }
#   }
# }

# module "ingress-powertools" {
#   source          = "../../modules/kubernetes/ingress_factory"
#  namespace = kubernetes_namespace.immich.metadata[0].name
#   name            = "immich-powertools"
#   tls_secret_name = var.tls_secret_name
#   auth = "required"
# }
