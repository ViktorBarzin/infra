variable "nfs_server" { type = string }

variable "image_tag" {
  type        = string
  default     = "latest"
  description = "broker-sync image tag. Use 8-char git SHA in CI; :latest only for local trials."
}

resource "kubernetes_namespace" "broker_sync" {
  metadata {
    name = "broker-sync"
    labels = {
      "istio-injection" = "disabled"
      tier              = local.tiers.aux
      # The Fidelity scrape drives chrome-service over CDP, because Akamai
      # refuses a plain headless Chrome (see BROKER_SYNC_CDP_URL below).
      # chrome-service's ws-ingress NetworkPolicy allows port 9222 only from
      # namespaces carrying this label, so without it the job dies on
      # "connect ETIMEDOUT 10.97.192.30:9222".
      "chrome-service.viktorbarzin.me/client" = "true"
      "restart-group"                         = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Secrets for all providers. Seeded in Vault at `secret/broker-sync`:
#   wf_base_url         — e.g. https://wealthfolio.viktorbarzin.me
#   wf_username         — Wealthfolio login username
#   wf_password         — Wealthfolio login password (cleartext; server stores Argon2id)
#   trading212_api_keys — JSON array of {account_id, account_type, api_key, name, currency}
#   imap_host, imap_user, imap_password, imap_directory — for InvestEngine + Schwab email ingest
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "broker-sync-secrets"
      namespace = kubernetes_namespace.broker_sync.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "broker-sync-secrets"
      }
      dataFrom = [{
        extract = {
          key = "broker-sync"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.broker_sync]
}

# Canonical data dir — SQLite watermarks, FX cache, CSV drop/archive, Wealthfolio session cache.
# Encrypted because we're storing brokerage tokens, session cookies, and transaction history.
resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "broker-sync-data-encrypted"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "5Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = { storage = "1Gi" }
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

locals {
  broker_sync_image = "ghcr.io/viktorbarzin/wealthfolio-sync:${var.image_tag}"

  # Shared env block for every CronJob: auth into Wealthfolio + data path.
  common_env = [
    { name = "BROKER_SYNC_DATA_DIR", value = "/data", from = null },
    { name = "WF_SESSION_PATH", value = "/data/wealthfolio_session.json", from = null },
    { name = "WF_BASE_URL", value = null, from = "wf_base_url" },
    { name = "WF_USERNAME", value = null, from = "wf_username" },
    { name = "WF_PASSWORD", value = null, from = "wf_password" },
  ]
}

# Phase 0 liveness: proves the image + namespace + PVC + ESO wiring end-to-end.
# Suspended by default; toggle to false to run.
resource "kubernetes_cron_job_v1" "version_probe" {
  metadata {
    name      = "broker-sync-version"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "version-probe" }
  }
  spec {
    schedule                      = "0 1 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "version-probe" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "version"]
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "128Mi" }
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

# Trading212 steady-state daily sync. Phase 1 deliverable.
resource "kubernetes_cron_job_v1" "trading212" {
  metadata {
    name      = "broker-sync-trading212"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "trading212" }
  }
  spec {
    schedule                      = "0 2 * * *" # 02:00 UK
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 300
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "trading212" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            # See imap cron — without fsGroup=10001 the broker user (uid=10001
            # gid=999) can't write the sqlite3 journal next to /data/sync.db
            # and the dedup.record() call after a successful WF import crashes
            # with "attempt to write a readonly database".
            security_context {
              fs_group = 10001
            }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "trading212", "--mode", "steady"]

              env {
                name  = "BROKER_SYNC_DATA_DIR"
                value = "/data"
              }
              env {
                name  = "WF_SESSION_PATH"
                value = "/data/wealthfolio_session.json"
              }
              env {
                name = "WF_BASE_URL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_base_url"
                  }
                }
              }
              env {
                name = "WF_USERNAME"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_username"
                  }
                }
              }
              env {
                name = "WF_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_password"
                  }
                }
              }
              env {
                name = "T212_API_KEYS_JSON"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "trading212_api_keys"
                  }
                }
              }

              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                requests = { cpu = "20m", memory = "128Mi" }
                limits   = { memory = "256Mi" }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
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

# IBKR Flex Web Service daily sync. Phase 2c deliverable.
# Pulls the Activity Flex Query (Trades + Cash + OpenPositions), maps to
# broker-sync Activities, runs them through the shared pipeline, then
# reconciles broker-reported OpenPositions against WF-computed quantities.
resource "kubernetes_cron_job_v1" "ibkr" {
  metadata {
    name      = "broker-sync-ibkr"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "ibkr" }
  }
  spec {
    schedule                      = "0 2 * * *" # 02:00 UK
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 300
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "ibkr" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            security_context {
              fs_group = 10001
            }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "ibkr"]

              env {
                name  = "BROKER_SYNC_DATA_DIR"
                value = "/data"
              }
              env {
                name  = "WF_SESSION_PATH"
                value = "/data/wealthfolio_session.json"
              }
              env {
                name = "WF_BASE_URL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_base_url"
                  }
                }
              }
              env {
                name = "WF_USERNAME"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_username"
                  }
                }
              }
              env {
                name = "WF_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_password"
                  }
                }
              }
              env {
                name = "IBKR_FLEX_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "ibkr_flex_token"
                  }
                }
              }
              env {
                name = "IBKR_FLEX_QUERY_ID"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "ibkr_flex_query_id"
                  }
                }
              }
              env {
                name = "IBKR_ACCOUNT_ID_UPSTREAM"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "ibkr_account_id_upstream"
                  }
                }
              }

              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                requests = { cpu = "20m", memory = "128Mi" }
                limits   = { memory = "256Mi" }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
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

# IMAP ingest — InvestEngine + Schwab email parsers, one combined pod.
# Phase 2 deliverable. Defined ahead of implementation so the rollout is
# one `tf apply` once the image supports the CLI subcommand.
resource "kubernetes_cron_job_v1" "imap" {
  metadata {
    name      = "broker-sync-imap"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "imap" }
  }
  spec {
    schedule                      = "30 2 * * *" # 02:30 UK, 30min after T212
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    # 2026-05-27: RESUSPENDED. Despite BROKER_SYNC_IMAP_EXCLUDE_PROVIDERS=invest-engine
    # being set on the cronjob (commit a4dab03), 39 IMAP-source IE BUYs were
    # re-inserted into Wealthfolio at 2026-05-27T09:22:18 UTC — exactly the
    # rows I'd deleted yesterday during the £252k dedup. The 02:30 cron at
    # 02:30 UTC today logged `ie_skipped=53` (skip is working), so the 09:22
    # source is something else we haven't pinpointed yet. Suspending eliminates
    # one possible vector (e.g., manual reruns / replay queues / future bugs
    # where the exclude env doesn't bind correctly). Schwab vest ingestion is
    # the only thing we lose; it can be unsuspended once the IE re-dup root
    # cause is fixed (researcher subagent investigating; beads task pending).
    # Also see code-9ko8 (pre-existing reliability issues).
    suspend = false
    job_template {
      metadata {}
      spec {
        # 4 retries: the wait below is skipped if Kyverno itself is down.
        backoff_limit              = 4
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "imap" }
            # A host restart on 2026-10-23 ran this while its dependencies were
            # still starting, and it failed. Kyverno injects a wait-for init
            # container per entry, so the pod waits for Wealthfolio and the
            # Pushgateway instead.
            annotations = {
              "dependency.kyverno.io/wait-for" = "wealthfolio.wealthfolio:80,prometheus-prometheus-pushgateway.monitoring:9091"
            }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            # The broker image's user is uid=10001 gid=999, but the shared
            # data PVC's /data root was created with gid=10001 (legacy from
            # an earlier image build). Without fsGroup the pod can't write
            # to the directory — sqlite3 can't create the journal next to
            # sync.db, hits 'attempt to write a readonly database'.
            # fsGroup=10001 adds the matching gid to the pod's supplemental
            # groups so writes succeed.
            security_context {
              fs_group = 10001
            }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "imap-ingest"]

              env {
                name  = "BROKER_SYNC_DATA_DIR"
                value = "/data"
              }
              # 2026-05-27 (afternoon, post-incident): IE-via-IMAP is now
              # STRUCTURALLY OPT-IN at the code level — broker_sync.providers.imap
              # default-excludes `invest-engine`. The earlier "standardise on IMAP
              # for IE" comment was inverted after a sibling Claude session ran
              # broker-sync imap-ingest at 09:22 UTC without the EXCLUDE env and
              # re-imported the 39 IE BUYs/DEPOSITs the previous day's dedup had
              # removed. To re-enable IE-via-IMAP, add:
              #   env {
              #     name  = "BROKER_SYNC_IMAP_INCLUDE_PROVIDERS"
              #     value = "invest-engine"
              #   }
              # Until that env is set, only Schwab is parsed (the canonical use
              # of the IMAP path — Schwab has no public API).
              # See post-mortem in beads code-dc1b.
              env {
                name  = "WF_SESSION_PATH"
                value = "/data/wealthfolio_session.json"
              }
              env {
                name = "WF_BASE_URL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_base_url"
                  }
                }
              }
              env {
                name = "WF_USERNAME"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_username"
                  }
                }
              }
              env {
                name = "WF_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_password"
                  }
                }
              }
              env {
                name = "IMAP_HOST"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "imap_host"
                  }
                }
              }
              env {
                name = "IMAP_USER"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "imap_user"
                  }
                }
              }
              env {
                name = "IMAP_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "imap_password"
                  }
                }
              }
              env {
                name = "IMAP_DIRECTORY"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "imap_directory"
                  }
                }
              }

              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                requests = { cpu = "10m", memory = "64Mi" }
                limits   = { memory = "256Mi" }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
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

# CSV drop-folder processor — Scottish Widows, Fidelity quarterly, Freetrade, etc.
# Phase 3 deliverable. Suspended until CLI subcommand lands.
resource "kubernetes_cron_job_v1" "csv_drop" {
  metadata {
    name      = "broker-sync-csv"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "csv" }
  }
  spec {
    schedule                      = "0 3 * * *" # 03:00 UK
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    suspend                       = true
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "csv" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "csv-drop"]

              env {
                name  = "BROKER_SYNC_DATA_DIR"
                value = "/data"
              }
              env {
                name  = "WF_SESSION_PATH"
                value = "/data/wealthfolio_session.json"
              }
              env {
                name = "WF_BASE_URL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_base_url"
                  }
                }
              }
              env {
                name = "WF_USERNAME"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_username"
                  }
                }
              }
              env {
                name = "WF_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_password"
                  }
                }
              }

              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                requests = { cpu = "10m", memory = "64Mi" }
                limits   = { memory = "128Mi" }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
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

# Monthly HMRC FX reconciliation — rewrites last-month activities with official
# HMRC rates once they publish. Phase 1 tail / Phase 2 deliverable.
resource "kubernetes_cron_job_v1" "fx_reconcile" {
  metadata {
    name      = "broker-sync-fx-reconcile"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "fx-reconcile" }
  }
  spec {
    schedule                      = "5 5 7 * *" # 05:05 UK on the 7th
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    suspend                       = true
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "fx-reconcile" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "fx-reconcile"]

              env {
                name  = "BROKER_SYNC_DATA_DIR"
                value = "/data"
              }
              env {
                name  = "WF_SESSION_PATH"
                value = "/data/wealthfolio_session.json"
              }
              env {
                name = "WF_BASE_URL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_base_url"
                  }
                }
              }
              env {
                name = "WF_USERNAME"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_username"
                  }
                }
              }
              env {
                name = "WF_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_password"
                  }
                }
              }

              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                requests = { cpu = "10m", memory = "64Mi" }
                limits   = { memory = "128Mi" }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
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

# Backup: snapshot sync.db / fx.db / csv-archive into NFS daily, keep 30 days.
# Convention from docs/agents/storage-backup.md: every proxmox-lvm app needs a backup
# CronJob writing to /mnt/main/<app>-backup/ on the PVE host (served over NFS).
resource "kubernetes_cron_job_v1" "backup" {
  metadata {
    name      = "broker-sync-backup"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "backup" }
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    schedule = "15 4 * * *" # 04:15 UK — after all syncs
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    job_template {
      metadata {}
      spec {
        # A preempted or evicted pod is not a failed backup, but it counts
        # against backoff_limit. k8s-node4 runs at its 110-pod cap (109 on
        # 2026-12-20) and this job is pinned there, so a DaemonSet rollout
        # (metallb-speaker at 00:02 that night) preempted the tier-4 pod twice
        # and failed broker-sync-backup-chain-202612200000 (BackupCronJobFailed)
        # before the script ran. 4 retries absorb a rollout; the script is
        # idempotent (a new timestamped dir per run). pod_failure_policy with
        # Ignore on DisruptionTarget would be exact, but the provider forces a
        # CronJob replacement for it.
        backoff_limit              = 4
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "backup" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            container {
              name  = "backup"
              image = "alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
              set -eu
              TIMESTAMP=$(date +%Y-%m-%dT%H-%M-%S)
              BACKUP_DIR="/backup/$TIMESTAMP"
              mkdir -p "$BACKUP_DIR"
              cp -a /data/sync.db "$BACKUP_DIR/" 2>/dev/null || true
              cp -a /data/fx.db "$BACKUP_DIR/" 2>/dev/null || true
              if [ -d /data/csv-archive ]; then
                cp -a /data/csv-archive "$BACKUP_DIR/"
              fi
              # Retention: keep last 30 days.
              find /backup -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} +
              echo "Backup complete: $BACKUP_DIR"
              EOT
              ]
              volume_mount {
                name       = "data"
                mount_path = "/data"
                read_only  = true
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
              resources {
                requests = { cpu = "5m", memory = "16Mi" }
                limits   = { memory = "64Mi" }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
              }
            }
            volume {
              name = "backup"
              nfs {
                server = var.nfs_server
                path   = "/srv/nfs/broker-sync-backup"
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

# -----------------------------------------------------------------------------
# Fidelity UK PlanViewer — monthly pension contribution sync
#
# Architecture notes:
# - The CLI (`broker-sync fidelity-ingest`) loads storage_state.json, boots
#   headless Chromium, scrapes the transaction history + valuation JSON, and
#   posts DEPOSIT activities to Wealthfolio. See
#   broker-sync/docs/providers/fidelity-planviewer.md for the seed workflow.
# - Storage_state is staged to Vault (`secret/broker-sync` →
#   `fidelity_storage_state`). ESO projects all broker-sync keys into the
#   shared `broker-sync-secrets` K8s Secret; an init container writes the
#   JSON blob to the PVC so the main container can load it.
# - Image needs Chromium baked in — add the `fidelity-capable: "true"` label
#   so the Dockerfile/CI treats this CronJob's pod spec as the Playwright
#   variant. Until the Playwright image ships, keep `suspend = true`.
# - Schedule: 05:00 UK on the 20th of each month — well after Viktor's mid-
#   month payroll contribution has settled (finance history shows credits
#   landing 13th-18th).
resource "kubernetes_cron_job_v1" "fidelity" {
  metadata {
    name      = "broker-sync-fidelity"
    namespace = kubernetes_namespace.broker_sync.metadata[0].name
    labels    = { app = "broker-sync", component = "fidelity" }
  }
  spec {
    # Twice monthly, not monthly. The login skips its SMS step only while
    # the PingFederate device-trust cookies are alive, and those last 30
    # days: seeded 2026-09-20 19:44, they would have expired barely 14 hours
    # after a 20 Oct monthly run. Each successful login re-issues them, so
    # running on the 1st and 15th (a 14 to 17 day gap) keeps the trust
    # rolling well clear of expiry instead of racing it. It also halves how
    # stale the pension value can get.
    schedule                      = "0 5 1,15 * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 5
    # Unsuspended 2026-05-17 after the delta gains-offset emission landed
    # (broker-sync @98c4729). Manual trigger:
    #   kubectl -n broker-sync create job fid-now \
    #     --from=cronjob/broker-sync-fidelity
    # NB: storage_state expires every 30-90 days — see code-r9n for the
    # chrome-service-driven re-seed runbook.
    suspend = false
    job_template {
      metadata {}
      spec {
        backoff_limit              = 1
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = { app = "broker-sync", component = "fidelity" }
          }
          spec {
            restart_policy = "OnFailure"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # Pin every job that mounts the shared RWO data volume to one node:
            # cross-node scheduling forced a nightly detach/attach cycle whose
            # QMP hotplug intermittently ghost-attaches on disk-heavy VMs and
            # wedges all broker-sync jobs in ContainerCreating (2026-07-01/02).
            # One node = volume attaches once and stays put.
            node_selector = { "kubernetes.io/hostname" = "k8s-node4" }
            # Same fsGroup the trading212 and imap jobs carry, and for the
            # same reason: the broker image is uid=10001 gid=999 while the
            # shared data PVC's /data root is gid=10001, so without the
            # supplemental group sqlite3 cannot create its journal next to
            # sync.db and the run dies on "attempt to write a readonly
            # database". This job never had the block, so measured
            # 2026-09-20 it got all the way through the PlanViewer scrape
            # and then failed recording dedup rows.
            security_context {
              fs_group        = 10001
              run_as_non_root = false
            }
            # Materialise the JSON storage_state from the projected Secret
            # onto the PVC where Playwright expects to read it. Init container
            # runs as root; the main broker-sync container runs as uid 10001,
            # so we chown+chmod 600 to grant read access to the broker user.
            init_container {
              name  = "stage-storage-state"
              image = "busybox:1.38"
              command = ["/bin/sh", "-c", <<-EOT
              set -eu
              mkdir -p /data
              LIVE=/data/fidelity_storage_state.json
              SEED=/secrets/fidelity_storage_state
              # Seed from Vault only when the PVC has no state, or when the
              # Vault copy is NEWER (someone has just re-seeded by hand).
              #
              # This used to copy unconditionally, which quietly defeated the
              # whole session mechanism: the scrape refreshes the state on the
              # PVC at the end of every run, and the next run overwrote it
              # with whatever Vault held. The cookies that matter are the
              # 30-day device-trust pair PingFederate writes
              # (TMXUpdateIDFAdpt.previous.subjects and
              # WISOSCheckIDFAdptAP001556.previous.subjects), so never
              # carrying the refreshed copy forward meant the trust aged out
              # against a monthly schedule instead of rolling.
              if [ ! -s "$LIVE" ] || [ "$SEED" -nt "$LIVE" ]; then
                echo "seeding storage_state from Vault"
                cp "$SEED" "$LIVE"
              else
                echo "keeping the refreshed storage_state already on the PVC"
              fi
              chown 10001:10001 "$LIVE"
              chmod 600 "$LIVE"
              EOT
              ]
              volume_mount {
                name       = "secrets"
                mount_path = "/secrets"
                read_only  = true
              }
              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                requests = { cpu = "5m", memory = "8Mi" }
                limits   = { memory = "32Mi" }
              }
            }
            container {
              name    = "broker-sync"
              image   = local.broker_sync_image
              command = ["broker-sync", "fidelity-ingest"]

              env {
                name  = "BROKER_SYNC_DATA_DIR"
                value = "/data"
              }
              env {
                name  = "WF_SESSION_PATH"
                value = "/data/wealthfolio_session.json"
              }
              env {
                name  = "FIDELITY_STORAGE_STATE_PATH"
                value = "/data/fidelity_storage_state.json"
              }
              # PlanViewer sits behind Akamai, which serves a plain headless
              # Chrome an "Access Denied" edge page before anything renders.
              # Measured 2026-09-20: this job had never once succeeded since
              # it was created on 2026-04-18, and the cluster's headful
              # stealth Chrome reaches the same two hosts with a 200. Drive
              # that over CDP instead of launching our own browser.
              env {
                name  = "BROKER_SYNC_CDP_URL"
                value = "http://chrome-service.chrome-service.svc.cluster.local:9222"
              }
              env {
                name = "FIDELITY_PLAN_ID"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "fidelity_plan_id"
                  }
                }
              }
              # A saved storage_state cannot carry a monthly run: PlanViewer's
              # app session idles out in ~15 minutes and the PingFederate SSO
              # session behind it lasts hours, so the job always arrives at the
              # login form. These let it log itself back in; the 30-day
              # device-trust cookies in the storage_state keep it off the SMS
              # path. Both keys already existed in the secret and were simply
              # never passed to the container.
              env {
                name = "FIDELITY_EMAIL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "fidelity_email"
                  }
                }
              }
              env {
                name = "FIDELITY_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "fidelity_password"
                  }
                }
              }
              env {
                name = "WF_BASE_URL"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_base_url"
                  }
                }
              }
              env {
                name = "WF_USERNAME"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_username"
                  }
                }
              }
              env {
                name = "WF_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "broker-sync-secrets"
                    key  = "wf_password"
                  }
                }
              }
              volume_mount {
                name       = "data"
                mount_path = "/data"
              }
              resources {
                # Chromium is hungry — headless shell + page rendering
                # comfortably under 1Gi, spike up to 1.2Gi during full-page
                # screenshots.
                requests = { cpu = "50m", memory = "512Mi" }
                limits   = { memory = "1280Mi" }
              }
            }
            volume {
              name = "secrets"
              secret {
                secret_name = "broker-sync-secrets"
                items {
                  key  = "fidelity_storage_state"
                  path = "fidelity_storage_state"
                }
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data_encrypted.metadata[0].name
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
