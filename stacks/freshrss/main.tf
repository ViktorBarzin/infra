variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
resource "kubernetes_namespace" "immich" {
  metadata {
    name = "freshrss"
    labels = {
      tier            = local.tiers.aux
      "restart-group" = "3-nice-to-have"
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
      name      = "freshrss-secrets"
      namespace = "freshrss"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "freshrss-secrets"
      }
      dataFrom = [{
        extract = {
          key = "freshrss"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.immich]
}

# Postgres password (Vault static role pg-freshrss, rotated Tuesdays 10:11).
# docs/plans/2026-12-26-mysql-to-postgres-plan.md
resource "kubernetes_manifest" "pg_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "freshrss-pg-db"
      namespace = kubernetes_namespace.immich.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef  = { name = "vault-database", kind = "ClusterSecretStore" }
      target = {
        name = "freshrss-pg-db"
        template = {
          metadata = { annotations = { "reloader.stakater.com/match" = "true" } }
          data     = { password = "{{ .password }}" }
        }
      }
      data = [{ secretKey = "password", remoteRef = { key = "static-creds/pg-freshrss", property = "password" } }]
    }
  }
}

# FreshRSS data dir: config.php files, favicons, cache, tokens and logs. The
# feeds and articles live in the shared MySQL, so nothing here is an embedded
# DB and NFS is safe. Moved off the block PVC freshrss-data-proxmox on
# 2026-11-09 to free a proxmox-csi slot
# (docs/research/2026-11-09-block-volume-db-consolidation.md).
module "nfs_data" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "freshrss-data-host"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/freshrss/data-2026-11"
  storage            = "5Gi"
  storage_class_name = "nfs-pve"
}

# Migrated proxmox-lvm -> NFS (2026-06-04) to free a per-node SCSI-LUN slot
# (node6 LUN-cap relief, beads code-dfjn). FreshRSS extensions are static
# plugin files (no embedded DB; the app DB is external MySQL), so NFS is safe.
module "nfs_extensions" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "freshrss-extensions"
  namespace          = kubernetes_namespace.immich.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/freshrss/extensions"
  storage            = "1Gi"
  storage_class_name = "nfs-pve"
}


resource "kubernetes_deployment" "freshrss" {
  metadata {
    name      = "freshrss"
    namespace = "freshrss"
    labels = {
      app                             = "freshrss"
      "kubernetes.io/cluster-service" = "true"
      tier                            = local.tiers.aux
    }
    annotations = {
      # Restart on a Tuesday password rotation of freshrss-pg-db, so the init
      # container writes the new password into config.php.
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "freshrss"
      }
    }
    template {
      metadata {
        labels = {
          app                             = "freshrss"
          "kubernetes.io/cluster-service" = "true"
        }
      }
      spec {
        # FreshRSS reads its database login from data/config.php on the NFS
        # volume, not from env. This writes the Postgres settings and the
        # current Vault password there at every start. On Postgres since
        # 2026-12-26 (MySQL until then; docs/plans/2026-12-26-mysql-to-postgres-plan.md).
        # uid 33 keeps config.php owned by www-data, which FreshRSS rewrites.
        init_container {
          name    = "db-config"
          image   = "freshrss/freshrss:1.31.0"
          command = ["sh", "-c", "php /var/www/FreshRSS/cli/reconfigure.php --db-type pgsql --db-host \"$DB_HOST\" --db-user freshrss --db-password \"$DB_PASSWORD\" --db-base freshrss --db-prefix ''"]
          env {
            name  = "DB_HOST"
            value = var.postgresql_host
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
          security_context {
            run_as_user  = 33
            run_as_group = 33
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/www/FreshRSS/data"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }
        }

        container {
          # 1.30.3 ships PHP 8.4.27, the PHP2Shell fix (CVE-2026-109618/109619).
          name  = "freshrss"
          image = "freshrss/freshrss:1.31.0"
          env {
            name  = "CRON_MIN"
            value = "0,30"
          }
          env {
            name  = "BASE_URL"
            value = "https://rss.viktorbarzin.me"
          }
          env {
            name  = "PUBLISHED_PORT"
            value = 80
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/www/FreshRSS/data"
          }
          volume_mount {
            name       = "extensions"
            mount_path = "/var/www/FreshRSS/extensions"
          }
          port {
            name           = "http"
            container_port = 80
            protocol       = "TCP"
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "256Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data.claim_name
          }
        }
        volume {
          name = "extensions"
          persistent_volume_claim {
            claim_name = module.nfs_extensions.claim_name
          }
        }
      }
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
}

resource "kubernetes_service" "freshrss" {
  metadata {
    name      = "freshrss"
    namespace = "freshrss"
    labels = {
      "app" = "freshrss"
    }
  }

  spec {
    selector = {
      app = "freshrss"
    }
    port {
      port        = "80"
      target_port = "80"
    }
  }
}
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": FreshRSS has built-in user login and exposes Fever +
  # GReader APIs (/api/fever.php, /api/greader.php) used by mobile RSS
  # readers like Reeder/FeedMe. Authentik forward-auth was 302-ing those.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = "freshrss"
  name            = "rss"
  service_name    = "freshrss"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"         = "true"
    "gethomepage.dev/name"            = "FreshRSS"
    "gethomepage.dev/description"     = "RSS feed reader"
    "gethomepage.dev/icon"            = "freshrss.png"
    "gethomepage.dev/group"           = "Productivity"
    "gethomepage.dev/pod-selector"    = ""
    "gethomepage.dev/widget.type"     = "freshrss"
    "gethomepage.dev/widget.url"      = "http://freshrss.freshrss.svc.cluster.local"
    "gethomepage.dev/widget.username" = "{{HOMEPAGE_VAR_FRESHRSS_USERNAME}}"
    "gethomepage.dev/widget.password" = "{{HOMEPAGE_VAR_FRESHRSS_PASSWORD}}"
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
