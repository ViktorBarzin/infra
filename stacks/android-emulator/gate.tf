# On-demand lifecycle: the emulator scales to ZERO when idle and wakes on
# visit, and also sleeps when a labelled pod waits for its GPU seat (below). The gate (tiny stdlib-python HTTP server) owns `/` on both emulator
# hostnames — it scales the deployment up and hands the browser to noVNC once
# ready; agents use GET /wake + /status. The idle sleeper, a Loop in the
# emulator pod (main.tf), scales back to zero after 1h with no user activity. Decision: Viktor 2026-06-12 —
# dev-only usage, and an always-on GPU emulator would permanently hold T4
# VRAM that the LLM jobs need.

resource "kubernetes_service_account" "gate" {
  metadata {
    name      = "android-emulator-gate"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
}

resource "kubernetes_role" "gate" {
  metadata {
    name      = "android-emulator-gate"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["deployments"]
    resource_names = ["android-emulator"]
    verbs          = ["get", "patch"]
  }
}

resource "kubernetes_role_binding" "gate" {
  metadata {
    name      = "android-emulator-gate"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.gate.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.gate.metadata[0].name
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
}

# The tv deploy puts the emulator to sleep before it rolls the
# Transcoder, whose surge pod needs the 800 gpumem the emulator holds on
# k8s-node1 (Viktor, 2026-10-17; tv repo .woodpecker/deploy.yml, infra
# stacks/tv/main.tf GPU seat note). It scales down the same way the idle
# sleeper does, a replicas patch on the named Deployment, and waits for the pod
# to leave. It does not wake the emulator again; the gate does that on the next
# visit. Before that it asks the gate's GET /claim (plain HTTP to the gate's
# Service, no RBAC) and waits up to 20 min while someone holds a presence
# claim on the emulator.
#
# tv's pipeline steps run as ci-deploy-tv in namespace woodpecker
# (stacks/woodpecker/repo-accounts.tf). Until 2026-11-15 they ran as
# `default`, which was cluster-admin.
resource "kubernetes_role" "deploy_yield" {
  metadata {
    name      = "tv-deploy-yield"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["deployments"]
    resource_names = ["android-emulator"]
    verbs          = ["get", "patch"]
  }
  # `kubectl get pods -l app=android-emulator` lists, and list cannot be
  # limited by name.
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list"]
  }
}

resource "kubernetes_role_binding" "deploy_yield" {
  metadata {
    name      = "tv-deploy-yield"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role.deploy_yield.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = "ci-deploy-tv"
    namespace = "woodpecker"
  }
}

# The gate also watches for a pod that waits Pending for the GPU seat the
# emulator holds, and puts the emulator to sleep when it finds one (gate.py,
# yield_loop). The pods it watches carry the label
# android-emulator-yields-to=gpu-seat; today that is the tv Transcoder
# (tv-transcoder), whose surge pod needs a second 1600 gpumem on
# k8s-node1 while a release rolls it (stacks/tv/typescript.tf). A pod that
# still waits after YIELD_LIMIT_SECONDS stops holding the emulator asleep.
# Reloader and Terraform roll the Transcoder too, and only this watcher
# sees those. Reading pods there needs list on pods
# in that namespace, and nothing more.
# The Role that lets the gate list those pods lives in stacks/tv
# (emulator-yield.tf), next to the namespace it is created in.

# The #alerts incoming webhook the gate posts its claim waits to (the same URL
# Alertmanager posts with, projected the way stacks/tv/watcher.tf does for
# tv-guard-secrets).
resource "kubernetes_manifest" "gate_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "android-emulator-gate"
      namespace = kubernetes_namespace.android-emulator.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "android-emulator-gate"
      }
      data = [
        {
          secretKey = "slack_webhook"
          remoteRef = {
            key      = "viktor"
            property = "alertmanager_slack_api_url"
          }
        },
      ]
    }
  }
}

resource "kubernetes_config_map" "gate" {
  metadata {
    name      = "android-emulator-gate"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  data = {
    "gate.py" = file("${path.module}/gate.py")
  }
}

resource "kubernetes_deployment" "gate" {
  metadata {
    name      = "android-emulator-gate"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
    labels = {
      app = "android-emulator-gate"
    }
    # Restarts the gate when the webhook Secret changes.
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  # The webhook Secret is created by this ExternalSecret; the gate reads it
  # at start.
  depends_on = [kubernetes_manifest.gate_secrets]
  spec {
    replicas = 1
    selector {
      match_labels = { app = "android-emulator-gate" }
    }
    template {
      metadata {
        labels = { app = "android-emulator-gate" }
        annotations = {
          "checksum/gate" = sha1(file("${path.module}/gate.py"))
        }
      }
      spec {
        priority_class_name  = local.rg.class
        service_account_name = kubernetes_service_account.gate.metadata[0].name
        container {
          name    = "gate"
          image   = "library/python:3.15.3-alpine"
          command = ["python", "/app/gate.py"]
          env {
            name  = "NAMESPACE"
            value = kubernetes_namespace.android-emulator.metadata[0].name
          }
          env {
            name  = "DEPLOYMENT"
            value = "android-emulator"
          }
          # Pods the emulator gives its GPU seat to (see the yield-watch Role
          # in stacks/tv/emulator-yield.tf). A comma-separated list; a
          # namespace the gate cannot read is skipped.
          env {
            name  = "YIELD_NAMESPACE"
            value = "tv"
          }
          env {
            name  = "YIELD_SELECTOR"
            value = "android-emulator-yields-to=gpu-seat"
          }
          # One pod keeps the emulator asleep for at most 15 min; past that it
          # is short of more than the emulator's 800 gpumem (Viktor,
          # 2026-10-18).
          env {
            name  = "YIELD_LIMIT_SECONDS"
            value = "900"
          }
          # An active presence claim on the emulator (service:android-emulator,
          # or the older infra:android-emulator) holds off the yield-sleep for
          # at most 8 min, and the gate posts to #alerts when it starts
          # waiting and when it stops (Viktor, 2026-11-02). The claims live in
          # Dolt (stacks/beads-server); the tv deploy pipeline asks the same
          # question through GET /claim and waits 20 min itself. 8 min, not
          # 20, keeps the wait inside the 10 min a Terraform apply waits for a
          # Transcoder rollout, so an apply that lands while someone holds the
          # claim still finishes green (Viktor, 2026-11-03).
          env {
            name  = "CLAIM_WAIT_SECONDS"
            value = "480"
          }
          env {
            name = "SLACK_WEBHOOK"
            value_from {
              secret_key_ref {
                name     = "android-emulator-gate"
                key      = "slack_webhook"
                optional = true
              }
            }
          }
          port {
            container_port = 8080
          }
          volume_mount {
            name       = "app"
            mount_path = "/app"
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
          # Readiness only asks whether the server answers (/readyz). The
          # gate runs one replica, so putting the watcher state here would
          # empty the Service and stop human visits and agent /wake calls
          # for up to a minute before the liveness restart below.
          readiness_probe {
            http_get {
              path = "/readyz"
              port = 8080
            }
            period_seconds = 10
          }
          # /healthz fails when the yield watcher thread has died or stopped
          # finishing passes; restarting the gate starts a new one.
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            period_seconds    = 10
            failure_threshold = 6
          }
        }
        volume {
          name = "app"
          config_map {
            name = kubernetes_config_map.gate.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      metadata[0].labels["tier"],                                                              # stamped by Kyverno sync-tier-label-from-namespace
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "gate" {
  metadata {
    name      = "android-emulator-gate"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  spec {
    selector = {
      app = "android-emulator-gate"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 8080
    }
  }
}
