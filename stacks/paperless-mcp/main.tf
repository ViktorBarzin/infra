variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "paperless-mcp" {
  metadata {
    name = "paperless-mcp"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Paperless API token (MCP -> paperless). Synced from Vault to a K8s Secret
# by ESO; the pod reads it via secret_key_ref.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "paperless-mcp-secrets"
      namespace = "paperless-mcp"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "paperless-mcp-secrets"
      }
      data = [{
        secretKey = "paperless_api_token"
        remoteRef = {
          key      = "paperless-mcp"
          property = "paperless_api_token"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.paperless-mcp]
}

# The bearer tokens the Middleware below accepts, one Vault key of
# secret/paperless-mcp per token. A Secret of its own, so a token change does
# not restart the pod (Reloader watches paperless-mcp-secrets).
resource "kubernetes_manifest" "bearer_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "paperless-mcp-bearer"
      namespace = "paperless-mcp"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "paperless-mcp-bearer"
      }
      data = [{
        secretKey = "bearer_token_viktor_laptop"
        remoteRef = {
          key      = "paperless-mcp"
          property = "bearer_token_viktor_laptop"
        }
      }]
    }
  }
  # The Middleware reads the Secret, so the Secret must exist first.
  wait {
    condition {
      type   = "Ready"
      status = "True"
    }
  }
  depends_on = [kubernetes_namespace.paperless-mcp]
}

# Gateway-level bearer auth. barryw/PaperlessMCP has no native auth; this
# Middleware enforces Authorization: Bearer <token> at Traefik before any
# request reaches the pod. Each token is a urn:k8s:secret reference to the
# Secret above, which Traefik resolves in this namespace (ADR-0046: the stack
# holds no token). To add a token, add a key to secret/paperless-mcp, a data
# entry above and a URN below. An unresolved URN invalidates the Middleware,
# so the ExternalSecret must have written the key first.
resource "kubernetes_manifest" "bearer_middleware" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "bearer-auth"
      namespace = kubernetes_namespace.paperless-mcp.metadata[0].name
    }
    spec = {
      plugin = {
        # Inner key must match the static-config key in Traefik
        # experimental.plugins.api-token-middleware.
        api-token-middleware = {
          authenticationHeader   = false
          bearerHeader           = true
          bearerHeaderName       = "Authorization"
          tokens                 = ["urn:k8s:secret:paperless-mcp-bearer:bearer_token_viktor_laptop"]
          removeHeadersOnSuccess = true
          authenticationErrorMsg = "Access Denied"
        }
      }
    }
  }
  depends_on = [kubernetes_manifest.bearer_external_secret]
}

resource "kubernetes_deployment" "paperless-mcp" {
  metadata {
    name      = "paperless-mcp"
    namespace = kubernetes_namespace.paperless-mcp.metadata[0].name
    labels = {
      app  = "paperless-mcp"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "MCP server with no HTTP health endpoint; /mcp is JSON-RPC, upstream uses a TCP probe"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "paperless-mcp"
      }
    }
    template {
      metadata {
        labels = {
          app = "paperless-mcp"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "paperless-mcp"
          image = "ghcr.io/barryw/paperlessmcp:v0.14.0"
          port {
            container_port = 5000
          }
          env {
            name  = "PAPERLESS_BASE_URL"
            value = "http://paperless-ngx.paperless-ngx.svc.cluster.local"
          }
          env {
            name = "PAPERLESS_API_TOKEN"
            value_from {
              secret_key_ref {
                name = "paperless-mcp-secrets"
                key  = "paperless_api_token"
              }
            }
          }
          env {
            name  = "MCP_PORT"
            value = "5000"
          }
          # barryw exposes no HTTP /health; the ping/capabilities probes are
          # MCP JSON-RPC over /mcp. TCP-socket probe is what the upstream
          # k8s/deployment.yaml uses.
          startup_probe {
            tcp_socket {
              port = 5000
            }
            failure_threshold = 30
            period_seconds    = 2
          }
          liveness_probe {
            tcp_socket {
              port = 5000
            }
            initial_delay_seconds = 5
            period_seconds        = 30
          }
          readiness_probe {
            tcp_socket {
              port = 5000
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }
          resources {
            requests = {
              memory = "256Mi"
              cpu    = "10m"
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
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "paperless-mcp" {
  metadata {
    name      = "paperless-mcp"
    namespace = kubernetes_namespace.paperless-mcp.metadata[0].name
    labels = {
      app = "paperless-mcp"
    }
  }
  spec {
    selector = {
      app = "paperless-mcp"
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
  # auth = "none": barryw/PaperlessMCP has no native auth; the bearer-auth
  # Middleware CRD attached below enforces Authorization: Bearer at Traefik.
  auth      = "none"
  dns_type  = "proxied"
  namespace = kubernetes_namespace.paperless-mcp.metadata[0].name
  name      = "paperless-mcp"
  # No Turnstile gate: machine-only API (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile         = false
  tls_secret_name   = var.tls_secret_name
  homepage_enabled  = false
  extra_middlewares = ["paperless-mcp-bearer-auth@kubernetescrd"]
}
