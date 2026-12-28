variable "tls_secret_name" {
  type      = string
  sensitive = true
}

resource "kubernetes_namespace" "interview-prep-app" {
  metadata {
    name = "interview-prep-app"
    labels = {
      "istio-injection" : "disabled"
      tier            = local.tiers.aux
      "restart-group" = "3-nice-to-have"
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_deployment" "interview-prep-app" {
  metadata {
    name      = "interview-prep-app"
    namespace = kubernetes_namespace.interview-prep-app.metadata[0].name
    labels = {
      app  = "interview-prep-app"
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 1
    strategy { type = "Recreate" }
    selector { match_labels = { app = "interview-prep-app" } }
    template {
      metadata {
        labels = { app = "interview-prep-app" }
      }
      spec {
        # ghcr-credentials Secret is cloned into this ns by the kyverno stack's
        # sync-ghcr-credentials ClusterPolicy (allowlist — see ghcr-credentials.tf).
        image_pull_secrets { name = "ghcr-credentials" }
        container {
          # The repo's GHA build ends by triggering infra's
          # .woodpecker/first-party-deploy.yml, which sets the :<sha> tag
          # (CI_SETS_IMAGE below). This value, the build running on
          # 2026-10-12, is used only on a recreate.
          image             = "ghcr.io/viktorbarzin/interview-prep-app:4f3bd20f79015b7daa6dbc9230b1512110167990"
          image_pull_policy = "IfNotPresent"
          name              = "interview-prep-app"
          port { container_port = 80 } # Dockerfile EXPOSEs 80 (nginx)
          # Browser telemetry (telemetry.tf, infra ADR-0041): nginx serves the
          # write key at /api/telemetry. Optional, so the pod starts before
          # the Secret exists; without it the browser sends no events.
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
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                   # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }
}

resource "kubernetes_service" "interview-prep-app" {
  metadata {
    name      = "interview-prep-app"
    namespace = kubernetes_namespace.interview-prep-app.metadata[0].name
    labels    = { app = "interview-prep-app" }
  }
  spec {
    selector = { app = "interview-prep-app" }
    port {
      name        = "http"
      port        = 80
      target_port = 80
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied" # rides the wildcard CNAME; no record created (ADR-0021)
  namespace       = kubernetes_namespace.interview-prep-app.metadata[0].name
  name            = "interview-prep"     # → interview-prep.viktorbarzin.me
  service_name    = "interview-prep-app" # app/ns name differs from the ingress name
  tls_secret_name = var.tls_secret_name
  auth            = "required" # Authentik forward-auth gates every request
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Interview Prep"
    "gethomepage.dev/description"  = "Interview preparation PWA"
    "gethomepage.dev/icon"         = "mdi-school"
    "gethomepage.dev/group"        = "Productivity"
    "gethomepage.dev/pod-selector" = "app=interview-prep-app"
  }
}

# re-fire apply 2026-07-25: prior merge pipeline (832) was superseded by a
# following push before applying (infra CI HEAD~1/supersession gap, mem #5028).
