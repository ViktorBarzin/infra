variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }

resource "kubernetes_namespace" "speedtest" {
  metadata {
    name = "speedtest"
    labels = {
      tier            = local.tiers.aux
      "restart-group" = "4-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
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
      name      = "speedtest-secrets"
      namespace = "speedtest"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "speedtest-secrets"
      }
      data = [{
        secretKey = "db_password"
        remoteRef = {
          key      = "static-creds/mysql-speedtest"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.speedtest]
}

# Postgres password (Vault static role pg-speedtest, rotated Tuesdays 10:16).
# docs/plans/2026-12-26-mysql-to-postgres-plan.md
resource "kubernetes_manifest" "pg_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "speedtest-pg-db"
      namespace = kubernetes_namespace.speedtest.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target = {
        name = "speedtest-pg-db"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data     = { password = "{{ .password }}" }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "static-creds/pg-speedtest", property = "password" } }]
    }
  }
}

resource "random_id" "secret_key" {
  byte_length = 32 # 32 bytes × 2 hex chars = 64 hex characters
}

# Config on NFS. Migrated off proxmox-lvm 2026-06-05 for LUN-cap relief —
# speedtest-tracker is MySQL-backed (config dir = logs + Laravel config, no
# embedded DB), NFS-safe. See docs/plans/2026-06-05-block-storage-harden-nfs-design.md
module "nfs_speedtest" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "speedtest-config-nfs"
  namespace          = kubernetes_namespace.speedtest.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/speedtest"
  storage            = "5Gi"
  storage_class_name = "nfs-pve"
}

# PHP2Shell (CVE-2026-109618, CVE-2026-109619) interim mitigation, 2026-10-21.
# Turns off the exploit paths the PHP advisory confirmed (fatal_error_backtraces
# exists on PHP 8.5 only). It is not the fix: that is an image on PHP 8.5.12 /
# 8.4.27 / 8.3.36 / 8.2.35 or later, and this ConfigMap can go once the pinned
# image ships one.
resource "kubernetes_config_map" "php2shell_mitigation" {
  metadata {
    name      = "php2shell-mitigation"
    namespace = kubernetes_namespace.speedtest.metadata[0].name
  }
  data = {
    "zz-php2shell.ini" = <<-EOT
      session.upload_progress.enabled = 0
      fatal_error_backtraces = 0
    EOT
  }
}

resource "kubernetes_deployment" "speedtest" {
  metadata {
    name      = "speedtest"
    namespace = kubernetes_namespace.speedtest.metadata[0].name
    labels = {
      app  = "speedtest"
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
        app = "speedtest"
      }
    }
    template {
      metadata {
        labels = {
          app = "speedtest"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "pg-cluster-rw.dbaas:5432"
        }
      }
      spec {
        container {
          image = "lscr.io/linuxserver/speedtest-tracker:1.15.3"
          volume_mount {
            name       = "php2shell-mitigation"
            mount_path = "/etc/php85/conf.d/zz-php2shell.ini"
            sub_path   = "zz-php2shell.ini"
            read_only  = true
          }
          name = "speedtest"
          port {
            container_port = 80
          }
          env {
            name  = "PUID"
            value = 1000
          }
          env {
            name  = "PGID"
            value = 1000
          }
          env {
            name  = "APP_KEY"
            value = "base64:${random_id.secret_key.b64_std}"
          }
          env {
            name  = "SPEEDTEST_SCHEDULE"
            value = "0 * * * *"
          }
          #   env {
          #     name = "SPEEDTEST_SERVERS"
          #     # Sofia speedtest servers - https://c.speedtest.net/speedtest-servers-static.php
          #     value = "7617,17787,11348,37980,54640,27843,57118,10754,20191,29617"
          #   }
          env {
            name  = "APP_URL"
            value = "https://speedtest.viktorbarzin.me"
          }
          # DB settings. On the shared Postgres since 2026-12-26 (MySQL until
          # then; docs/plans/2026-12-26-mysql-to-postgres-plan.md).
          env {
            name  = "DB_CONNECTION"
            value = "pgsql"
          }
          env {
            name  = "DB_HOST"
            value = var.postgresql_host
          }
          env {
            name  = "DB_DATABASE"
            value = "speedtest"
          }
          env {
            name  = "DB_USERNAME"
            value = "speedtest"
          }
          env {
            name = "DB_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_manifest.pg_db.manifest.spec.target.name
                key  = "password"
              }
            }
          }
          env {
            name  = "DB_PORT"
            value = "5432"
          }
          env {
            name  = "APP_TIMEZONE"
            value = "Europe/Sofia"
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "128Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
          volume_mount {
            name       = "config"
            mount_path = "/config"
          }
        }
        volume {
          name = "php2shell-mitigation"
          config_map {
            name = kubernetes_config_map.php2shell_mitigation.metadata[0].name
          }
        }
        volume {
          name = "config"
          persistent_volume_claim {
            claim_name = module.nfs_speedtest.claim_name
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

resource "kubernetes_service" "speedtest" {
  metadata {
    name      = "speedtest"
    namespace = kubernetes_namespace.speedtest.metadata[0].name
    labels = {
      "app" = "speedtest"
    }
    annotations = {
      "prometheus.io/scrape" = "false"
    }
  }

  spec {
    selector = {
      app = "speedtest"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 80
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.speedtest.metadata[0].name
  name            = "speedtest"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Speedtest"
    "gethomepage.dev/description"  = "Internet speed tracker"
    "gethomepage.dev/icon"         = "speedtest-tracker.png"
    "gethomepage.dev/group"        = "Infrastructure"
    "gethomepage.dev/widget.type"  = "speedtest"
    "gethomepage.dev/widget.url"   = "http://speedtest.speedtest.svc.cluster.local"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
