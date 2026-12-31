variable "image_tag" {
  type        = string
  default     = "7c01448d"
  description = "priority-pass image tag (applies to both frontend + backend). Use 8-char git SHA in CI; :latest only for local trials."
}

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  frontend_image = "docker.io/viktorbarzin/priority-pass-frontend:${var.image_tag}"
  backend_image  = "docker.io/viktorbarzin/priority-pass-backend:${var.image_tag}"
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "priority-pass" {
  metadata {
    name = "priority-pass"
    labels = merge({
      "istio-injection" = "disabled"
      tier              = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Uploads on NFS. Migrated off proxmox-lvm-encrypted 2026-06-05 (Phase 1) —
# boarding-pass images, no embedded DB; drops LUKS-at-rest (low-sensitivity, accepted).
# See docs/plans/2026-06-05-block-storage-harden-nfs-design.md
module "nfs_priority_pass" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "priority-pass-uploads-nfs"
  namespace          = kubernetes_namespace.priority-pass.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/priority-pass"
  storage            = "10Gi"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "priority-pass" {
  metadata {
    name      = "priority-pass"
    namespace = "priority-pass"
    labels = {
      run  = "priority-pass"
      tier = local.tiers.aux
      # Scale-to-zero enrollment (ADR-0022): parked when idle, woken by the
      # first request through the ingress. Used when Viktor flies, idle
      # between trips (usage audit 2026-12-28).
      "sablier.enable" = "true"
      "sablier.group"  = "priority-pass"
      # 5s settling delay after k8s readiness: covers Traefik endpoint-list
      # propagation so the first forwarded request never hits a 503 race.
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        run = "priority-pass"
      }
    }
    template {
      metadata {
        labels = {
          run = "priority-pass"
        }
      }
      spec {
        priority_class_name = local.rg.class
        image_pull_secrets {
          name = "registry-credentials"
        }
        volume {
          name = "uploads"
          persistent_volume_claim {
            claim_name = module.nfs_priority_pass.claim_name
          }
        }
        container {
          name  = "frontend"
          image = local.frontend_image
          port {
            container_port = 3000
          }
          # /: the public landing page, served without login by the frontend the Service targets.
          readiness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          env {
            name  = "BACKEND_URL"
            value = "http://127.0.0.1:8000"
          }
          env {
            name  = "ORIGIN"
            value = "https://priority-pass.viktorbarzin.me"
          }
          resources {
            limits = {
              memory = "128Mi"
            }
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
          }
        }
        container {
          name  = "backend"
          image = local.backend_image
          port {
            container_port = 8000
          }
          env {
            name  = "UPLOAD_DIR"
            value = "/data/uploads"
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). Without
          # TELEMETRY_WRITE_KEY the app sends nothing; optional=true so an image
          # without telemetry, or the Secret not yet written, changes nothing.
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
            # Public: the website's own DSN, handed out by GET /api/me.
            name = "SENTRY_BROWSER_DSN"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "browser_dsn"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "uploads"
            mount_path = "/data/uploads"
          }
          # requests 512Mi -> 384Mi on 2026-09-04 (bead code-hn6k). Measured
          # peak working set over 30 days is 240Mi, under half the old request,
          # while the cluster could not drain a node because requests were
          # oversubscribed against 41-54% real use. 384Mi is 1.5x that peak.
          #
          # The LIMIT stays at 512Mi, so burst headroom is unchanged.
          resources {
            limits = {
              memory = "512Mi"
            }
            requests = {
              cpu    = "10m"
              memory = "384Mi"
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].spec[0].container[1].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].replicas, # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
    ]
  }
}

resource "kubernetes_service" "priority-pass" {
  metadata {
    name      = "priority-pass"
    namespace = "priority-pass"
    labels = {
      run = "priority-pass"
    }
  }
  spec {
    selector = {
      run = "priority-pass"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3000
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Scale-to-zero (ADR-0022): loading page on a cold hit, 3h idle park.
  sablier = {
    group = "priority-pass"
  }
  dns_type        = "proxied"
  namespace       = "priority-pass"
  name            = "priority-pass"
  homepage_group  = "Productivity"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  max_body_size   = "10m"
  extra_annotations = {
    "gethomepage.dev/description" = "Boarding pass and lounge tracker"
    "gethomepage.dev/icon"        = "mdi-airplane"
    # No pod-status badge: the pod is usually parked at 0 replicas.
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
