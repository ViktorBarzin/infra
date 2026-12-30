variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Immich Rate: a phone web page where a person rates their own Immich photos
# with one drag (reject, or 1 to 5 stars). Each person uses an Immich API key
# of their own with user.read, asset.read, asset.view, asset.update,
# album.read, person.read, tag.read, tag.create and tag.asset (a reject is the
# Immich tag "Immich Rate/Rejected", because Immich 3.4 drops rating -1). Plan:
# docs/plans/2026-12-06-immich-rate-design.md.
#
# The app is our fork of immich-swipe (MIT), Forgejo viktor/immich-rate. It
# runs in the browser. nginx in the image serves the app and proxies /api/ to
# IMMICH_URL, so the browser never talks to Immich directly and needs no CORS.
#
# Keys: for the people in Vault secret/immich-rate user_keys (one
# "<Authentik email> <Immich API key>" per line), nginx adds their key to
# every /api/ request, chosen by the X-authentik-email header that forward
# auth sets; the page then opens without the sign-in form and the key never
# reaches the browser. Everyone else pastes their own key, which stays in
# that browser's localStorage. The header is trusted only because Traefik
# strips it from client requests and the NetworkPolicy below admits Traefik
# alone. To add a person: mint a key on their Immich account with the
# permissions above, append a line to user_keys; Reloader restarts the pod.
#
# Who may open it: the same groups that open Immich (Home Server Admins and
# Home Users). The host is also listed in stacks/authentik/forward-auth-apps.json;
# without that entry the domain catch-all admits Home Server Admins only.

locals {
  # Restart group of this stack's namespace (ADR-0066); its pods' PriorityClass comes from the same entry.
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "immich_rate" {
  metadata {
    name = "immich-rate"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_deployment" "immich_rate" {
  metadata {
    name      = "immich-rate"
    namespace = kubernetes_namespace.immich_rate.metadata[0].name
    labels = {
      app  = "immich-rate"
      tier = local.tiers.aux
    }
    annotations = {
      # nginx reads the keys file at start only
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    selector { match_labels = { app = "immich-rate" } }
    template {
      metadata {
        labels = { app = "immich-rate" }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          # The fork's GHA build ends with its Woodpecker deploy, which sets
          # ghcr.io/viktorbarzin/immich-rate:<sha8> (CI_SETS_IMAGE below).
          # This seed is the first build with server keys (2026-12-06), used only
          # when the Deployment is recreated.
          image             = "ghcr.io/viktorbarzin/immich-rate:586ab86e"
          image_pull_policy = "IfNotPresent"
          name              = "immich-rate"
          port { container_port = 80 }
          env {
            name  = "IMMICH_URL"
            value = "http://immich-server.immich.svc.cluster.local:2283"
          }
          # Shown on the sign-in form and used for "Open in Immich" links, so
          # people type only their API key.
          env {
            name  = "IMMICH_PUBLIC_URL"
            value = "https://immich.viktorbarzin.me"
          }
          env {
            name  = "IMMICH_RATE_USER_KEYS"
            value = "/etc/immich-rate/user-keys"
          }
          volume_mount {
            name       = "user-keys"
            mount_path = "/etc/immich-rate"
            read_only  = true
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 80
            }
            period_seconds = 10
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
        }
        volume {
          name = "user-keys"
          secret {
            secret_name = "immich-rate-user-keys"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_manifest" "user_keys" {
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "immich-rate-user-keys"
      namespace = kubernetes_namespace.immich_rate.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target          = { name = "immich-rate-user-keys" }
      data = [
        { secretKey = "user-keys", remoteRef = { key = "immich-rate", property = "user_keys" } },
      ]
    }
  }
}

# Only Traefik may reach the pod: nginx trusts X-authentik-email to pick a
# key, and only Traefik's forward auth guarantees that header.
resource "kubernetes_network_policy" "immich_rate" {
  metadata {
    name      = "immich-rate-ingress"
    namespace = kubernetes_namespace.immich_rate.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { app = "immich-rate" }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "traefik" }
        }
        pod_selector {
          match_labels = { "app.kubernetes.io/name" = "traefik" }
        }
      }
      ports {
        port     = "80"
        protocol = "TCP"
      }
    }
  }
}

resource "kubernetes_service" "immich_rate" {
  metadata {
    name      = "immich-rate"
    namespace = kubernetes_namespace.immich_rate.metadata[0].name
    labels    = { app = "immich-rate" }
  }
  spec {
    selector = { app = "immich-rate" }
    port {
      name        = "http"
      port        = 80
      target_port = 80
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied" # rides the wildcard CNAME (ADR-0021)
  namespace       = kubernetes_namespace.immich_rate.metadata[0].name
  name            = "immich-rate" # immich-rate.viktorbarzin.me
  service_name    = kubernetes_service.immich_rate.metadata[0].name
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "Home Users"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Immich Rate"
    "gethomepage.dev/description"  = "Rate your photos with one drag"
    "gethomepage.dev/icon"         = "mdi-star-half-full"
    "gethomepage.dev/group"        = "Media & Entertainment"
    "gethomepage.dev/pod-selector" = "app=immich-rate"
  }
}
