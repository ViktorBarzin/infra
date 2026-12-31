variable "tier" { type = string }
# ADR-0066: the restart group of this module's namespace and pods, one entry of
# local.restart_groups from the stack root (terragrunt.hcl generates it).
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}

# Byparr: a Cloudflare challenge solver that speaks FlareSolverr's /v1 API but
# drives Camoufox (a patched Firefox) instead of Chromium.
#
# Why it exists beside FlareSolverr: since about 2026-12-13 FlareSolverr
# v3.5.2 (its latest release) no longer passes Cloudflare's Turnstile challenge
# (upstream FlareSolverr/FlareSolverr#1835). OceanofPDF, book-search's second
# ebook source, began serving that challenge to us before 2026-12-31, and every
# FlareSolverr solve timed out at 90 s (infra#401). Byparr passed the same page
# in about 12 s from this cluster.
#
# Why FlareSolverr is kept: Byparr ignores `cmd` and always navigates with GET,
# so a `request.post` comes back as the GET of that URL, with no error. A client
# that posts (book-search's OceanofPDF download form) must do that POST itself
# with the cf_clearance cookie and userAgent Byparr returns. Prowlarr stays on
# FlareSolverr until it is checked against Byparr.
#
# In-cluster only: http://byparr.servarr.svc.cluster.local (port 80). No ingress.
resource "kubernetes_deployment" "byparr" {
  metadata {
    name      = "byparr"
    namespace = "servarr"
    labels = {
      app  = "byparr"
      tier = var.tier
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "byparr"
      }
    }
    template {
      metadata {
        labels = {
          app = "byparr"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "ghcr.io/thephaseless/byparr:3.1.1"
          name  = "byparr"

          resources {
            requests = {
              cpu    = "10m"
              memory = "512Mi"
            }
            # Same ceiling as FlareSolverr: one browser, solves can pile up.
            limits = {
              memory = "2Gi"
            }
          }
          port {
            container_port = 8191
          }
          # Startup fetches a GeoIP database and the egress IP before the
          # browser starts; it took about 2 minutes on 2026-12-31. Without a
          # probe the pod reads Ready while the port still refuses connections.
          readiness_probe {
            tcp_socket {
              port = 8191
            }
            initial_delay_seconds = 20
            period_seconds        = 10
            failure_threshold     = 3
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "byparr" {
  metadata {
    name      = "byparr"
    namespace = "servarr"
    labels = {
      app = "byparr"
    }
  }

  spec {
    selector = {
      app = "byparr"
    }
    port {
      name        = "http"
      target_port = 8191
      port        = 80
    }
  }
}
