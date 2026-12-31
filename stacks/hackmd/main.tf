variable "tls_secret_name" {
  type = string
}
variable "nfs_server" { type = string }

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "hackmd" {
  metadata {
    name = "hackmd"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.edge
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Image uploads on NFS. Migrated off proxmox-lvm-encrypted 2026-06-05 for
# LUN-cap relief — the codimd DB was external; this PVC holds only pasted image
# uploads (low-sensitivity), so dropping LUKS-at-rest for NFS is accepted.
# No embedded DB. See docs/plans/2026-06-05-block-storage-harden-nfs-design.md
module "nfs_hackmd" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "hackmd-uploads-nfs"
  namespace          = kubernetes_namespace.hackmd.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/hackmd"
  storage            = "5Gi"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "hackmd" {
  metadata {
    name      = "hackmd"
    namespace = kubernetes_namespace.hackmd.metadata[0].name
    labels = {
      app                             = "hackmd"
      "kubernetes.io/cluster-service" = "true"
      tier                            = local.tiers.edge
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    # PARKED (2026-07-12, Viktor) — unused; WebSocket-core so it can't
    # wake-on-request (ADR-0022 ineligible). Its MySQL database `codimd` was
    # dropped on 2026-12-26 with the other unused MySQL schemas; the final dump
    # is /srv/nfs/mysql-backup/archive/codimd_final_2026-12-26.sql.gz on the
    # PVE host. Revive: restore that into a Postgres database (CodiMD supports
    # it), add a Vault static role and an ExternalSecret `hackmd-secrets` with
    # CMD_DB_URL, then set replicas to 1.
    replicas = 0
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "hackmd"
      }
    }
    template {
      metadata {
        labels = {
          app                             = "hackmd"
          "kubernetes.io/cluster-service" = "true"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # container {
        #   image             = "postgres:11.6-alpine"
        #   name              = "postgres"
        #   image_pull_policy = "IfNotPresent"
        #   env {
        #     name  = "POSTGRES_USER"
        #     value = "codimd"
        #   }
        #   env {
        #     name  = "POSTGRES_PASSWORD"
        #     value = var.hackmd_db_password
        #   }
        #   env {
        #     name  = "POSTGRES_DB"
        #     value = "codimd"
        #   }
        #   resources {
        #     limits = {
        #       cpu    = "1"
        #       memory = "1Gi"
        #     }
        #     requests = {
        #       cpu    = "1"
        #       memory = "1Gi"
        #     }
        #   }
        #   port {
        #     container_port = 80
        #   }
        # volume_mount {
        #   name       = "data"
        #   mount_path = "/var/lib/postgresql/data"
        #   sub_path   = "postgres"
        # }
        # }

        container {
          name  = "codimd"
          image = "hackmdio/hackmd:2.6.1"
          env {
            name = "CMD_DB_URL"
            value_from {
              secret_key_ref {
                name = "hackmd-secrets"
                key  = "CMD_DB_URL"
              }
            }
          }
          env {
            name  = "CMD_USECDN"
            value = "false"
          }
          volume_mount {
            name       = "data"
            mount_path = "/home/hackmd/app/public/uploads"
            sub_path   = "hackmd"
          }
          port {
            name           = "http"
            container_port = 3000
            protocol       = "TCP"
          }
          # /status is CodiMD's status JSON, mounted before the session and auth middleware (app.js), so it needs no login.
          readiness_probe {
            http_get {
              path = "/status"
              port = 3000
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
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
        security_context {
          fs_group = "1500"
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_hackmd.claim_name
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

resource "kubernetes_service" "hackmd" {
  metadata {
    name      = "hackmd"
    namespace = kubernetes_namespace.hackmd.metadata[0].name
    labels = {
      "app" = "hackmd"
    }
  }

  spec {
    selector = {
      app = "hackmd"
    }
    port {
      port        = "80"
      target_port = "3000"
    }
  }
}
module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  auth            = "required"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.hackmd.metadata[0].name
  name            = "hackmd"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "HackMD"
    "gethomepage.dev/description"  = "Collaborative markdown"
    "gethomepage.dev/icon"         = "hedgedoc.png"
    "gethomepage.dev/group"        = "Development & CI"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
