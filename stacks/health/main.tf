variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "health" {
  metadata {
    name = "health"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_persistent_volume_claim" "uploads_encrypted" {
  wait_until_bound = false
  metadata {
    name      = "health-uploads-encrypted"
    namespace = kubernetes_namespace.health.metadata[0].name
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
        storage = "2Gi"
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

resource "kubernetes_deployment" "health" {
  metadata {
    name      = "health"
    namespace = kubernetes_namespace.health.metadata[0].name
    labels = {
      app  = "health"
      tier = local.tiers.aux
      # NOT enrolled in scale-to-zero (ADR-0022), deliberately. This is a gym
      # app opened mid-set on a phone, and a parked pod measured 67s to first
      # byte on 2026-09-19 — 30s of that pulling the 269MB image onto a node
      # with no cached copy. One small always-warm pod on hardware we already
      # own is the cheaper trade.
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
        app = "health"
      }
    }
    template {
      metadata {
        labels = {
          app = "health"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # The ghcr package is PRIVATE (it follows the private mirror repo), and
        # the node-side pull-through cache at 10.0.20.10:5010 cannot
        # authenticate, so pulls go straight to GitHub and need this secret.
        # Kyverno clones it into the namespace via the ghcr_private_namespaces
        # allowlist in stacks/kyverno.
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        container {
          name  = "health"
          image = "ghcr.io/viktorbarzin/health:latest"

          port {
            container_port = 3000
          }
          # /api/health is the app's unauthenticated health endpoint ({"status":"ok"}).
          readiness_probe {
            http_get {
              path = "/api/health"
              port = 3000
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }

          env {
            name = "DATABASE_URL"
            value_from {
              secret_key_ref {
                name = "health-db-secrets"
                key  = "DATABASE_URL"
              }
            }
          }
          env {
            name = "SECRET_KEY"
            value_from {
              secret_key_ref {
                name = "health-kv-secrets"
                key  = "secret_key"
              }
            }
          }
          env {
            name  = "UPLOAD_DIR"
            value = "/data/uploads"
          }
          env {
            name  = "WEBAUTHN_RP_ID"
            value = "health.viktorbarzin.me"
          }
          env {
            name  = "WEBAUTHN_ORIGIN"
            value = "https://health.viktorbarzin.me"
          }
          env {
            name  = "COOKIE_SECURE"
            value = "true"
          }
          # Web Push VAPID identity (health repo ADR-0010): signs the
          # rest-timer notifications that reach a locked iPhone (and mirror to
          # a paired Apple Watch). All three from Vault secret/health via the
          # kv ExternalSecret below; the app fails closed (feature off) when
          # any is absent.
          env {
            name = "PUSH_VAPID_PRIVATE_KEY"
            value_from {
              secret_key_ref {
                name = "health-kv-secrets"
                key  = "push_vapid_private_key"
              }
            }
          }
          env {
            name = "PUSH_VAPID_PUBLIC_KEY"
            value_from {
              secret_key_ref {
                name = "health-kv-secrets"
                key  = "push_vapid_public_key"
              }
            }
          }
          env {
            name = "PUSH_VAPID_SUBJECT"
            value_from {
              secret_key_ref {
                name = "health-kv-secrets"
                key  = "push_vapid_subject"
              }
            }
          }
          # Product events and errors (telemetry.tf, infra ADR-0041, health
          # ADR-0014). Without TELEMETRY_WRITE_KEY the app sends nothing;
          # optional=true so the Secret not yet written changes nothing.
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
            # Public: the website's own DSN, handed out by /api/auth/me.
            name = "SENTRY_BROWSER_DSN"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "browser_dsn"
                optional = true
              }
            }
          }
          env {
            # ADR-0008 (health repo): identity for the internal LAN test host.
            # Only reached when no X-authentik-email header is present — i.e. via
            # the auth="none" test ingress below. The public host's forward-auth
            # fails closed, so requests arriving there always carry the real
            # header and never fall back to this value.
            name  = "DEV_AUTH_EMAIL"
            value = "vbarzin@gmail.com"
          }
          # Photo food logging: meal photos and cafeteria-menu screenshots go to
          # claude-agent-service in its no-tools mode (health config.py). The
          # feature answers 503 when the token is absent, so optional = true.
          env {
            name  = "NUTRITION_VISION_ENABLED"
            value = "true"
          }
          # api_bearer_token holders reach claude-agent-restricted (stacks/
          # claude-agent-service/restricted.tf); the admin service checks
          # admin_api_token and answers 401 to this token.
          env {
            name  = "CLAUDE_AGENT_URL"
            value = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080"
          }
          env {
            name = "CLAUDE_AGENT_TOKEN"
            value_from {
              secret_key_ref {
                name     = "health-kv-secrets"
                key      = "claude_agent_token"
                optional = true
              }
            }
          }
          # Connections (health ADR-0006): without the key the API answers 503
          # instead of storing a credential unencrypted.
          env {
            name = "CONNECTION_ENCRYPTION_KEY"
            value_from {
              secret_key_ref {
                name     = "health-kv-secrets"
                key      = "connection_encryption_key"
                optional = true
              }
            }
          }

          volume_mount {
            name       = "uploads"
            mount_path = "/data/uploads"
          }

          resources {
            requests = {
              memory = "256Mi"
              cpu    = "15m"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        volume {
          name = "uploads"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.uploads_encrypted.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      # replicas is NOT ignored any more: Sablier no longer manages this
      # Deployment, so Terraform owns the count and keeps it pinned at 1.
    ]
  }
}

resource "kubernetes_service" "health" {
  metadata {
    name      = "health"
    namespace = kubernetes_namespace.health.metadata[0].name
    labels = {
      app = "health"
    }
  }

  spec {
    selector = {
      app = "health"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3000
    }
    port {
      # The FastAPI port, exposed ONLY for the health-api ingest route
      # (ADR-0012) — the public host's /api/ingest goes straight to uvicorn,
      # skipping the SvelteKit hop whose global CSRF guard rejects the
      # Shortcut's cross-origin text/plain POST.
      name        = "api"
      port        = 8000
      target_port = 8000
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # No Sablier: the pod stays warm (see the Deployment above).
  auth = "required"
  # ADR-0026 / code-6m20: auth-grey host. Dashboard UI behind Authentik,
  # small JSON payloads. Proxied rides the zone-wide wildcard CNAME
  # (ADR-0021) and creates no A/AAAA record.
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.health.metadata[0].name
  name            = "health"
  tls_secret_name = var.tls_secret_name
  max_body_size   = "100m"
  # The redesigned SPA bursts well past the default 10/50 limiter on each page
  # load (shell + fonts + a 5-8 call API burst). Swap the shared limiter for a
  # health-specific one (100/1000), mirroring tripit/immich/actualbudget.
  # The ref MUST carry the middleware's namespace prefix: the CRD lives in the
  # `traefik` ns, so it's `traefik-health-rate-limit@kubernetescrd` (same form as
  # traefik-tripit-rate-limit). Without the prefix Traefik can't resolve it and
  # 404s the whole router.
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-health-rate-limit@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Health"
    "gethomepage.dev/description"  = "Health dashboard"
    "gethomepage.dev/icon"         = "healthchecks.png"
    "gethomepage.dev/group"        = "Core Platform"
    "gethomepage.dev/pod-selector" = ""
  }
}

# Carve-out for the PWA icons + web manifest, the same shape as tasks'
# ingress_icons. The OS icon fetchers carry no session cookie, so behind
# forward-auth they got the Authentik login page instead of a PNG. Measured on
# 2026-10-03 when the PWA was added to an iPhone home screen: the iOS fetcher's
# requests for /apple-touch-icon.png and /favicon.ico each 302'd to
# /application/o/authorize/. Traefik prefers these longer paths over the main
# "/" router, and the app shell and /api stay gated by the ingress above.
# Guarded by the health-icons entry in the Authentik walling-off probe
# (stacks/monitoring/.../authentik_walloff_probe.tf).
#
# Two things here differ from tasks' copy, both found in review on 2026-10-03.
# Traefik matches an Ingress path as a STRING prefix by default, so
# /apple-touch-icon.pngX or /manifest.webmanifest/anything would also skip
# Authentik (probed live on tasks: 200 from the app, no auth). The pathmatcher
# annotation makes each path an exact Path() match. And the app trusts
# X-authentik-email, falling back to DEV_AUTH_EMAIL when it is absent, so a
# public route must strip any identity header a client sends, as ingress_api
# below already does.
module "ingress_icons" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": public static icons + manifest, no user data; required for
  # OS icon fetchers (iOS Add to Home Screen, Android install) that carry no
  # session and cannot complete the Authentik redirect.
  auth         = "none"
  namespace    = kubernetes_namespace.health.metadata[0].name
  name         = "health-icons"
  service_name = kubernetes_service.health.metadata[0].name
  port         = 80
  ingress_path = [
    "/apple-touch-icon.png",
    "/favicon.png",
    "/favicon.ico",
    "/pwa-192x192.png",
    "/pwa-512x512.png",
    "/pwa-maskable-192x192.png",
    "/pwa-maskable-512x512.png",
    "/manifest.webmanifest",
  ]
  full_host         = "health.viktorbarzin.me" # MUST match the main ingress host; otherwise the factory derives health-icons.viktorbarzin.me and the carve-out never matches.
  dns_type          = "none"                   # host record already owned by the main health ingress
  tls_secret_name   = var.tls_secret_name
  anti_ai_scraping  = false # Static icons + a manifest; nothing for scrapers to mine.
  homepage_enabled  = false # path carve-out, not its own dashboard tile
  extra_middlewares = ["traefik-strip-auth-headers@kubernetescrd"]
  extra_annotations = {
    # Exact match: only these eight paths skip Authentik, not every path that
    # starts with one of them. Honoured for ImplementationSpecific paths, which
    # is what the factory renders (traefik v3.7.1, ingress/kubernetes.go:764-772).
    "traefik.ingress.kubernetes.io/router.pathmatcher" = "Path"
  }
}

# https://health-test.viktorbarzin.lan — internal LAN-only test host for
# automated/E2E testing + manual screenshots without the Authentik SSO dance
# (ADR-0008). Same `health` deployment; acts as DEV_AUTH_EMAIL=vbarzin@gmail.com.
module "ingress_test" {
  source = "../../modules/kubernetes/ingress_factory"
  # No Sablier: the pod stays warm (see the Deployment above).
  # auth = "none": LAN-only (allow_local_access_only) test host — no public
  # exposure; the public health.viktorbarzin.me ingress above stays
  # auth="required". No user data gate here by design — it serves the real app
  # as DEV_AUTH_EMAIL since no X-authentik-email is injected (ADR-0008).
  auth                    = "none"
  namespace               = kubernetes_namespace.health.metadata[0].name
  name                    = "health-test"
  homepage_group          = "Core Platform"
  root_domain             = "viktorbarzin.lan"
  service_name            = kubernetes_service.health.metadata[0].name
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  ssl_redirect            = false
  max_body_size           = "100m"
  anti_ai_scraping        = false
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

# https://health-api.viktorbarzin.me — PUBLIC auth-free push-ingest host
# (health repo ADR-0012, plan 2026-07-14-apple-health-auto-sync). Serves ONLY
# /api/ingest: the iOS Shortcut automations (workout-end + morning) POST the
# user's Apple Health samples here with a per-user bearer token the app
# validates itself (SHA-256 at rest, revocable in Settings). auth = "none"
# because Shortcuts cannot do the forward-auth dance; the spoofing hole that
# opens is closed twice — strip-auth-headers removes any client-injected
# X-authentik-* before the app sees it, and the path allowlist keeps every
# other route unreachable on this host.
module "ingress_api" {
  source = "../../modules/kubernetes/ingress_factory"
  # No Sablier: the pod stays warm, so an ingest POST is answered immediately
  # rather than held while a parked pod starts.
  # auth = "none": bearer-token push-ingest endpoint (health ADR-0012) — iOS
  # Shortcuts can't do the forward-auth dance; the app validates per-user
  # hashed tokens itself, strip-auth-headers kills spoofed X-authentik-*, and
  # the /api/ingest path allowlist keeps every other route unreachable here.
  auth = "none"
  # ADR-0026 / code-6m20: the reason for auth = "none" above is that
  # forward-auth breaks the iOS Shortcuts bearer-token push. That is a
  # Traefik concern; Cloudflare's proxy adds no auth. The ingest bodies are
  # small JSON, far under the 104,857,600-byte edge cap measured in ADR-0026.
  # Proxied creates no A/AAAA record (ADR-0021).
  dns_type          = "proxied"
  namespace         = kubernetes_namespace.health.metadata[0].name
  name              = "health-api"
  homepage_group    = "Core Platform"
  service_name      = kubernetes_service.health.metadata[0].name
  tls_secret_name   = var.tls_secret_name
  ingress_path      = ["/api/ingest"]
  port              = "8000"
  max_body_size     = "5m"
  extra_middlewares = ["traefik-strip-auth-headers@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

resource "kubernetes_manifest" "external_secret_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "health-db-secrets"
      namespace = "health"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "health-db-secrets"
        template = {
          data = {
            DATABASE_URL = "postgresql+asyncpg://health:{{ .db_password }}@postgresql.dbaas.svc.cluster.local:5432/health"
          }
        }
      }
      data = [{
        secretKey = "db_password"
        remoteRef = {
          key      = "static-creds/pg-health"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.health]
}

resource "kubernetes_manifest" "external_secret_kv" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "health-kv-secrets"
      namespace = "health"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "health-kv-secrets"
      }
      data = [
        {
          secretKey = "secret_key"
          remoteRef = {
            key      = "health"
            property = "secret_key"
          }
        },
        {
          secretKey = "push_vapid_private_key"
          remoteRef = {
            key      = "health"
            property = "push_vapid_private_key"
          }
        },
        {
          secretKey = "push_vapid_public_key"
          remoteRef = {
            key      = "health"
            property = "push_vapid_public_key"
          }
        },
        {
          secretKey = "push_vapid_subject"
          remoteRef = {
            key      = "health"
            property = "push_vapid_subject"
          }
        },
        # Photo food logging (health docs/plans/2026-11-20-photo-food-diary.md):
        # a copy of secret/claude-agent-service api_bearer_token, the bearer the
        # app sends to claude-agent-service's no-tools mode.
        {
          secretKey = "claude_agent_token"
          remoteRef = {
            key      = "health"
            property = "claude_agent_token"
          }
        },
        # Fernet key that encrypts per-user Connection credentials at rest (the
        # Home Assistant body-composition Connector).
        {
          secretKey = "connection_encryption_key"
          remoteRef = {
            key      = "health"
            property = "connection_encryption_key"
          }
        },
      ]
    }
  }
  depends_on = [kubernetes_namespace.health]
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
