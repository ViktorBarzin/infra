variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Immich Rate: a phone web page where a person rates their own Immich photos
# with one drag (reject, or 1 to 5 stars). Each person signs in with an Immich
# API key of their own with user.read, asset.read, asset.view, asset.update,
# album.read and person.read. Plan:
# docs/plans/2026-12-06-immich-rate-design.md.
#
# The app is our fork of immich-swipe (MIT), Forgejo viktor/immich-rate. It
# runs entirely in the browser: each person pastes their own Immich API key,
# which stays in that browser's localStorage. nginx in the image serves the
# app and proxies /api/ to IMMICH_URL, so the browser never talks to Immich
# directly and needs no CORS. Nothing in this namespace stores a key.
#
# Who may open it: the same groups that open Immich (Home Server Admins and
# Home Users). The host is also listed in stacks/authentik/forward-auth-apps.json;
# without that entry the domain catch-all admits Home Server Admins only.

resource "kubernetes_namespace" "immich_rate" {
  metadata {
    name = "immich-rate"
    labels = {
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

module "tls_secret" {
  source          = "../../modules/kubernetes/setup_tls_secret"
  namespace       = kubernetes_namespace.immich_rate.metadata[0].name
  tls_secret_name = var.tls_secret_name
}

resource "kubernetes_deployment" "immich_rate" {
  metadata {
    name      = "immich-rate"
    namespace = kubernetes_namespace.immich_rate.metadata[0].name
    labels = {
      app  = "immich-rate"
      tier = local.tiers.aux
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
        container {
          # The fork's GHA build ends with its Woodpecker deploy, which sets
          # ghcr.io/viktorbarzin/immich-rate:<sha8> (CI_SETS_IMAGE below).
          # This seed is the fork's first build (2026-12-06) and is used only
          # when the Deployment is recreated.
          image             = "ghcr.io/viktorbarzin/immich-rate:fc6f36eb"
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
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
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
