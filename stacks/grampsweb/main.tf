variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "grampsweb-secrets"
      namespace = "grampsweb"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "grampsweb-secrets"
        template = {
          engineVersion = "v2"
          data = {
            GRAMPSWEB_EMAIL_HOST_PASSWORD = "{{ .mailserver_accounts | fromJson | dig \"info@viktorbarzin.me\" \"\" }}"
          }
        }
      }
      dataFrom = [{
        extract = {
          key = "grampsweb"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.grampsweb]
}

variable "redis_host" { type = string }
variable "mail_host" { type = string }


locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "grampsweb" {
  metadata {
    name = "grampsweb"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_persistent_volume_claim" "data_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "grampsweb-data-encrypted"
    namespace = kubernetes_namespace.grampsweb.metadata[0].name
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
      requests = {
        storage = "1Gi"
      }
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

# Flask's secret key, generated into Vault secret/generated/grampsweb/secret-key
# (ADR-0046). Rotating it (bump wo_version) signs every user out.
module "secret_key" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/grampsweb/secret-key"
  keys       = { GRAMPSWEB_SECRET_KEY = { length = 64 } }
  wo_version = 1
  external_secret = {
    namespace = kubernetes_namespace.grampsweb.metadata[0].name
    name      = "grampsweb-secret-key"
  }
}

removed {
  from = random_password.secret_key
  lifecycle {
    destroy = false
  }
}

# The shared Redis ACL user grampsweb: only this namespace's own key of Vault
# secret/redis/users (docs/runbooks/redis-acl.md). Celery in db 2, the rate
# limiter in db 3, as before. The secret_key_refs are not optional, so a pod
# started before ESO has written the keys waits for them.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "grampsweb-redis"
      namespace = "grampsweb"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "grampsweb-redis"
        template = {
          engineVersion = "v2"
          data = {
            GRAMPSWEB_CELERY_CONFIG__broker_url     = "redis://grampsweb:{{ .password }}@${var.redis_host}:6379/2"
            GRAMPSWEB_CELERY_CONFIG__result_backend = "redis://grampsweb:{{ .password }}@${var.redis_host}:6379/2"
            GRAMPSWEB_RATELIMIT_STORAGE_URI         = "redis://grampsweb:{{ .password }}@${var.redis_host}:6379/3"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "grampsweb"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.grampsweb]
}

locals {
  # Environment variable => the Secret that holds it under the same key.
  secret_env = {
    GRAMPSWEB_CELERY_CONFIG__broker_url     = "grampsweb-redis"
    GRAMPSWEB_CELERY_CONFIG__result_backend = "grampsweb-redis"
    GRAMPSWEB_RATELIMIT_STORAGE_URI         = "grampsweb-redis"
    GRAMPSWEB_SECRET_KEY                    = module.secret_key.secret_name
    # info@'s mail password, picked out of Vault secret/grampsweb by ESO.
    GRAMPSWEB_EMAIL_HOST_PASSWORD = kubernetes_manifest.external_secret.manifest.spec.target.name
  }
  common_env = [
    {
      name  = "GRAMPSWEB_TREE"
      value = "Gramps Web"
    },
    # The secret key, the mail password and the Celery and rate-limit Redis
    # URLs come from Secrets (secret_env below).
    {
      name  = "GRAMPSWEB_BASE_URL"
      value = "https://family.viktorbarzin.me"
    },
    {
      name  = "GRAMPSWEB_REGISTRATION_DISABLED"
      value = "True"
    },
    {
      # The image defaults to 8 gunicorn workers, which OOMs the 512Mi web
      # container on 26.5.3 (crash-looped on every wake from 2026-10-11).
      # A family tree for a handful of readers needs 2.
      name  = "GUNICORN_NUM_WORKERS"
      value = "2"
    },
    {
      name  = "GRAMPSWEB_EMAIL_HOST"
      value = var.mail_host
    },
    {
      name  = "GRAMPSWEB_EMAIL_PORT"
      value = "587"
    },
    {
      name  = "GRAMPSWEB_EMAIL_HOST_USER"
      value = "info@viktorbarzin.me"
    },
    {
      name  = "GRAMPSWEB_EMAIL_USE_SSL"
      value = "False"
    },
    {
      name  = "GRAMPSWEB_EMAIL_USE_STARTTLS"
      value = "True"
    },
    {
      name  = "GRAMPSWEB_DEFAULT_FROM_EMAIL"
      value = "info@viktorbarzin.me"
    },
  ]
}

resource "kubernetes_deployment" "grampsweb" {
  metadata {
    name      = "grampsweb"
    namespace = kubernetes_namespace.grampsweb.metadata[0].name
    labels = {
      app  = "grampsweb"
      tier = local.tiers.aux
      # Scale-to-zero enrollment (ADR-0022): parked when idle, woken by the
      # first request through the ingress (design doc 2026-07-12).
      "sablier.enable" = "true"
      "sablier.group"  = "grampsweb"
      # 5s settling delay after k8s readiness: covers Traefik endpoint-list
      # propagation so the first forwarded request never hits a 503 race.
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    # Disabled: grampsweb uses ~1.8GB actual memory with 3GB limit per replica.
    # Not actively used — disabled to reduce cluster memory pressure (2026-03-14 node2 OOM incident).
    replicas = 0
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "grampsweb"
      }
    }
    template {
      metadata {
        labels = {
          app = "grampsweb"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "redis-master.redis:6379"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "grampsweb"
          image = "ghcr.io/gramps-project/grampsweb:26.11.3"

          port {
            container_port = 5000
          }
          # Readiness: GET /ready is the Gramps Web API readiness endpoint ({"status":"ready"}), no login. Startup with migrations took ~20 s.
          readiness_probe {
            http_get {
              path = "/ready"
              port = 5000
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }

          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          dynamic "env" {
            for_each = local.secret_env
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value
                  key  = env.key
                }
              }
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/app/users"
            sub_path   = "users"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/indexdir"
            sub_path   = "indexdir"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/thumbnail_cache"
            sub_path   = "thumbnail_cache"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/cache"
            sub_path   = "cache"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/secret"
            sub_path   = "secret"
          }
          volume_mount {
            name       = "data"
            mount_path = "/root/.gramps/grampsdb"
            sub_path   = "grampsdb"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/media"
            sub_path   = "media"
          }
          volume_mount {
            name       = "data"
            mount_path = "/tmp"
            sub_path   = "tmp"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "512Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }

        container {
          name    = "grampsweb-celery"
          image   = "ghcr.io/gramps-project/grampsweb:26.11.3"
          command = ["celery", "-A", "gramps_webapi.celery", "worker", "--loglevel=INFO", "--concurrency=1"]

          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          dynamic "env" {
            for_each = local.secret_env
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value
                  key  = env.key
                }
              }
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/app/users"
            sub_path   = "users"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/indexdir"
            sub_path   = "indexdir"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/thumbnail_cache"
            sub_path   = "thumbnail_cache"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/cache"
            sub_path   = "cache"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/secret"
            sub_path   = "secret"
          }
          volume_mount {
            name       = "data"
            mount_path = "/root/.gramps/grampsdb"
            sub_path   = "grampsdb"
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/media"
            sub_path   = "media"
          }
          volume_mount {
            name       = "data"
            mount_path = "/tmp"
            sub_path   = "tmp"
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "384Mi"
            }
            limits = {
              memory = "384Mi"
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
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].replicas, # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
    ]
  }
}

resource "kubernetes_service" "grampsweb" {
  metadata {
    name      = "grampsweb"
    namespace = kubernetes_namespace.grampsweb.metadata[0].name
    labels = {
      app = "grampsweb"
    }
  }

  spec {
    selector = {
      app = "grampsweb"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 5000
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Scale-to-zero (ADR-0022): held-request wake, 3h idle park.
  sablier = {
    group = "grampsweb"
  }
  namespace       = kubernetes_namespace.grampsweb.metadata[0].name
  name            = "family"
  service_name    = "grampsweb"
  tls_secret_name = var.tls_secret_name
  max_body_size   = "500m"
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  # Internal-only: with the * wildcard CNAME live, a name without an explicit
  # record would resolve through Cloudflare and become publicly reachable.
  # The internal A record shadows the wildcard (outsiders resolve 10.0.20.203,
  # unroutable); home-lans-only enforces the same boundary at Traefik.
  dns_type          = "internal"
  extra_middlewares = ["traefik-home-lans-only@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "GrampsWeb"
    "gethomepage.dev/description"  = "Family tree"
    "gethomepage.dev/icon"         = "gramps-web.png"
    "gethomepage.dev/group"        = "Finance & Personal"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
