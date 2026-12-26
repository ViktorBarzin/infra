# claude-sessions: the long-term store of every Claude Code session on the
# devvm (ADR-0039, docs/architecture/claude-session-store.md).
#
# A dedicated single-node ClickHouse, patterned on stacks/rybbit but kept
# separate: transcripts hold prompts, code and tool output, so the data lives
# on the encrypted SAS pool, and its upgrade path stays independent of rybbit.
#
#   devvm claude-sessions-ingest.timer --HTTPS--> ingest user (INSERT only)
#   homelab claude-sessions sql/schema --HTTPS--> reader user (SELECT, limits)
#   backup CronJob ------------------native-----> default (admin)
#   stacks/netsec Vector ------------HTTP-------> netsec_writer (INSERT netsec.*)
#   homelab netsec sql --------------HTTPS------> netsec_reader (SELECT netsec.*)
#   stacks/agent-pool collector -----HTTP-------> pool_writer (INSERT claude.pool_requests)
#   Grafana (stacks/monitoring) -----HTTP-------> grafana_reader (SELECT claude.pool_requests)
#   Langfuse (stacks/langfuse) ------HTTP+native-> langfuse (database langfuse only)
#   dictionary netsec.devices_by_mac --HTTP-------> stacks/wifi /api/registry/macs.tsv
#
# The netsec database (network IDS data) and the langfuse database (the
# Session viewer, ADR-0057, spec 006) share this server and its backup:
# backup.sh saves the databases claude, langfuse and netsec, raw netsec tables
# included since 2026-12-26 (ADR-0063). Langfuse creates and migrates its own
# tables; only the empty database is made here (schema.sql).
#
# Transcript images are stored once, in claude.images; the view claude.lines
# puts them back into each line (ADR-0063, schema.sql).
#
# Schema: files/schema.sql, run once by the image's initdb on an empty volume.
# Later schema changes are applied by hand as the default user and copied into
# schema.sql in the same commit (docs/runbooks/restore-claude-sessions.md).

variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }

locals {
  namespace = "claude-sessions"
}

resource "kubernetes_namespace" "claude_sessions" {
  metadata {
    name = local.namespace
    labels = {
      tier = local.tiers.aux
      # The aux LimitRange caps a container at 4Gi; ClickHouse needs 6Gi since
      # the Session viewer shares it (ADR-0057), so this namespace carries its
      # own LimitRange below. The tier quota (limits 16Gi) still applies.
      "resource-governance/custom-limitrange" = "true"
      "restart-group"                         = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# ClickHouse's bearer token for the device registry's GET
# /api/registry/macs.tsv (stacks/wifi, logs.resolve-at-query), as the whole
# Authorization header value: env WIFI_REGISTRY_AUTH, which the named
# collection wifi_registry in files/config.xml reads. The dictionary
# netsec.devices_by_mac (files/schema.sql) uses that collection, so the token
# is in neither this public repo nor the DDL. Vault secret/wifi
# registry_token_clickhouse, seeded by hand. The DDL is applied by hand as
# default after this stack's apply restarts ClickHouse (header comment above).
resource "kubernetes_manifest" "wifi_registry_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wifi-registry"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "wifi-registry"
        template = {
          engineVersion = "v2"
          data = {
            WIFI_REGISTRY_AUTH = "Bearer {{ .registry_token_clickhouse }}"
          }
        }
      }
      data = [
        { secretKey = "registry_token_clickhouse", remoteRef = { key = "wifi", property = "registry_token_clickhouse" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.claude_sessions]
}

# The aux tier's LimitRange with a 6Gi max instead of 4Gi.
resource "kubernetes_limit_range" "claude_sessions" {
  metadata {
    name      = "claude-sessions-limits"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
  }
  spec {
    limit {
      type = "Container"
      default = {
        memory = "256Mi"
      }
      default_request = {
        cpu    = "50m"
        memory = "64Mi"
      }
      max = {
        memory = "6Gi"
      }
    }
  }
}

# Vault secret/claude-sessions: clickhouse_password (default/admin),
# ingest_password, reader_password, netsec_writer_password,
# netsec_reader_password, netsec_alerts_password, pool_writer_password,
# grafana_reader_password. The devvm playbook reads the same keys
# into /etc/claude-sessions/{ingest,reader}.env.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "claude-sessions-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "claude-sessions-secrets"
      }
      dataFrom = [{
        extract = {
          key = "claude-sessions"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.claude_sessions]
}

# The langfuse ClickHouse user's password (users.xml, LANGFUSE_PASSWORD).
# Generated, so nobody types it (ADR-0046): Vault
# secret/generated/langfuse/clickhouse, key password. stacks/langfuse reads the
# same path with its own ExternalSecret for CLICKHOUSE_PASSWORD. Bump
# wo_version to rotate: Reloader restarts ClickHouse here (reloader auto) and
# Langfuse there.
module "langfuse_clickhouse" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/langfuse/clickhouse"
  keys       = { password = { length = 48 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
    name      = "clickhouse-langfuse"
  }
}

# Encrypted, and on the SAS pool where database engines live
# (docs/agents/databases.md), not on sdc, which is shared with etcd.
resource "kubernetes_persistent_volume_claim" "data" {
  wait_until_bound = false
  metadata {
    name      = "claude-sessions-data-encrypted"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "50%"
      "resize.topolvm.io/storage_limit" = "200Gi"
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
    # The autoresizer grows requests.storage; PVCs cannot shrink, so Terraform
    # must not try to set it back.
    # After its first resize pvc-autoresizer also leaves
    # resize.topolvm.io/pre_capacity_bytes on the PVC for good; Terraform must
    # not strip it, or every resize shows as drift (DriftUnaddressed).
    ignore_changes = [
      spec[0].resources[0].requests,
      metadata[0].annotations["resize.topolvm.io/pre_capacity_bytes"],
    ]
  }
}

# Backups land here (files/backup.sh). The directory must exist on the PVE
# host first, owned by uid 101 (the clickhouse user):
#   ssh root@192.168.1.127 'mkdir -p /srv/nfs/claude-sessions-backup && chown 101:101 /srv/nfs/claude-sessions-backup && chmod 750 /srv/nfs/claude-sessions-backup'
# /srv/nfs is mirrored to sda and the Synology by nfs-mirror and offsite-sync.
module "nfs_backup" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "claude-sessions-backup-host"
  namespace          = kubernetes_namespace.claude_sessions.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/claude-sessions-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_config_map" "clickhouse" {
  metadata {
    name      = "clickhouse-config"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
  }
  data = {
    "config.xml" = file("${path.module}/files/config.xml")
    "users.xml"  = file("${path.module}/files/users.xml")
    "schema.sql" = file("${path.module}/files/schema.sql")
    "backup.sh"  = file("${path.module}/files/backup.sh")
  }
}

resource "kubernetes_deployment" "clickhouse" {
  metadata {
    name      = "clickhouse"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
    labels = {
      app  = "clickhouse"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "clickhouse"
      }
    }
    template {
      metadata {
        labels = {
          app = "clickhouse"
        }
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9363"
          "prometheus.io/path"   = "/metrics"
        }
      }
      spec {
        security_context {
          run_as_user            = 101
          run_as_group           = 101
          fs_group               = 101
          fs_group_change_policy = "OnRootMismatch"
        }
        container {
          name = "clickhouse"
          # Literal pin so Renovate tracks it (renovate.json5 "Shape A"), the
          # same tag as stacks/rybbit so one upgrade procedure covers both.
          # Parts written by 26.x cannot be read by 25.x: back up before a bump.
          image = "clickhouse/clickhouse-server:26.11.22.26"
          env {
            name = "CLICKHOUSE_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "clickhouse_password"
              }
            }
          }
          env {
            name = "CLAUDE_SESSIONS_INGEST_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "ingest_password"
              }
            }
          }
          env {
            name = "CLAUDE_SESSIONS_READER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "reader_password"
              }
            }
          }
          # netsec database (docs/architecture/network-security-monitoring.md):
          # the stacks/netsec Vector writes, Viktor reads.
          env {
            name = "NETSEC_WRITER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "netsec_writer_password"
              }
            }
          }
          env {
            name = "NETSEC_READER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "netsec_reader_password"
              }
            }
          }
          env {
            name = "NETSEC_ALERTS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "netsec_alerts_password"
              }
            }
          }
          # agent-pool usage collector (stacks/agent-pool).
          env {
            name = "POOL_WRITER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "pool_writer_password"
              }
            }
          }
          # Grafana's datasource for the Agent pool limits dashboard
          # (stacks/monitoring, claude_sessions_datasource.tf).
          env {
            name = "GRAFANA_READER_PASSWORD"
            value_from {
              secret_key_ref {
                name = "claude-sessions-secrets"
                key  = "grafana_reader_password"
              }
            }
          }
          # The Session viewer (stacks/langfuse, ADR-0057).
          env {
            name = "LANGFUSE_PASSWORD"
            value_from {
              secret_key_ref {
                name = module.langfuse_clickhouse.secret_name
                key  = "password"
              }
            }
          }
          # The device registry's bearer header for netsec.devices_by_mac
          # (named collection wifi_registry in files/config.xml). Optional:
          # without it the server still starts and only that dictionary fails
          # to load (checked on 26.11.22.26), so a missing Vault key never
          # takes the Session store down.
          env {
            name = "WIFI_REGISTRY_AUTH"
            value_from {
              secret_key_ref {
                name     = "wifi-registry"
                key      = "WIFI_REGISTRY_AUTH"
                optional = true
              }
            }
          }
          port {
            name           = "http"
            container_port = 8123
          }
          port {
            name           = "native"
            container_port = 9000
          }
          port {
            name           = "metrics"
            container_port = 9363
          }
          liveness_probe {
            http_get {
              path = "/ping"
              port = 8123
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/ping"
              port = 8123
            }
            initial_delay_seconds = 5
            period_seconds        = 15
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/clickhouse"
          }
          volume_mount {
            name       = "config"
            mount_path = "/etc/clickhouse-server/config.d/claude.xml"
            sub_path   = "config.xml"
          }
          # zz- so it merges after the entrypoint's users.d/default-user.xml,
          # which removes and remakes the default user: the default block in
          # users.xml (named_collection_control) must land on the remade user.
          volume_mount {
            name       = "config"
            mount_path = "/etc/clickhouse-server/users.d/zz-claude-users.xml"
            sub_path   = "users.xml"
          }
          volume_mount {
            name       = "config"
            mount_path = "/docker-entrypoint-initdb.d/schema.sql"
            sub_path   = "schema.sql"
          }
          volume_mount {
            name       = "backups"
            mount_path = "/backups"
          }
          # 4Gi limit and 1Gi request until 2026-12-23; raised when Langfuse
          # moved onto this server (ADR-0057). max_server_memory_usage in
          # config.xml stays below the limit.
          resources {
            requests = {
              cpu    = "250m"
              memory = "2Gi"
            }
            limits = {
              memory = "6Gi"
            }
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data.metadata[0].name
          }
        }
        volume {
          name = "config"
          config_map {
            name = kubernetes_config_map.clickhouse.metadata[0].name
          }
        }
        volume {
          name = "backups"
          persistent_volume_claim {
            claim_name = module.nfs_backup.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "clickhouse" {
  metadata {
    name      = "clickhouse"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
    labels = {
      app = "clickhouse"
    }
  }
  spec {
    selector = {
      app = "clickhouse"
    }
    port {
      name        = "http"
      port        = 8123
      target_port = 8123
    }
    port {
      name        = "native"
      port        = 9000
      target_port = 9000
    }
  }
}

# HTTPS for the devvm (ingest timer and the homelab verb). LAN/VPN only:
# dns_type "internal" publishes the internal Traefik LB address, and
# allow_local_access_only adds the IP allowlist. ClickHouse's own users and
# passwords are the authentication; there is no browser to hold an SSO cookie.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the clients are the devvm ingest timer and the homelab CLI,
  # not browsers, so there is no SSO cookie. ClickHouse users and passwords
  # authenticate, and allow_local_access_only limits it to the LAN/VPN.
  auth                    = "none"
  namespace               = kubernetes_namespace.claude_sessions.metadata[0].name
  name                    = "claude-sessions-db"
  service_name            = kubernetes_service.clickhouse.metadata[0].name
  port                    = 8123
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  dns_type                = "internal"
  external_monitor        = false
  # Ingest bursts several 8 MB inserts in a row; the default limit is sized
  # for browsers.
  skip_default_rate_limit = true
  # ClickHouse answers many query errors (bad SQL, illegal aggregation) with
  # HTTP 500 and the reason in the body. The shared error-pages middleware
  # replaced that body with a generic HTML page, so an agent writing SQL never
  # saw what was wrong.
  skip_error_pages = true
  extra_annotations = {
    "gethomepage.dev/description" = "ClickHouse store of every Claude Code session (LAN only)"
    "gethomepage.dev/icon"        = "clickhouse.png"
  }
}

# Nightly native BACKUP to NFS: a full on Sunday, then each night an
# incremental on the night before; a week's chain expires as one unit after
# 35 days (files/backup.sh). Runs as uid 101 so it can prune and hard-link the
# directories the server writes.
resource "kubernetes_cron_job_v1" "backup" {
  metadata {
    name      = "clickhouse-backup"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy = "Forbid"
    schedule           = "40 1 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit = 2
        template {
          metadata {}
          spec {
            restart_policy = "Never"
            security_context {
              run_as_user  = 101
              run_as_group = 101
            }
            container {
              name = "backup"
              # Must match the server tag: clickhouse-client of the same release.
              image   = "clickhouse/clickhouse-server:26.11.22.26"
              command = ["/bin/bash", "/scripts/backup.sh"]
              # Sunday 2026-12-27 would start a new native chain with a 26 GB
              # full. The clickhouse-backup snapshots replace this job once
              # their restore tests pass, so take incrementals until then.
              env {
                name  = "FORCE_INCREMENTAL"
                value = "1"
              }
              env {
                name  = "CH_HOST"
                value = "${kubernetes_service.clickhouse.metadata[0].name}.${local.namespace}.svc.cluster.local"
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "CLICKHOUSE_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "claude-sessions-secrets"
                    key  = "clickhouse_password"
                  }
                }
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "512Mi"
                }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "backups"
                mount_path = "/backups"
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.clickhouse.metadata[0].name
                items {
                  key  = "backup.sh"
                  path = "backup.sh"
                }
              }
            }
            volume {
              name = "backups"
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
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}

# The snapshot script lives in its own ConfigMap: clickhouse-config has
# reloader auto through the Deployment, so a change to a script there restarts
# ClickHouse and kills a running backup.
resource "kubernetes_config_map" "snapshot" {
  metadata {
    name      = "clickhouse-snapshot"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
  }
  data = {
    "snapshot.sh" = file("${path.module}/files/snapshot.sh")
  }
}

# Nightly snapshot with clickhouse-backup (files/snapshot.sh). Under test
# beside the native backup above; started only by hand with
# `kubectl create job --from=cronjob/clickhouse-snapshot`.
resource "kubernetes_cron_job_v1" "snapshot" {
  metadata {
    name      = "clickhouse-snapshot"
    namespace = kubernetes_namespace.claude_sessions.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    schedule                      = "40 1 * * *"
    suspend                       = true
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit = 2
        template {
          metadata {}
          spec {
            restart_policy = "Never"
            # The Service "clickhouse" would put CLICKHOUSE_PORT=tcp://...:8123
            # into the environment, which clickhouse-backup reads as its port.
            enable_service_links = false
            # clickhouse-backup must see the server's own files: same node,
            # same volume. The volume is ReadWriteOnce, which allows a second
            # pod on the node that has it.
            affinity {
              pod_affinity {
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      app = "clickhouse"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                }
              }
            }
            security_context {
              run_as_user  = 101
              run_as_group = 101
            }
            container {
              name = "snapshot"
              # The -full image has rsync, GNU tar, perl, wget and
              # clickhouse-client beside clickhouse-backup.
              image   = "docker.io/altinity/clickhouse-backup-full:2.8.5@sha256:caa31c6767e68538335f4d644a3bd65829ca186bb8be94c352cfa798b17eddc8"
              command = ["/bin/bash", "/scripts/snapshot.sh"]
              env {
                name  = "CLICKHOUSE_HOST"
                value = "${kubernetes_service.clickhouse.metadata[0].name}.${local.namespace}.svc.cluster.local"
              }
              env {
                name  = "CLICKHOUSE_PORT"
                value = "9000"
              }
              env {
                name  = "CLICKHOUSE_USERNAME"
                value = "default"
              }
              # The server's "backups" disk is the NFS share itself, for the
              # native BACKUP; clickhouse-backup would make a backup/ folder
              # there.
              env {
                name  = "CLICKHOUSE_SKIP_DISKS"
                value = "backups"
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "CLICKHOUSE_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "claude-sessions-secrets"
                    key  = "clickhouse_password"
                  }
                }
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "1Gi"
                }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
              }
              volume_mount {
                name       = "data"
                mount_path = "/var/lib/clickhouse"
              }
              volume_mount {
                name       = "backups"
                mount_path = "/backups"
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.snapshot.metadata[0].name
              }
            }
            volume {
              name = "data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.data.metadata[0].name
              }
            }
            volume {
              name = "backups"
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
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}
