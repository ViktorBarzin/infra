# garage: a cluster-only S3 store for Cloud Buckets (cloud render-parity B25,
# Viktor's decision V6: cluster-only S3, Apps proxy uploads, no public S3
# host). Docs: docs/architecture/garage.md, runbook docs/runbooks/garage.md.
#
#   Project App pods ---S3 :3900---------------> garage   (Calico: B26a's floor
#   cloud console, restore Jobs ---S3 :3900---->  (1 pod)   Pass + Project policy)
#   cloud reconciler, console --admin :3903---->  buckets, keys, quotas
#   monitoring (Prometheus) --/metrics :3903--->  (no token; policy-limited)
#   garage-backup CronJob ---S3 + admin-------->  rclone sync -> NFS
#   app_buckets namespaces ---S3 :3900--------->  (apps outside Cloud, below)
#   garage-app-buckets Job ---admin :3903------>  their buckets, keys, quotas
#
# One Garage node, replication_factor 1, started with `--single-node`: the
# server assigns its own layout on first start and leaves it alone after, so a
# fresh cluster built from Terraform is usable without hand steps. One copy of
# each object lives here; the nightly backup on NFS is the second.
#
# Storage, both on proxmox-lvm-encrypted-sas (the SAS RAID1 pool, where small
# hot volumes and databases go; docs/architecture/storage.md), each its own PVC:
#   metadata (LMDB)  1Gi, grows to 10Gi. Never on NFS: LMDB needs real locks
#                    and fsync.
#   data (blocks)    20Gi, grows to 260Gi. On 2026-11-21 the SAS thin pool
#                    (sas/data, 537.6 GiB) had 189.6 GiB written (21.5%), with
#                    530 GiB already promised to its volumes; 100Gi kept
#                    Garage under half of what was free below the 80% line.
#                    260Gi since 2026-12-26: the Postgres WAL archive
#                    (bucket pg-cluster-v18-wal, quota 160 GiB, peak about
#                    130 GB) came on top of the 100Gi. Viktor accepted the
#                    pool reaching 74-82% at that peak (pool 58.6% used that
#                    day), and SASThinPoolFilling moved to 85%. Each copy on
#                    NFS adds to the 3.3 of 4.0 TB already used there (87%).
#                    Raise the limit only after checking both.
#
# Credentials (Vault, written here write-only from ephemeral random values,
# so no plan or state holds them):
#   secret/garage        rpc_secret, admin_token. The pod reads them through
#                        ExternalSecret garage-secrets.
#   secret/cloud/garage  admin_token (the same value), admin_url, s3_url, for
#                        Cloud's reconciler. Kept apart so nothing in Cloud
#                        needs read on secret/garage.
#   secret/garage-apps/<bucket>
#                        S3_* for an app outside Cloud (local.app_buckets),
#                        read by that app's own ExternalSecret.
# CI's Vault policy may write both paths (stacks/vault, policy `ci`).

variable "nfs_server" { type = string }

locals {
  rg        = local.restart_groups.critical
  namespace = "garage"
  labels    = { app = "garage", "app.kubernetes.io/name" = "garage" }
  # Literal pins so Renovate tracks them, with the docker.io/ prefix Kyverno's
  # require-trusted-registries wants. Digests as well: the store holds Project
  # data, and a moved tag must not change the server under it. Cloud's
  # `cloud bucket restore` Job pins the same rclone string (stacks/cloud).
  garage_image = "docker.io/dxflrs/garage:v2.6.0@sha256:4b5a318fc9fe2fbec5d3af590eeafe05d83492e6411266fa0b9e215c20264013"
  rclone_image = "docker.io/rclone/rclone:1.76.0@sha256:7cbeec24a44f206067597c0368be4de90ae19a64d5113c7d1938bd737a81e466"
  python_image = "docker.io/library/python:3.15.3-alpine@sha256:13776e2caf0d34b5e76aedb7cec8682d4912b694e2cfda15ec7391124c1d211b"
  s3_port      = 3900
  admin_port   = 3903
  s3_url       = "http://garage.garage.svc.cluster.local:3900"
  admin_url    = "http://garage.garage.svc.cluster.local:3903"
  # The backup writes, and Cloud's restore Job reads, files owned by this
  # uid/gid (/srv/nfs/cloud-buckets is 10001:10001, mode 750).
  backup_uid = 10001
  # Who may reach S3 and the admin API (NetworkPolicy garage below).
  cloud_managed_label = "cloud.viktorbarzin.me/managed"
}

resource "kubernetes_namespace" "garage" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# ── Credentials ──

# Generated secrets that no state holds (ADR-0046): ephemeral values written
# to Vault through the write-only data_json_wo. Vault is written only when
# garage_secrets_version changes; raise it by one to rotate rpc_secret and
# admin_token together (docs/runbooks/garage.md, "Key rotation").
locals {
  garage_secrets_version = 1
}

# Garage wants the RPC secret as 32 bytes in hex.
ephemeral "random_bytes" "rpc_secret" {
  length = 32
}

ephemeral "random_password" "admin_token" {
  length  = 48
  special = false
}

resource "vault_kv_secret_v2" "garage" {
  mount = "secret"
  name  = "garage"
  data_json_wo = jsonencode({
    rpc_secret  = ephemeral.random_bytes.rpc_secret.hex
    admin_token = ephemeral.random_password.admin_token.result
  })
  data_json_wo_version = local.garage_secrets_version
  disable_read         = true
}

resource "vault_kv_secret_v2" "cloud_garage" {
  mount = "secret"
  name  = "cloud/garage"
  data_json_wo = jsonencode({
    admin_token = ephemeral.random_password.admin_token.result
    admin_url   = local.admin_url
    s3_url      = local.s3_url
  })
  data_json_wo_version = local.garage_secrets_version
  disable_read         = true
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "garage-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "garage-secrets"
      }
      dataFrom = [{
        extract = {
          key = "garage"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.garage, vault_kv_secret_v2.garage]
}

# ── Server ──

resource "kubernetes_config_map" "garage" {
  metadata {
    name      = "garage-config"
    namespace = kubernetes_namespace.garage.metadata[0].name
  }
  data = {
    "garage.toml" = file("${path.module}/files/garage.toml")
  }
}

# Both PVCs grow at 80% full (threshold 20% free), before GarageDiskFull at
# 85%, so the alert means a volume reached its storage_limit or the resizer
# is stuck.
#
# The metadata limit is 30Gi, not the 10Gi it started with (infra#241). The
# daily snapshot keeps an LMDB read transaction open for as long as the copy
# takes, and LMDB cannot reuse freed pages while one is open, so under heavy
# writes the live db.lmdb grows by several times its real size. On
# 2026-12-03 an 85-minute snapshot took db.lmdb from 0.9 to 8.3 GB (its
# compacted copy is 834 MB), filled the 10Gi volume, and S3 writes failed
# with "LMDB: No space". The freed pages are reused once the copy ends, but
# the file never shrinks, so the volume needs headroom above that peak.
resource "kubernetes_persistent_volume_claim" "meta" {
  wait_until_bound = false
  metadata {
    name      = "garage-meta-encrypted"
    namespace = kubernetes_namespace.garage.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "20%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "30Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted-sas"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
  lifecycle {
    # The autoresizer grows requests.storage; PVCs cannot shrink, so Terraform
    # must not try to set it back. After its first resize it also leaves
    # resize.topolvm.io/pre_capacity_bytes on the PVC for good; Terraform must
    # not strip it, or every resize shows as drift.
    ignore_changes = [
      spec[0].resources[0].requests,
      metadata[0].annotations["resize.topolvm.io/pre_capacity_bytes"],
    ]
  }
}

resource "kubernetes_persistent_volume_claim" "data" {
  wait_until_bound = false
  metadata {
    name      = "garage-data-encrypted"
    namespace = kubernetes_namespace.garage.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "20%"
      "resize.topolvm.io/increase"      = "50%"
      "resize.topolvm.io/storage_limit" = "260Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted-sas"
    resources {
      requests = {
        storage = "20Gi"
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].resources[0].requests,
      metadata[0].annotations["resize.topolvm.io/pre_capacity_bytes"],
    ]
  }
}

resource "kubernetes_deployment" "garage" {
  metadata {
    name      = "garage"
    namespace = kubernetes_namespace.garage.metadata[0].name
    labels = merge(local.labels, {
      tier = local.tiers.aux
    })
    annotations = {
      # A rotated token in garage-secrets restarts the server.
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate" # RWO volumes
    }
    selector {
      match_labels = local.labels
    }
    template {
      metadata {
        labels = local.labels
      }
      spec {
        priority_class_name = local.rg.class
        security_context {
          run_as_user            = 1000
          run_as_group           = 1000
          run_as_non_root        = true
          fs_group               = 1000
          fs_group_change_policy = "OnRootMismatch"
        }
        container {
          name  = "garage"
          image = local.garage_image
          # --single-node assigns this node's layout on the first start, with
          # the data volume's size as its capacity, and changes nothing on
          # later starts. Garage refuses to start with it once a layout has
          # other nodes.
          args = ["/garage", "server", "--single-node"]
          dynamic "env" {
            for_each = {
              GARAGE_RPC_SECRET  = "rpc_secret"
              GARAGE_ADMIN_TOKEN = "admin_token"
            }
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = "garage-secrets"
                  key  = env.value
                }
              }
            }
          }
          env {
            # Plain log lines for Loki, without colour codes.
            name  = "NO_COLOR"
            value = "1"
          }
          port {
            name           = "s3"
            container_port = local.s3_port
          }
          port {
            name           = "rpc"
            container_port = 3901
          }
          port {
            name           = "admin"
            container_port = local.admin_port
          }
          # /health is unauthenticated: 200 while this node can serve reads
          # and writes. It answers in milliseconds, but stalls past the
          # default 1 s timeout while the metadata disk is saturated
          # (infra#246). This is the only replica, so marking it unready
          # never moves traffic anywhere: it only turns slow requests into
          # ECONNREFUSED. Hence 5 s.
          readiness_probe {
            http_get {
              path = "/health"
              port = local.admin_port
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          liveness_probe {
            tcp_socket {
              port = local.admin_port
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            failure_threshold     = 5
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/garage.toml"
            sub_path   = "garage.toml"
            read_only  = true
          }
          volume_mount {
            name       = "meta"
            mount_path = "/var/lib/garage/meta"
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/garage/data"
          }
          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              # block_ram_buffer_max defaults to 256 MiB, on top of LMDB's
              # mapped pages. The page cache of db.lmdb is charged to this
              # cgroup too: with 1Gi the 1.3 GB database did not fit, it was
              # re-read from disk, and dirty pages were written back early
              # one by one instead of being coalesced (infra#246). 3Gi holds
              # the whole file plus room for dirty pages.
              memory = "3Gi"
            }
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.garage.metadata[0].name
          }
        }
        volume {
          name = "meta"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.meta.metadata[0].name
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

# Cluster-only: no Ingress, no public host, no DNS record (V6). RPC (3901) is
# not on the Service; there is no other node to talk to.
resource "kubernetes_service" "garage" {
  metadata {
    name      = "garage"
    namespace = kubernetes_namespace.garage.metadata[0].name
    labels    = local.labels
  }
  spec {
    selector = local.labels
    port {
      name        = "s3"
      port        = local.s3_port
      target_port = local.s3_port
    }
    port {
      name        = "admin"
      port        = local.admin_port
      target_port = local.admin_port
    }
  }
}

# Who may connect. Ingress only; Garage's own egress is not policed.
#   S3 3900:    every Cloud Project namespace (Calico tier `cloud` must Pass
#               the traffic first: B26a adds that to the Project egress floor
#               in stacks/cloud, and Cloud's Project policy allows it only for
#               Projects with a Bucket), all of namespace cloud (console,
#               reconciler, `cloud bucket restore` Jobs), this namespace (the
#               backup CronJob), uptime-kuma (its TCP monitor) and the
#               namespace of each app bucket (local.app_buckets).
#   admin 3903: the reconciler and the console pods in cloud (buckets, keys,
#               quotas), monitoring (/metrics, open without a token), this
#               namespace (the backup's key and grants), and the node network
#               for the kubelet's readiness probe on /health. Every admin call
#               but /health and /metrics needs the admin token; /metrics is
#               open (garage.toml), so this list is what guards it.
resource "kubernetes_network_policy_v1" "garage" {
  metadata {
    name      = "garage"
    namespace = kubernetes_namespace.garage.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = local.labels
    }
    policy_types = ["Ingress"]

    ingress {
      from {
        namespace_selector {
          match_labels = { (local.cloud_managed_label) = "true" }
        }
      }
      dynamic "from" {
        for_each = distinct(concat(["cloud", local.namespace, "uptime-kuma"], sort([for b in values(local.app_buckets) : b.namespace])))
        content {
          namespace_selector {
            match_labels = { "kubernetes.io/metadata.name" = from.value }
          }
        }
      }
      ports {
        port     = tostring(local.s3_port)
        protocol = "TCP"
      }
    }

    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "cloud" }
        }
        pod_selector {
          match_expressions {
            key      = "app"
            operator = "In"
            values   = ["cloud", "cloud-reconciler"]
          }
        }
      }
      dynamic "from" {
        for_each = ["monitoring", local.namespace]
        content {
          namespace_selector {
            match_labels = { "kubernetes.io/metadata.name" = from.value }
          }
        }
      }
      from {
        ip_block {
          cidr = "10.0.20.0/24"
        }
      }
      ports {
        port     = tostring(local.admin_port)
        protocol = "TCP"
      }
    }
  }
}

# ── Buckets for apps outside Cloud ──
#
# Cloud's reconciler makes the Buckets of Cloud Projects. An app deployed
# from its own stack gets its bucket here instead: one entry per bucket,
# with the namespace its pods run in and its size quota. For each:
#
#   Terraform          a key id (GK + 12 random bytes in hex, the form
#                      Garage's own CreateKey makes) and a secret (32 bytes)
#   Vault              secret/garage-apps/<bucket>: S3_ENDPOINT, S3_REGION,
#                      S3_BUCKET, S3_ACCESS_KEY_ID, S3_SECRET_ACCESS_KEY,
#                      the env names Cloud gives an App with a Bucket. The
#                      app's stack reads it with an ExternalSecret.
#   Job                garage-app-buckets (files/app_buckets.py) makes the
#                      bucket, sets its quota and its lifecycle rule
#                      (below), imports the key as
#                      app:<bucket> with read and write on that bucket, and
#                      deletes any older app:<bucket> key. It runs again when
#                      the script, the map or a key changes.
#   NetworkPolicy      the namespace may reach S3 on 3900 (garage, above).
#
# The key is imported rather than made by Garage, so that Terraform alone
# writes Vault and the Job needs no Vault token. A bucket past its quota
# refuses a write with S3 AccessDenied. Every app bucket has a global alias,
# so the nightly backup copies it like a Cloud Bucket ("Storage cost" in
# docs/runbooks/garage.md: each GiB costs about 4 to 5 GiB across the host).
# Removing an entry deletes its key and Vault entry, not the bucket.
#
# The key is a generated secret that no state holds (ADR-0046): ephemeral
# random bytes, written to Vault write-only when the bucket's key_version
# changes. To rotate a key, raise its key_version by one. The Job waits until
# garage-app-keys holds the new version, imports the new key and deletes the
# old one, and the app's ExternalSecret picks the new values up within its
# refresh interval.
locals {
  app_buckets = {
    # realestate-crawler web/ worker (bead wm-c4fg): listing photos and
    # floorplans (images/), LiDAR squares (lidar/), police.uk and Defra
    # answers, the ONSPD and OS Open Roads zips. 50 GiB was half of the data
    # volume's 100Gi limit before the WAL archive, so Cloud Buckets keep the
    # other half.
    wrongmove = { namespace = "wrongmove", quota_gib = 50, key_version = 1 }
    # The HA fleet's backup store (stacks/ha-fleet-backups): every Site's
    # nightly and pre-Reset Home Assistant backups and the golden backup.
    # 10 GiB for all Sites together; the fleet manager worker reports the
    # use and HAFleetBackupStoreNearFull warns at 80%.
    "ha-fleet-backups" = { namespace = "ha-fleet-backups", quota_gib = 10, key_version = 1 }
    # The tatkovagradina shop (stacks/tatkovagradina): product and review
    # photos at full size and their resized WebP copies, served through the
    # app's /img route, never public.
    tatkovagradina = { namespace = "tatkovagradina", quota_gib = 10, key_version = 1 }
    # basket (stacks/basket): the Bulgarian government's daily price ZIPs
    # (kzp/), Lidl UK leaflet PDFs (leaflets/) and Receipt photo tiles
    # (receipts/<sub>/). 20 GiB holds the gov archive to its sunset (about
    # 5.5 GB by August 2027) plus receipts.
    basket = { namespace = "basket", quota_gib = 20, key_version = 1 }
    # Langfuse, the Session viewer (stacks/langfuse, ADR-0057): the event
    # upload queue, one JSON object per ingested batch, which the worker reads
    # back into ClickHouse. Media upload stays off: Garage is cluster-only and
    # a browser could not fetch the files.
    # backup = false: the events are a week-long copy (stacks/langfuse
    # events_cleanup.tf deletes older ones); the Session store is the record.
    langfuse = { namespace = "langfuse", quota_gib = 20, key_version = 1, backup = false }
    # The WAL archive and weekly base backups of dbaas/pg-cluster-v18,
    # written by the CNPG Barman Cloud plugin (stacks/cnpg, ObjectStore in
    # stacks/dbaas; docs/plans/2026-12-26-postgres-wal-archive.md). The
    # ObjectStore keeps a 14-day recovery window, and barman keeps the newest
    # base older than that: up to 4 bases and 28 days of WAL, about 130 GB at
    # 45 GB of databases and 4-9 GB of WAL a day. 160 GiB leaves margin. A
    # full bucket stops archiving and WAL piles up in pg_wal, so the alerts
    # in stacks/monitoring (group "Postgres WAL archive") fire at 80%.
    # history = false: the backup copies it to current/ only (files/backup_sync.sh).
    "pg-cluster-v18-wal" = { namespace = "dbaas", quota_gib = 160, key_version = 1, history = false }
  }

  # Every app bucket aborts a multipart upload still unfinished this many
  # days after it began; Garage's lifecycle worker checks once a day at
  # midnight UTC and frees the parts. Viktor's call (2026-12-27): an upload
  # still unfinished after a day is garbage. A failed barman-cloud base
  # backup on 2026-12-26 left about 1.1 GB of parts in pg-cluster-v18-wal
  # that nothing removed. The Job owns each bucket's whole lifecycle configuration, so a
  # rule set by other means is replaced at its next run.
  app_bucket_abort_incomplete_upload_days = 1

  app_bucket_env = { for b in keys(local.app_buckets) : b => upper(replace(b, "-", "_")) }
  # The key versions the Job must see in garage-app-keys before it runs.
  app_keys_version = jsonencode({ for b, v in local.app_buckets : b => v.key_version })
}

ephemeral "random_bytes" "app_key_id" {
  for_each = local.app_buckets
  length   = 12
}

ephemeral "random_bytes" "app_key_secret" {
  for_each = local.app_buckets
  length   = 32
}

resource "vault_kv_secret_v2" "app_bucket" {
  for_each = local.app_buckets
  mount    = "secret"
  name     = "garage-apps/${each.key}"
  data_json_wo = jsonencode({
    S3_ENDPOINT          = local.s3_url
    S3_REGION            = "garage"
    S3_BUCKET            = each.key
    S3_ACCESS_KEY_ID     = "GK${ephemeral.random_bytes.app_key_id[each.key].hex}"
    S3_SECRET_ACCESS_KEY = ephemeral.random_bytes.app_key_secret[each.key].hex
  })
  data_json_wo_version = each.value.key_version
  disable_read         = true
}

# The same keys for the Job to import, copied by ESO. Not in garage-secrets:
# a change there restarts the server (Reloader), and an app key needs no
# restart. APP_KEYS_VERSION tells the Job which key versions the Secret holds.
resource "kubernetes_manifest" "app_bucket_keys" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "garage-app-keys"
      namespace = kubernetes_namespace.garage.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = "garage-app-keys"
        creationPolicy = "Owner"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          mergePolicy   = "Merge"
          data          = { APP_KEYS_VERSION = local.app_keys_version }
        }
      }
      data = flatten([
        for b, name in local.app_bucket_env : [
          { secretKey = "APP_KEY_ID_${name}", remoteRef = { key = vault_kv_secret_v2.app_bucket[b].name, property = "S3_ACCESS_KEY_ID" } },
          { secretKey = "APP_KEY_SECRET_${name}", remoteRef = { key = vault_kv_secret_v2.app_bucket[b].name, property = "S3_SECRET_ACCESS_KEY" } },
        ]
      ])
    }
  }
}

resource "kubernetes_config_map" "app_buckets" {
  metadata {
    name      = "garage-app-buckets"
    namespace = kubernetes_namespace.garage.metadata[0].name
  }
  data = {
    "app_buckets.py" = file("${path.module}/files/app_buckets.py")
    "app_buckets.json" = jsonencode({
      for b, v in local.app_buckets : b => {
        quota_bytes                  = v.quota_gib * 1024 * 1024 * 1024
        abort_incomplete_upload_days = local.app_bucket_abort_incomplete_upload_days
      }
    })
  }
}

resource "kubernetes_job_v1" "app_buckets" {
  metadata {
    name      = "garage-app-buckets"
    namespace = kubernetes_namespace.garage.metadata[0].name
  }
  spec {
    # A failed run fails the apply; the next apply tries again.
    backoff_limit = 1
    # No ttl_seconds_after_finished: Terraform owns the finished Job, and a
    # Job that deleted itself would be created again by every plan (see
    # stacks/nextcloud/external_storage.tf).
    template {
      metadata {
        labels = { app = "garage-app-buckets" }
      }
      spec {
        restart_policy = "Never"
        security_context {
          run_as_user     = local.backup_uid
          run_as_group    = local.backup_uid
          run_as_non_root = true
        }
        # ESO copies a new key into garage-app-keys a moment after the apply
        # writes it to Vault. Wait until the Secret holds the key versions of
        # this apply; the main container reads its env after this ends.
        init_container {
          name    = "wait-keys"
          image   = local.python_image
          command = ["/bin/sh", "-c", "until [ \"$(cat /keys/APP_KEYS_VERSION 2>/dev/null)\" = \"$WANT\" ]; do sleep 2; done"]
          env {
            name  = "WANT"
            value = local.app_keys_version
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }
          volume_mount {
            name       = "keys"
            mount_path = "/keys"
            read_only  = true
          }
        }
        container {
          name    = "ensure"
          image   = local.python_image
          command = ["python3", "-I", "/scripts/app_buckets.py"]
          env {
            name  = "APP_BUCKETS_FILE"
            value = "/scripts/app_buckets.json"
          }
          env {
            name  = "GARAGE_ADMIN_URL"
            value = local.admin_url
          }
          env {
            name = "GARAGE_ADMIN_TOKEN"
            value_from {
              secret_key_ref {
                name = "garage-secrets"
                key  = "admin_token"
              }
            }
          }
          env_from {
            secret_ref {
              name = kubernetes_manifest.app_bucket_keys.manifest.spec.target.name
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
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
          }
        }
        volume {
          name = "scripts"
          config_map {
            name = kubernetes_config_map.app_buckets.metadata[0].name
          }
        }
        volume {
          name = "keys"
          secret {
            secret_name = kubernetes_manifest.app_bucket_keys.manifest.spec.target.name
          }
        }
      }
    }
  }
  wait_for_completion = true
  timeouts {
    create = "5m"
  }
  lifecycle {
    # Run again when the script, the quotas or a key changes.
    replace_triggered_by = [kubernetes_config_map.app_buckets, vault_kv_secret_v2.app_bucket]
    ignore_changes       = [spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
  depends_on = [kubernetes_deployment.garage, kubernetes_network_policy_v1.garage]
}

# ── Backup ──
#
# Nightly, for every bucket: rclone sync from Garage into
# /srv/nfs/cloud-buckets/current/<bucket>/, with what the sync overwrites or
# deletes moved to /srv/nfs/cloud-buckets/<YYYY-MM-DD>/<bucket>/; the newest 7
# dated directories stay (files/backup_sync.sh). Cloud's `cloud bucket
# restore` (B26c) reads that layout. So an object that changed every night has
# up to 8 copies: current plus 7 dated ones. An app bucket marked
# history = false gets current/ only (NO_HISTORY_BUCKETS). /srv/nfs goes on to sda by
# nfs-mirror and to the Synology by offsite-sync, like every other dump.
#
# The directory must exist on the PVE host before the first run, owned by the
# backup uid:
#   ssh root@192.168.1.127 'mkdir -p /srv/nfs/cloud-buckets && chown 10001:10001 /srv/nfs/cloud-buckets && chmod 750 /srv/nfs/cloud-buckets'
module "nfs_backup" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "garage-backup-host"
  namespace          = kubernetes_namespace.garage.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/cloud-buckets"
  storage            = "100Gi"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_config_map" "backup" {
  metadata {
    name      = "garage-backup-scripts"
    namespace = kubernetes_namespace.garage.metadata[0].name
  }
  data = {
    "backup_prepare.py" = file("${path.module}/files/backup_prepare.py")
    "backup_sync.sh"    = file("${path.module}/files/backup_sync.sh")
  }
}

resource "kubernetes_cron_job_v1" "backup" {
  metadata {
    name      = "garage-backup"
    namespace = kubernetes_namespace.garage.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night, with the other dumps, before
    # nfs-mirror copies /srv/nfs onwards.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy = "Forbid"
    # Not used while suspended: nightly-chain starts the Job with
    # `kubectl create job --from=cronjob/garage-backup` (00:00 UTC onwards),
    # which still updates lastSuccessfulTime.
    schedule                      = "30 1 * * *"
    suspend                       = true
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        # No retry: a failed run reports its failure and the next night tries
        # again; a retry would be a second run on the same day.
        backoff_limit = 0
        # Under nightly-chain's 2 h per-dump limit. A first sync of a full
        # 100 GiB store over NFS may need longer; then run it by hand.
        active_deadline_seconds = 6600
        template {
          metadata {
            labels = { app = "garage-backup" }
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            security_context {
              run_as_user     = local.backup_uid
              run_as_group    = local.backup_uid
              run_as_non_root = true
            }
            init_container {
              name    = "prepare"
              image   = local.python_image
              command = ["python3", "-I", "/scripts/backup_prepare.py"]
              env {
                name  = "GARAGE_ADMIN_URL"
                value = local.admin_url
              }
              env {
                name  = "GARAGE_S3_URL"
                value = local.s3_url
              }
              env {
                # App buckets marked backup = false (local.app_buckets).
                name  = "NO_BACKUP_BUCKETS"
                value = join(",", sort([for b, v in local.app_buckets : b if !try(v.backup, true)]))
              }
              env {
                name = "GARAGE_ADMIN_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "garage-secrets"
                    key  = "admin_token"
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
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
            }
            container {
              name    = "sync"
              image   = local.rclone_image
              command = ["/bin/sh", "/scripts/backup_sync.sh"]
              env {
                name  = "BACKUP_ROOT"
                value = "/backup"
              }
              env {
                name  = "KEEP"
                value = "7"
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                # App buckets marked history = false (local.app_buckets).
                name  = "NO_HISTORY_BUCKETS"
                value = join(",", sort([for b, v in local.app_buckets : b if !try(v.history, true)]))
              }
              env {
                # rclone keeps its cache and lock files here.
                name  = "HOME"
                value = "/tmp"
              }
              env {
                # Keeps rclone from writing faster than NFS takes the data;
                # see the memory limit below. 40 MB/s copies a 10 GB base
                # backup in about 4 minutes.
                name  = "RCLONE_BWLIMIT"
                value = "40M"
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "128Mi"
                }
                # Page cache of the files rclone writes counts against this
                # limit. The WAL bucket's base backup is one ~10 GB object, and
                # at 512Mi its dirty NFS pages got the container OOM-killed
                # (2026-12-26). At 2Gi it happened again on 2026-12-27 19:51
                # (rails-garage-backup-18b774f-1000, a new base backup): the
                # kernel's memcg dump showed 1.78 GB dirty and 0.28 GB under
                # writeback against 60 MB of rclone itself. NFS has no
                # per-cgroup writeback, so only the node-wide dirty limit
                # (vm.dirty_ratio 20% of ~20 GB dirtyable, about 4 GB) slows
                # the writer, and a limit below that fills first. 4Gi is the
                # namespace LimitRange maximum; RCLONE_BWLIMIT above keeps the
                # dirty backlog small in the first place.
                limits = {
                  memory = "4Gi"
                }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
                read_only  = true
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
              volume_mount {
                name       = "tmp"
                mount_path = "/tmp"
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.backup.metadata[0].name
              }
            }
            # The backup key's secret: memory only, gone with the pod.
            volume {
              name = "work"
              empty_dir {
                medium     = "Memory"
                size_limit = "1Mi"
              }
            }
            volume {
              name = "tmp"
              empty_dir {
                size_limit = "256Mi"
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_backup.claim_name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
}

# ADR-0046: the generated values moved to ephemeral resources and write-only
# Vault writes, and garage-app-keys to an ExternalSecret that adopted it.
# Forget the old resources without deleting the live Secret.
removed {
  from = random_bytes.rpc_secret
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_password.admin_token
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_bytes.app_key_id
  lifecycle {
    destroy = false
  }
}

removed {
  from = random_bytes.app_key_secret
  lifecycle {
    destroy = false
  }
}

removed {
  from = kubernetes_secret.app_bucket_keys
  lifecycle {
    destroy = false
  }
}
