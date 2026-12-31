variable "tls_secret_name" {}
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

resource "kubernetes_deployment" "flaresolverr" {
  metadata {
    name      = "flaresolverr"
    namespace = "servarr"
    labels = {
      app  = "flaresolverr"
      tier = var.tier
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "flaresolverr"
      }
    }
    template {
      metadata {
        labels = {
          app = "flaresolverr"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        container {
          image = "ghcr.io/flaresolverr/flaresolverr:v3.5.2"
          name  = "flaresolverr"

          resources {
            requests = {
              cpu    = "10m"
              memory = "512Mi"
            }
            # 2Gi since 2026-12-26: book-search's web search and its Goodreads
            # poller both solve OceanofPDF through here, and at 1Gi leftover
            # Chrome processes from hung solves filled the limit, so no new
            # Chrome could start ("session not created: cannot connect to chrome").
            limits = {
              memory = "2Gi"
            }
          }
          port {
            container_port = 8191
          }
          # /health: FlareSolverr's unauthenticated health route.
          readiness_probe {
            http_get {
              path = "/health"
              port = 8191
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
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
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "flaresolverr" {
  metadata {
    name      = "flaresolverr"
    namespace = "servarr"
    labels = {
      app = "flaresolverr"
    }
  }

  spec {
    selector = {
      app = "flaresolverr"
    }
    port {
      name        = "http"
      target_port = 8191
      port        = 80
    }
  }
}

module "ingress" {
  source          = "../../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = "servarr"
  name            = "flaresolverr"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "FlareSolverr"
    "gethomepage.dev/description"  = "Captcha solver proxy"
    "gethomepage.dev/icon"         = "flaresolverr.png"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = ""
  }
}
