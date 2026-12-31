variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
variable "mail_host" { type = string }

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "tandoor" {
  metadata {
    name = "tandoor"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }, local.rg.ns_labels)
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
      name      = "tandoor-secrets"
      namespace = "tandoor"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tandoor-secrets"
      }
      dataFrom = [{
        extract = {
          key = "tandoor"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.tandoor]
}

# Django's SECRET_KEY, generated into Vault secret/generated/tandoor/secret-key
# (ADR-0046). Rotating it (bump wo_version) signs every user out.
module "secret_key" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/tandoor/secret-key"
  keys       = { SECRET_KEY = { length = 128 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.tandoor.metadata[0].name
    name      = "tandoor-secret-key"
  }
}

removed {
  from = random_password.secret_key
  lifecycle {
    destroy = false
  }
}

# Media + staticfiles on NFS. Migrated off proxmox-lvm 2026-06-05 for LUN-cap
# relief — tandoor is PostgreSQL-backed with no embedded DB, so NFS is safe.
# See docs/plans/2026-06-05-block-storage-harden-nfs-design.md
module "nfs_tandoor" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "tandoor-data-nfs"
  namespace          = kubernetes_namespace.tandoor.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/tandoor"
  storage            = "5Gi"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "tandoor" {
  metadata {
    name      = "tandoor"
    namespace = kubernetes_namespace.tandoor.metadata[0].name
    labels = {
      app  = "tandoor"
      tier = local.tiers.aux
      # Scale-to-zero enrollment (ADR-0022): parked when idle, woken by the
      # first request through the ingress (design doc 2026-07-12).
      "sablier.enable" = "true"
      "sablier.group"  = "tandoor"
      # 5s settling delay after k8s readiness: covers Traefik endpoint-list
      # propagation so the first forwarded request never hits a 503 race.
      "sablier.ready-after" = "5s"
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
        app = "tandoor"
      }
    }
    template {
      metadata {
        labels = {
          app = "tandoor"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name              = "recipes"
          image             = "vabene1111/recipes:2.7.9"
          image_pull_policy = "IfNotPresent"
          env {
            # One user; 2 workers (default 3) keep 2.x well under its limit.
            name  = "GUNICORN_WORKERS"
            value = "2"
          }
          env {
            name = "SECRET_KEY"
            value_from {
              secret_key_ref {
                name = module.secret_key.secret_name
                key  = "SECRET_KEY"
              }
            }
          }
          env {
            name  = "DB_ENGINE"
            value = "django.db.backends.postgresql"
          }
          env {
            name  = "POSTGRES_HOST"
            value = var.postgresql_host
          }
          env {
            name  = "POSTGRES_PORT"
            value = 5432
          }
          env {
            name  = "POSTGRES_USER"
            value = "tandoor"
          }
          env {
            name = "POSTGRES_PASSWORD"
            value_from {
              secret_key_ref {
                name = "tandoor-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "TANDOOR_PORT"
            value = 8080
          }
          # Closed: the ingress is auth = "app", so open signup let anyone on
          # the internet create an account. New household members join through
          # an invite link from an existing space, which works with this off.
          env {
            name  = "ENABLE_SIGNUP"
            value = 0
          }
          env {
            name  = "ALLOWED_HOSTS"
            value = "tandoor.viktorbarzin.me"
          }
          env {
            name  = "POSTGRES_DB"
            value = "tandoor"
          }
          env {
            name  = "EMAIL_HOST"
            value = var.mail_host
          }
          env {
            name  = "EMAIL_HOST_USER"
            value = "info@viktorbarzin.me"
          }
          env {
            name = "EMAIL_HOST_PASSWORD"
            value_from {
              secret_key_ref {
                name     = "tandoor-secrets"
                key      = "email_password"
                optional = true
              }
            }
          }
          env {
            name  = "EMAIL_USE_TLS"
            value = "1"
          }
          env {
            name  = "DEFAULT_FROM_EMAIL"
            value = "info@viktorbarzin.me"
          }
          env {
            name  = "EMAIL_PORT"
            value = 587
          }
          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }
          # /manifest.json is a login-free Django view, so it proves gunicorn is up
          # behind the in-pod nginx (which answers 502 until then). Django only
          # accepts ALLOWED_HOSTS, hence the Host header.
          readiness_probe {
            http_get {
              path = "/manifest.json"
              port = 8080
              http_header {
                name  = "Host"
                value = "tandoor.viktorbarzin.me"
              }
            }
            initial_delay_seconds = 30
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          volume_mount {
            name       = "data"
            mount_path = "/opt/recipes/mediafiles"
          }
          volume_mount {
            name       = "data"
            mount_path = "/opt/recipes/staticfiles"
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "512Mi"
            }
            limits = {
              # 2.x (from 2026-10-11) holds about 840Mi with 3 gunicorn
              # workers, so 512Mi crash-looped and 1Gi left no room for a
              # manage.py command (OOMKilled 2026-10-16). With 2 workers
              # (GUNICORN_WORKERS above) it needs less; 1.5.x peaked at 354Mi.
              memory = "1536Mi"
            }
          }
        }

        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_tandoor.claim_name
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
      spec[0].replicas,                                                                        # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "tandoor" {
  metadata {
    name      = "tandoor"
    namespace = kubernetes_namespace.tandoor.metadata[0].name
    labels = {
      "app" = "tandoor"
    }
  }

  spec {
    selector = {
      app = "tandoor"
    }
    port {
      port        = 80
      target_port = 8080
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Scale-to-zero (ADR-0022): held-request wake, 3h idle park.
  sablier = {
    group = "tandoor"
  }
  # auth = "app": Tandoor uses Django auth (SECRET_KEY set above) and exposes
  # /api/* with token auth for its mobile clients. Authentik forward-auth was
  # 302-ing those callers; Django session/token auth gates users.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.tandoor.metadata[0].name
  name            = "tandoor"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Tandoor"
    "gethomepage.dev/description"  = "Recipe manager"
    "gethomepage.dev/icon"         = "tandoor-recipes.png"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
