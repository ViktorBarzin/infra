variable "tls_secret_name" {
  type      = string
  sensitive = true
}


# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "webhook-handler" {
  metadata {
    name = "webhook-handler"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_cluster_role" "deployment_updater" {
  metadata {
    name = "deployment-updater"
  }

  rule {
    verbs      = ["create", "update", "get", "patch", "list"]
    api_groups = ["extensions", "apps", ""]
    resources  = ["deployments", "namespaces", "pods", "services"]
  }
}

resource "kubernetes_cluster_role_binding" "update_deployment_binding" {
  metadata {
    name = "update-deployment-binding"
  }

  subject {
    kind      = "ServiceAccount"
    name      = "default"
    namespace = kubernetes_namespace.webhook-handler.metadata[0].name
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "deployment-updater"
  }
}


# The deploy SSH key from Vault secret/webhook-handler ssh_key, through ESO so
# the key stays out of state (ADR-0046).
resource "kubernetes_manifest" "ssh_key" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ssh-key"
      namespace = kubernetes_namespace.webhook-handler.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ssh-key"
        template = {
          type = "generic"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [{
        secretKey = "id_rsa"
        remoteRef = { key = "webhook-handler", property = "ssh_key" }
      }]
    }
  }
}

# ESO adopted the Secret that this stack used to write (ADR-0046).
removed {
  from = kubernetes_secret.ssh-key
  lifecycle {
    destroy = false
  }
}
resource "kubernetes_deployment" "webhook_handler" {
  metadata {
    name      = "webhook-handler"
    namespace = kubernetes_namespace.webhook-handler.metadata[0].name
    labels = {
      app  = "webhook-handler"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
      # The ingress-readiness audit skips it (ingress_readiness_audit.py).
      "monitoring.viktorbarzin.me/no-http-readiness" = "the image has no health endpoint; its /health probe stays commented out"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "webhook-handler"
      }
    }
    template {
      metadata {
        labels = {
          app = "webhook-handler"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # security_context {
          #   run_as_user = 1000
          # }
          # lifecycle {
          #   post_start {
          #     exec {
          #       # Must be kept in sycn with webhook_handler dockerfile
          #       command = ["echo", "\"$SSH_KEY\"", ">", "/opt/id_rsa", "&&", "chown", "appuser", "/opt/id_rsa", "&&", "chmod", "600", "/opt/id_rsa"]
          #     }
          #   }
          # }
          image = "viktorbarzin/webhook-handler:latest"
          name  = "webhook-handler"
          resources {
            limits = {
              memory = "64Mi"
            }
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
          }
          port {
            container_port = 80
          }
          volume_mount {
            name       = "id-rsa"
            mount_path = "/opt/id_rsa"
            sub_path   = "id_rsa"
          }
          env {
            name = "WEBHOOKSECRET"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "secret"
              }
            }
          }
          env {
            name = "FB_APP_SECRET"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "fb_app_secret"
              }
            }
          }
          env {
            name = "FB_VERIFY_TOKEN"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "fb_verify_token"
              }
            }
          }
          env {
            name = "FB_PAGE_TOKEN"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "fb_page_token"
              }
            }
          }
          env {
            name  = "CONFIG"
            value = "./chatbot/config/viktorwebservices.yaml"
          }
          env {
            name = "GIT_USER"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "git_user"
              }
            }
          }
          env {
            name = "GIT_TOKEN"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "git_token"
              }
            }
          }
          env {
            name  = "SSH_KEY"
            value = "/opt/id_rsa"
          }
          env {
            name  = "WOODPECKER_API_URL"
            value = "https://ci.viktorbarzin.me"
          }
          env {
            name = "WOODPECKER_TOKEN"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "woodpecker_token"
              }
            }
          }
          env {
            name = "WOODPECKER_INFRA_REPO_ID"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "woodpecker_infra_repo_id"
              }
            }
          }
          env {
            name = "AUTHENTIK_WEBHOOK_SECRET"
            value_from {
              secret_key_ref {
                name = "webhook-handler-secrets"
                key  = "authentik_webhook_secret"
              }
            }
          }
        }
        volume {
          name = "id-rsa"
          secret {
            secret_name = "ssh-key"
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
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "webhook_handler" {
  metadata {
    name      = "webhook-handler"
    namespace = kubernetes_namespace.webhook-handler.metadata[0].name
    labels = {
      "app" = "webhook-handler"
    }
  }

  spec {
    selector = {
      app = "webhook-handler"
    }
    port {
      port        = "80"
      target_port = "3000"
    }
  }
}

module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Webhook receiver — third parties (Forgejo, GitHub, etc.) POST events without
  # browser sessions. Forward-auth would block all webhook deliveries.
  # auth = "none": Webhook receiver — third parties (Forgejo, GitHub, etc.) POST events without browser sessions; forward-auth blocks deliveries.
  auth      = "none"
  namespace = kubernetes_namespace.webhook-handler.metadata[0].name
  name      = "webhook-handler"
  # No Turnstile gate: machine-only webhooks (docs/plans/2026-10-16-turnstile-sitewide-design.md).
  turnstile       = false
  host            = "webhook"
  dns_type        = "non-proxied"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Webhook Handler"
    "gethomepage.dev/description"  = "Webhook relay"
    "gethomepage.dev/icon"         = "webhook.png"
    "gethomepage.dev/group"        = "Automation"
    "gethomepage.dev/pod-selector" = ""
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
      name      = "webhook-handler-secrets"
      namespace = "webhook-handler"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "webhook-handler-secrets"
      }
      dataFrom = [{
        extract = {
          key = "webhook-handler"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.webhook-handler]
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z
