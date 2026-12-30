variable "image_tag" {
  type        = string
  default     = "latest"
  description = "offline-reader app image tag. Running tag set by the Woodpecker deploy (kubectl set image); ignore_changes'd below."
}
variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string } # 192.168.1.127 from config.tfvars

locals {
  namespace = "offline-reader"
  app_image = "ghcr.io/viktorbarzin/offline-reader:${var.image_tag}"
  # Capture Jobs (created at runtime by the app) run this image. CI keeps :latest fresh.
  capture_image = "ghcr.io/viktorbarzin/offline-reader-capture:latest"
  labels        = { app = "offline-reader" }
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "offline_reader" {
  metadata {
    name = local.namespace
    labels = merge({
      tier              = local.tiers.aux
      "istio-injection" = "disabled"
    }, local.rg.ns_labels)
  }
  lifecycle {
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# --- NFS RWX PVC (HDD): captured Pages + manifests + SQLite. Also mounted by capture Jobs. ---
module "nfs_pages" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "offline-reader-pages"
  namespace          = kubernetes_namespace.offline_reader.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/offline-reader"
  storage            = "50Gi"
  storage_class_name = "nfs-pve"
}

# --- Job RBAC (ADR-0002): the app creates one single-file-cli capture Job per Capture. ---
resource "kubernetes_service_account" "app" {
  metadata {
    name      = "offline-reader"
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
  }
}
resource "kubernetes_role" "app" {
  metadata {
    name      = "offline-reader-jobs"
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
  }
  rule {
    api_groups = ["batch"]
    resources  = ["jobs"]
    verbs      = ["create", "get", "list", "watch", "delete"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods", "pods/log"]
    verbs      = ["get", "list", "watch"]
  }
}
resource "kubernetes_role_binding" "app" {
  metadata {
    name      = "offline-reader-jobs"
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.app.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.app.metadata[0].name
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
  }
}

resource "kubernetes_deployment" "offline_reader" {
  metadata {
    name        = "offline-reader"
    namespace   = kubernetes_namespace.offline_reader.metadata[0].name
    labels      = merge(local.labels, { tier = local.tiers.aux })
    annotations = { "reloader.stakater.com/search" = "true" }
  }
  spec {
    replicas = 1
    strategy { type = "Recreate" } # SQLite single-writer on the RWX PVC
    selector { match_labels = local.labels }
    template {
      metadata {
        labels = local.labels
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/path"   = "/metrics"
          "prometheus.io/port"   = "8000"
        }
      }
      spec {
        priority_class_name  = local.rg.class
        service_account_name = kubernetes_service_account.app.metadata[0].name
        image_pull_secrets { name = "registry-credentials" }
        container {
          name  = "offline-reader"
          image = local.app_image
          port { container_port = 8000 }

          env {
            name  = "DATA_DIR"
            value = "/data"
          }
          env {
            name  = "CAPTURE_MODE"
            value = "k8s"
          }
          env {
            name  = "SINGLEFILE_IMAGE"
            value = local.capture_image
          }
          env {
            name  = "NFS_PVC_CLAIM"
            value = module.nfs_pages.claim_name
          }
          env {
            name = "POD_NAMESPACE"
            value_from {
              field_ref { field_path = "metadata.namespace" }
            }
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). Without
          # TELEMETRY_WRITE_KEY the app sends nothing; optional so the pod
          # starts before the Secret exists.
          env {
            name  = "TELEMETRY_HOST"
            value = "http://event-pipeline.rybbit.svc.cluster.local"
          }
          env {
            name  = "TELEMETRY_ENVIRONMENT"
            value = "production"
          }
          env {
            name = "TELEMETRY_WRITE_KEY"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "write_key"
                optional = true
              }
            }
          }
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "sentry_dsn"
                optional = true
              }
            }
          }
          env {
            # Public: the PWA's own DSN, handed out by GET /api/me.
            name = "SENTRY_BROWSER_DSN"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "browser_dsn"
                optional = true
              }
            }
          }
          # Share-ingest token (INGEST_TOKEN) from Vault via the ExternalSecret below,
          # so the token-gated /api/ingest endpoint (iOS Shortcut) can authenticate.
          env_from {
            # optional: pod still starts if the ExternalSecret hasn't synced yet
            # (INGEST_TOKEN then unset -> /api/ingest returns 503 until it syncs).
            secret_ref {
              name     = "offline-reader-secrets"
              optional = true
            }
          }

          volume_mount {
            name       = "pages"
            mount_path = "/data"
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }
          # Cold start 2026-12-30: the liveness probe killed it 3 times at about 100 s,
          # before Uvicorn was up (74 s on a slow disk). This gives it 10 min to start.
          startup_probe {
            http_get {
              path = "/healthz"
              port = 8000
            }
            period_seconds    = 5
            failure_threshold = 120
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8000
            }
            initial_delay_seconds = 30
            period_seconds        = 30
          }
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }
        volume {
          name = "pages"
          persistent_volume_claim { claim_name = module.nfs_pages.claim_name }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_role_binding.app, kubernetes_manifest.offline_reader_secrets]
}

resource "kubernetes_service" "offline_reader" {
  metadata {
    name      = "offline-reader"
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
    labels    = local.labels
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "8000"
    }
  }
  spec {
    type     = "ClusterIP"
    selector = local.labels
    port {
      name        = "http"
      port        = 8000
      target_port = 8000
    }
  }
}

# Share-ingest token: Vault secret/offline-reader:ingest_token -> k8s Secret
# offline-reader-secrets -> env INGEST_TOKEN on the app. Seed Vault before apply:
#   vault kv put secret/offline-reader ingest_token=<random>
resource "kubernetes_manifest" "offline_reader_secrets" {
  field_manager { force_conflicts = true }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata   = { name = "offline-reader-secrets", namespace = local.namespace }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name     = "offline-reader-secrets"
        template = { metadata = { annotations = { "reloader.stakater.com/match" = "true" } } }
      }
      data = [
        { secretKey = "INGEST_TOKEN", remoteRef = { key = "offline-reader", property = "ingest_token" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.offline_reader]
}

# The static PWA shell on "/" is public, and every data route sits under the
# owner-only /api ingress below (offline-reader ADR-0008). The shell must load
# signed out: the installed app's service worker updates by fetching
# /service-worker.js and its precache, and a forward-auth 302 on those fetches
# left an expired session with no way back in on 2026-11-13.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": serves only the built SPA (HTML, JS, CSS, icons, manifest),
  # which holds no captures and no secrets. /api and /metrics are gated by
  # module.ingress_api; strip-auth-headers keeps forged X-Authentik-* out.
  auth             = "none"
  anti_ai_scraping = false # installable PWA; an Anubis challenge would break the worker's fetches
  # turnstile = false: the installed iOS app opens navigations in its own sheet,
  # and the shell has no content to protect, so a challenge page would only
  # stand between the owner and the app (same reason as immich and nextcloud).
  turnstile       = false
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.offline_reader.metadata[0].name
  name            = "offline-reader"
  homepage_group  = "Productivity"
  port            = 8000
  tls_secret_name = var.tls_secret_name
  extra_middlewares = [
    "traefik-strip-auth-headers@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/icon"        = "mdi-book-arrow-down"
    "gethomepage.dev/description" = "Saved articles for offline reading"
  }
}

# Owner-only Authentik forward-auth on the data routes and metrics; the app
# trusts X-Authentik-Username. /api/ingest keeps its own longer-prefix carve-out.
module "ingress_api" {
  source           = "../../modules/kubernetes/ingress_factory"
  auth             = "required"
  allowed_groups   = ["Home Server Admins"]
  dns_type         = "none" # DNS already created by module.ingress
  namespace        = kubernetes_namespace.offline_reader.metadata[0].name
  name             = "offline-reader-api"
  homepage_enabled = false
  host             = "offline-reader"
  service_name     = kubernetes_service.offline_reader.metadata[0].name
  port             = 8000
  ingress_path     = ["/api", "/metrics"]
  tls_secret_name  = var.tls_secret_name
}

# Auth-bypass carve-out for /api/ingest only: gated by INGEST_TOKEN INSIDE the app
# (an iOS Shortcut can't replay the Authentik OIDC cookie). Same host as module.ingress;
# mirrors the chrome-service snapshot carve-out.
module "ingress_ingest" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": /api/ingest is gated by a secret INGEST_TOKEN inside the app; an
  # iOS Shortcut can't replay the Authentik OIDC cookie (mirrors chrome-snapshot).
  auth              = "none"
  dns_type          = "none" # DNS already created by module.ingress
  namespace         = kubernetes_namespace.offline_reader.metadata[0].name
  name              = "offline-reader-ingest"
  homepage_group    = "Productivity"
  host              = "offline-reader"
  service_name      = kubernetes_service.offline_reader.metadata[0].name
  port              = 8000
  ingress_path      = ["/api/ingest"]
  tls_secret_name   = var.tls_secret_name
  extra_annotations = { "gethomepage.dev/enabled" = "false" }
}

# --- NetworkPolicy: only traefik (post-forward-auth) + monitoring reach the pod,
# so nothing bypasses Authentik via the pod IP. Egress open -> capture Jobs crawl freely.
resource "kubernetes_network_policy_v1" "ingress" {
  metadata {
    name      = "offline-reader-ingress"
    namespace = kubernetes_namespace.offline_reader.metadata[0].name
  }
  spec {
    pod_selector { match_labels = local.labels }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector { match_labels = { "kubernetes.io/metadata.name" = "traefik" } }
      }
      ports {
        port     = "8000"
        protocol = "TCP"
      }
    }
    ingress {
      from {
        namespace_selector { match_labels = { "kubernetes.io/metadata.name" = "monitoring" } }
      }
      ports {
        port     = "8000"
        protocol = "TCP"
      }
    }
  }
}
