variable "tls_secret_name" {}
variable "name" {}
variable "tag" {
  default = "latest"
}
variable "tier" { type = string }

# Restart group of the namespace (ADR-0066): an entry of the root's local.restart_groups.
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

# Scaled to 0 on 2026-09-06: 24h of Traefik logs showed 284-286 requests per
# day on music-viktor and music-emo, which is the Gatus health check's own
# rate and no organic use. The deployment, ingress and every credential stay
# declared, so restoring an instance is this one number.
variable "replicas" {
  type    = number
  default = 1
}
variable "protected" {
  type    = bool
  default = false
}
variable "memory_limit" {
  type    = string
  default = "384Mi"
}
variable "cpu_request" {
  type    = string
  default = "15m"
}
variable "memory_request" {
  type    = string
  default = "256Mi"
}
variable "extra_annotations" {
  type    = map(string)
  default = {}
}
variable "nfs_music_server" {
  type    = string
  default = "192.168.1.127"
}
variable "nfs_music_path" {
  type    = string
  default = "/srv/nfs/freedify-music"
}


# This instance's environment: its own entry of the shared credentials blob
# plus the shared Navidrome and Home Assistant values (Vault secret/freedify),
# rendered by ESO so no value passes through Terraform. A key the instance has
# no credential for renders as an empty string, which the app reads as unset.
resource "kubernetes_manifest" "env" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "music-${var.name}-env"
      namespace = "freedify"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "music-${var.name}-env"
        template = {
          engineVersion = "v2"
          data = merge(
            { for env, key in local.credential_env : env => "{{ .credentials | fromJson | dig \"${var.name}\" \"${key}\" \"\" }}" },
            {
              NAVIDROME_SCAN_URL = "{{ .navidrome_scan_url }}"
              HA_SOFIA_URL       = "{{ .ha_sofia_url }}"
              HA_SOFIA_TOKEN     = "{{ .ha_sofia_token }}"
            },
          )
        }
      }
      data = [for k in ["credentials", "navidrome_scan_url", "ha_sofia_url", "ha_sofia_token"] : {
        secretKey = k
        remoteRef = { key = "freedify", property = k }
      }]
    }
  }
}

locals {
  # Environment variable => key of this instance's entry in the credentials blob.
  credential_env = {
    LISTENBRAINZ_TOKEN  = "listenbrainz_token"
    GENIUS_ACCESS_TOKEN = "genius_token"
    DAB_SESSION         = "dab_session"
    DAB_VISITOR_ID      = "dab_visitor_id"
    GEMINI_API_KEY      = "gemini_api_key"
  }
}

resource "kubernetes_deployment" "freedify" {
  metadata {
    name      = "music-${var.name}"
    namespace = "freedify"
    labels = {
      app  = "music-${var.name}"
      tier = var.tier
    }
  }
  spec {
    replicas = var.replicas
    strategy {
      type = "RollingUpdate"
    }
    selector {
      match_labels = {
        app = "music-${var.name}"
      }
    }
    template {
      metadata {
        labels = {
          app = "music-${var.name}"
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        image_pull_secrets {
          name = "registry-credentials"
        }
        container {
          # ADR-0002 off-infra builds (2026-06-12, infra#22): GHA on the GitHub
          # mirror pushes ghcr.io/viktorbarzin/freedify; the Woodpecker deploy
          # pipeline rolls the :X.Y.Z release via kubectl set image. Public package — no
          # pull secret needed. The image is ignore_changes'd below so applies
          # don't revert the deployed :X.Y.Z; this literal only seeds creates.
          image = "ghcr.io/viktorbarzin/freedify:${var.tag}"
          name  = "freedify"

          port {
            container_port = 8000
          }
          # Tokens, API keys and the Navidrome and Home Assistant values.
          env_from {
            secret_ref {
              name = kubernetes_manifest.env.manifest.spec.target.name
            }
          }
          env {
            name  = "MUSIC_LIBRARY_PATH"
            value = "/music-library"
          }
          env {
            name  = "AUTO_SAVE_TO_LIBRARY"
            value = "true"
          }
          volume_mount {
            name       = "music-library"
            mount_path = "/music-library"
          }
          resources {
            limits = {
              memory = var.memory_limit
            }
            requests = {
              cpu    = var.cpu_request
              memory = var.memory_request
            }
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 8000
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 8000
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            failure_threshold     = 3
          }
        }
        volume {
          name = "music-library"
          nfs {
            server = var.nfs_music_server
            path   = var.nfs_music_path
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
    ]
  }
}

resource "kubernetes_service" "freedify" {
  metadata {
    name      = "music-${var.name}"
    namespace = "freedify"
    labels = {
      app = "music-${var.name}"
    }
  }

  spec {
    selector = {
      app = "music-${var.name}"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8000
    }
  }
}

module "ingress" {
  source            = "../../../modules/kubernetes/ingress_factory"
  namespace         = "freedify"
  name              = "music-${var.name}"
  tls_secret_name   = var.tls_secret_name
  dns_type          = "non-proxied"
  auth              = var.protected ? "required" : "none"
  extra_annotations = var.extra_annotations
}

# Unauthenticated ingress for /api/stream/ — allows AirPlay receivers to fetch audio directly
resource "kubernetes_ingress_v1" "stream-noauth" {
  metadata {
    name      = "music-${var.name}-stream"
    namespace = "freedify"
    annotations = {
      "traefik.ingress.kubernetes.io/router.middlewares" = "traefik-retry@kubernetescrd,traefik-rate-limit@kubernetescrd"
      "traefik.ingress.kubernetes.io/router.entrypoints" = "websecure"
      "traefik.ingress.kubernetes.io/router.priority"    = "100"
    }
  }
  spec {
    ingress_class_name = "traefik"
    tls {
      hosts       = ["music-${var.name}.viktorbarzin.me"]
      secret_name = var.tls_secret_name
    }
    rule {
      host = "music-${var.name}.viktorbarzin.me"
      http {
        path {
          path      = "/api/stream/"
          path_type = "Prefix"
          backend {
            service {
              name = "music-${var.name}"
              port {
                number = 80
              }
            }
          }
        }
      }
    }
  }
}
