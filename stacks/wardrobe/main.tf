# Wardrobe: a digital wardrobe for the household (specs/013-wardrobe,
# docs/architecture/wardrobe.md). The unmodified Wardrowbe images: photos of
# clothes are tagged by AI, and outfits are suggested from what each member
# owns, the weather and the occasion. Web app and the Wardrowbe iPhone app.
#
# Two pods. wardrobe-backend holds the API and both arq workers, behind an
# init container that runs the Alembic migrations, so on every rollout the new
# code lands before the migration and no old code reads a migrated schema
# (research R2). wardrobe-frontend is the Next.js app with NextAuth.
#
# Data: Postgres database wardrobe, Redis db 6 (arq queues and caches), NFS
# /srv/nfs/wardrobe for the photos. AI: claude-agent-restricted, the in-cluster
# pod with no Vault token or RBAC, because a photo is untrusted input (R9).
# Sign-in: the Authentik applications in authentik.tf.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "postgresql_host" { type = string }
variable "redis_host" { type = string }
variable "nfs_server" { type = string }

locals {
  namespace = "wardrobe"
  host      = "wardrobe.viktorbarzin.me"

  # Renovate bumps both; a package rule in renovate.json5 keeps them in one
  # commit, so the frontend and backend stay on the same release.
  backend_image  = "ghcr.io/anyesh/wardrowbe:1.16.0-backend@sha256:8ff89cd9a30f3a027341adb1b14eb375d59b28c4abc5ea7b0c7b82316500e53b"
  frontend_image = "ghcr.io/anyesh/wardrowbe:1.16.0-frontend@sha256:c6e6526ce3f20f53b89d6310ebfa1b4bd5a2b26ca8b0e2aff1b0381f7a732869"

  oidc_issuer_url       = "https://authentik.viktorbarzin.me/application/o/wardrobe/"
  oidc_client_id        = "wardrobe"
  oidc_mobile_client_id = "wardrobe-mobile"

  backend_labels  = { app = "wardrobe-backend" }
  frontend_labels = { app = "wardrobe-frontend" }

  # Every process from the backend image loads the same settings
  # (app/config.py), so the API, both workers and the migration share them.
  backend_env = {
    APP_URL      = "https://${local.host}"
    STORAGE_PATH = "/data/uploads"
    LOG_LEVEL    = "INFO"
    # Cloudflare, then Traefik, append to X-Forwarded-For (R5; quickstart
    # step 9 checks the client IP in the access log).
    TRUSTED_PROXY_COUNT = "2"

    # OIDC only; FORWARD_AUTH_SECRET stays unset (contracts/oidc-clients.md).
    OIDC_ISSUER_URL       = local.oidc_issuer_url
    OIDC_CLIENT_ID        = local.oidc_client_id
    OIDC_MOBILE_CLIENT_ID = local.oidc_mobile_client_id

    # One AI provider: claude-agent-restricted (contracts/ai-endpoint.md).
    AI_BASE_URL            = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080/v1"
    AI_VISION_MODEL        = "sonnet"
    AI_TEXT_MODEL          = "sonnet"
    AI_TIMEOUT             = "180"
    AI_MAX_RETRIES         = "3"
    AI_TAGGING_CONCURRENCY = "2"
    AI_INTERNAL_ENABLED    = "true"
    # NTFY_* and SMTP_* stay unset: suggestions are in-app only (R10).
  }

  backend_secret_env = {
    DATABASE_URL       = { secret = "wardrobe-db", key = "DATABASE_URL" }
    REDIS_URL          = { secret = "wardrobe-redis", key = "REDIS_URL" }
    AI_API_KEY         = { secret = "wardrobe-ai", key = "AI_API_KEY" }
    SECRET_KEY         = { secret = module.app_secret.secret_name, key = "secret_key" }
    OIDC_CLIENT_SECRET = { secret = module.oidc_client_secret.secret_name, key = "client_secret" }
  }

  frontend_env = {
    NEXTAUTH_URL         = "https://${local.host}"
    BACKEND_URL          = "http://wardrobe-backend.${local.namespace}.svc.cluster.local:8000"
    OIDC_ISSUER_URL      = local.oidc_issuer_url
    OIDC_CLIENT_ID       = local.oidc_client_id
    OIDC_END_SESSION_URL = "${local.oidc_issuer_url}end-session/"
  }

  frontend_secret_env = {
    NEXTAUTH_SECRET    = { secret = module.app_secret.secret_name, key = "nextauth_secret" }
    OIDC_CLIENT_SECRET = { secret = module.oidc_client_secret.secret_name, key = "client_secret" }
  }

  # The API and the two arq workers: one image, one pod, one upload volume.
  # Memory limits are upstream's (k8s/*.yaml); requests sit below them, as
  # tier 4-aux is Burstable. rembg holds the u2net model in the image worker.
  backend_containers = {
    api = {
      args    = ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
      http    = true
      cpu     = "50m"
      request = "256Mi"
      limit   = "512Mi"
    }
    worker = {
      args    = ["arq", "app.workers.worker.WorkerSettings"]
      http    = false
      cpu     = "25m"
      request = "256Mi"
      limit   = "1Gi"
    }
    image-worker = {
      args    = ["arq", "app.workers.image_worker.ImageWorkerSettings"]
      http    = false
      cpu     = "25m"
      request = "512Mi"
      limit   = "1Gi"
    }
  }
}

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "wardrobe" {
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

# SECRET_KEY signs Wardrowbe's own JWTs; the backend refuses to start with the
# default once OIDC is set. NEXTAUTH_SECRET signs the frontend's session.
# Generated into Vault secret/generated/wardrobe/app (ADR-0046); bump
# wo_version to rotate both, which signs every member out.
module "app_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/wardrobe/app"
  keys       = { secret_key = { length = 64 }, nextauth_secret = { length = 64 } }
  wo_version = 1
  external_secret = {
    namespace   = kubernetes_namespace.wardrobe.metadata[0].name
    name        = "wardrobe-app"
    annotations = { "reloader.stakater.com/match" = "true" }
  }
}

# Database credentials from the Vault static role pg-wardrobe (stacks/vault
# app_db_roles.tf), rotated in its Tuesday 10:43 slot. The db-rotation-watcher
# force-syncs this ExternalSecret and Reloader restarts the backend pod.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wardrobe-db"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "wardrobe-db"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DATABASE_URL = "postgresql+asyncpg://wardrobe:{{ .password }}@${var.postgresql_host}:5432/wardrobe"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-wardrobe"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.wardrobe]
}

# Redis ACL user wardrobe (stacks/redis acl_users.json), db 6 of its own for
# arq's generic queue keys (R7).
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wardrobe-redis"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "wardrobe-redis"
        template = {
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            REDIS_URL = "redis://wardrobe:{{ .password }}@${var.redis_host}:6379/6"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "wardrobe"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.wardrobe]
}

# The bearer token claude-agent-restricted checks (restricted.tf). Shared by
# every caller of that pod; Wardrowbe sends it to every AI endpoint a user
# adds in Settings, a gap research R9 records.
resource "kubernetes_manifest" "ai_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "wardrobe-ai"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "wardrobe-ai"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [{
        secretKey = "AI_API_KEY"
        remoteRef = {
          key      = "claude-agent-service"
          property = "api_bearer_token"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.wardrobe]
}

# Originals, cut-outs and thumbnails. /srv/nfs/wardrobe is created owned by
# uid 1000 before the first apply (docs/runbooks/nfs-prerequisites.md); /srv/nfs
# is mirrored nightly and synced to the Synology.
module "nfs_uploads" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "wardrobe-uploads"
  namespace          = kubernetes_namespace.wardrobe.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/wardrobe"
  storage_class_name = "nfs-pve"
  storage            = "20Gi"
}

resource "kubernetes_deployment" "backend" {
  metadata {
    name      = "wardrobe-backend"
    namespace = kubernetes_namespace.wardrobe.metadata[0].name
    labels = merge(local.backend_labels, {
      tier = local.tiers.aux
    })
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      # The migration in the init container must run after every old pod is
      # gone, so no old worker reads a migrated schema (R2).
      type = "Recreate"
    }
    selector {
      match_labels = local.backend_labels
    }
    template {
      metadata {
        labels = local.backend_labels
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432,redis-master.redis:6379"
        }
      }
      spec {
        priority_class_name             = local.rg.class
        automount_service_account_token = false
        # The image's appuser; the entrypoint execs directly when started
        # non-root, so it never chowns the NFS share. No fs_group: the share
        # is already 1000:1000, and with the CSI driver's fsGroupPolicy File
        # the kubelet would chown every photo on each start.
        security_context {
          run_as_user     = 1000
          run_as_group    = 1000
          run_as_non_root = true
        }

        init_container {
          name  = "migrate"
          image = local.backend_image
          args  = ["alembic", "upgrade", "head"]
          dynamic "env" {
            for_each = local.backend_env
            content {
              name  = env.key
              value = env.value
            }
          }
          dynamic "env" {
            for_each = local.backend_secret_env
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value.secret
                  key  = env.value.key
                }
              }
            }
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
        }

        dynamic "container" {
          for_each = local.backend_containers
          content {
            name  = container.key
            image = local.backend_image
            args  = container.value.args

            dynamic "port" {
              for_each = container.value.http ? [1] : []
              content {
                name           = "http"
                container_port = 8000
              }
            }
            dynamic "env" {
              for_each = local.backend_env
              content {
                name  = env.key
                value = env.value
              }
            }
            dynamic "env" {
              for_each = local.backend_secret_env
              content {
                name = env.key
                value_from {
                  secret_key_ref {
                    name = env.value.secret
                    key  = env.value.key
                  }
                }
              }
            }
            volume_mount {
              name       = "uploads"
              mount_path = "/data/uploads"
            }
            # /api/v1/health/ready runs SELECT 1. /api/v1/health/ai is not a
            # probe: claude-agent-service serves no GET /v1/models (R2).
            dynamic "liveness_probe" {
              for_each = container.value.http ? [1] : []
              content {
                http_get {
                  path = "/api/v1/health"
                  port = 8000
                }
                initial_delay_seconds = 30
                period_seconds        = 30
                timeout_seconds       = 10
              }
            }
            dynamic "readiness_probe" {
              for_each = container.value.http ? [1] : []
              content {
                http_get {
                  path = "/api/v1/health/ready"
                  port = 8000
                }
                initial_delay_seconds = 10
                period_seconds        = 10
                timeout_seconds       = 5
              }
            }
            resources {
              requests = {
                cpu    = container.value.cpu
                memory = container.value.request
              }
              limits = {
                memory = container.value.limit
              }
            }
          }
        }

        volume {
          name = "uploads"
          persistent_volume_claim {
            claim_name = module.nfs_uploads.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [
    module.app_secret,
    module.oidc_client_secret,
    kubernetes_manifest.db_external_secret,
    kubernetes_manifest.redis_external_secret,
    kubernetes_manifest.ai_external_secret,
  ]
}

resource "kubernetes_service" "backend" {
  metadata {
    name      = "wardrobe-backend"
    namespace = kubernetes_namespace.wardrobe.metadata[0].name
    labels    = local.backend_labels
  }
  spec {
    selector = local.backend_labels
    port {
      name        = "http"
      port        = 8000
      target_port = 8000
    }
  }
}

resource "kubernetes_deployment" "frontend" {
  metadata {
    name      = "wardrobe-frontend"
    namespace = kubernetes_namespace.wardrobe.metadata[0].name
    labels = merge(local.frontend_labels, {
      tier = local.tiers.aux
    })
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = local.frontend_labels
    }
    template {
      metadata {
        labels = local.frontend_labels
      }
      spec {
        priority_class_name             = local.rg.class
        automount_service_account_token = false
        # The image's nextjs user.
        security_context {
          run_as_user     = 1001
          run_as_group    = 1001
          run_as_non_root = true
        }
        container {
          name  = "frontend"
          image = local.frontend_image
          port {
            name           = "http"
            container_port = 3000
          }
          dynamic "env" {
            for_each = local.frontend_env
            content {
              name  = env.key
              value = env.value
            }
          }
          dynamic "env" {
            for_each = local.frontend_secret_env
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value.secret
                  key  = env.value.key
                }
              }
            }
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            timeout_seconds       = 10
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 5
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [
    module.app_secret,
    module.oidc_client_secret,
  ]
}

resource "kubernetes_service" "frontend" {
  metadata {
    name      = "wardrobe-frontend"
    namespace = kubernetes_namespace.wardrobe.metadata[0].name
    labels    = local.frontend_labels
  }
  spec {
    selector = local.frontend_labels
    port {
      name        = "http"
      port        = 3000
      target_port = 3000
    }
  }
}

# A wardrobe grid fetches one thumbnail per item from /api/v1/ at once, and
# the Next.js first load fetches its chunks the same way; the default 10/50
# per-client limiter would answer 429 past the 50th, as it did for Bambuddy
# and GlitchTip.
resource "kubernetes_manifest" "rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "wardrobe-rate-limit"
      namespace = kubernetes_namespace.wardrobe.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 50
        burst   = 300
        sourceCriterion = {
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }
}

# Upstream's nginx sends /api/auth/ (NextAuth) to the frontend and the rest of
# /api/ to the backend (R5). The frontend takes "/", Turnstile included; the
# API ingress below takes /api/v1/, so the iPhone app and the mobile callback
# never meet Turnstile.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": Wardrowbe's NextAuth sign-in through the Authentik application in authentik.tf gates the web app; Authentik admits only Home Server Admins and Home Users.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.wardrobe.metadata[0].name
  name            = "wardrobe"
  service_name    = kubernetes_service.frontend.metadata[0].name
  port            = 3000
  tls_secret_name = var.tls_secret_name
  # real-ip first so X-Client-Prefix is set for the per-client limiter.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-real-ip@kubernetescrd",
    "wardrobe-wardrobe-rate-limit@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/name"         = "Wardrobe"
    "gethomepage.dev/description"  = "Clothes catalogue and outfit suggestions"
    "gethomepage.dev/icon"         = "mdi-hanger"
    "gethomepage.dev/group"        = "Home"
    "gethomepage.dev/pod-selector" = ""
  }
}

module "ingress_api" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "app": every /api/v1/ route but health, auth config and the mobile callback needs a Wardrowbe JWT, which the backend issues only for an Authentik id token. Forward-auth would break the iPhone app, which sends a bearer token and no Authentik cookie.
  auth            = "app"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.wardrobe.metadata[0].name
  name            = "wardrobe-api"
  host            = "wardrobe"
  service_name    = kubernetes_service.backend.metadata[0].name
  port            = 8000
  ingress_path    = ["/api/v1/"]
  tls_secret_name = var.tls_secret_name
  # real-ip first so X-Client-Prefix is set for the per-client limiter.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-real-ip@kubernetescrd",
    "wardrobe-wardrobe-rate-limit@kubernetescrd",
  ]
  # The "/" ingress above already carries the host's Uptime Kuma monitor.
  external_monitor = false
  homepage_enabled = false
}
