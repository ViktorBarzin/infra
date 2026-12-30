# On-demand lifecycle: the emulator scales to ZERO when idle and wakes on
# visit, and also sleeps when a labelled pod waits for its GPU seat (below). The gate (tiny stdlib-python HTTP server) owns `/` on both emulator
# hostnames — it scales the deployment up and hands the browser to noVNC once
# ready; agents use GET /wake + /status. The idle CronJob scales back to zero
# after ~1h with no adb/VNC connections. Decision: Viktor 2026-06-12 —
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
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["get", "list"]
  }
  rule {
    api_groups = [""]
    resources  = ["pods/exec"]
    verbs      = ["create"]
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

# Sleep side: once an hour, ask the emulator how long since it was actually
# USED — dumpsys power's last user-activity time (taps/keys/app-launches,
# including noVNC clicks) vs guest uptime. No activity for 1h → scale the
# deployment to zero (1h since 2026-12-06: while awake the emulator runs a
# nested VM on k8s-node1 that costs the host about 2-3 cores). This deliberately IGNORES open adb/noVNC connections:
# a forgotten adb transport (connect with no disconnect) stays ESTABLISHED
# forever, so the old connection-count check kept resetting and the emulator
# never slept (up 6+ days while idle ~5). Reads activity via `kubectl exec`
# (the SA has pods/exec) and scales down with a direct replicas patch on the
# named deployment — the SAME path the wake gate scales UP — so it needs only
# the existing `deployments` patch grant, NOT `deployments/scale` (which the
# SA lacks; the old `kubectl scale` here failed Forbidden). Stateless: no
# idle-counter annotation. Fail-safe: any read error → do NOT sleep.
resource "kubernetes_cron_job_v1" "idle_sleeper" {
  metadata {
    name      = "android-emulator-idle-sleeper"
    namespace = kubernetes_namespace.android-emulator.metadata[0].name
  }
  spec {
    schedule                      = "27 * * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 2
    job_template {
      metadata {}
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 3600
        template {
          metadata {}
          spec {
            priority_class_name  = local.rg.class
            service_account_name = kubernetes_service_account.gate.metadata[0].name
            restart_policy       = "Never"
            container {
              name    = "sleeper"
              image   = "bitnami/kubectl:latest@sha256:dcd171e373cc4d94003388f7f63aa95a67ec17aef68cdb65f122ee324d72da3f"
              command = ["/bin/bash", "-c"]
              args = [<<-EOT
                set -eu
                NS=android-emulator
                DEPLOY=android-emulator
                IDLE_LIMIT_SECONDS=3600    # 1h with no user activity -> sleep
                spec=$(kubectl -n $NS get deploy $DEPLOY -o jsonpath='{.spec.replicas}')
                [ "$spec" = "0" ] && { echo "already asleep"; exit 0; }
                pod=$(kubectl -n $NS get pods -l app=$DEPLOY --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
                [ -z "$pod" ] && { echo "no running pod (booting?) — not sleeping"; exit 0; }
                # How long since the emulator was actually used? Compare the last
                # user-activity time from dumpsys power (taps/keys/app-launches,
                # incl. noVNC clicks) with current guest uptime, both in ms on
                # the guest uptime clock. Capture first, then parse: NO pipefail
                # and no early `exit` in awk, so a streaming `dumpsys` can't
                # SIGPIPE the exec and trip set -e (that bug made every run die
                # 141 with no output). Fail-safe: a still-booting emulator (adb
                # not ready) yields empty values -> do NOT sleep.
                uptime_raw=$(kubectl -n $NS exec $pod -- adb shell cat /proc/uptime 2>/dev/null || true)
                dump=$(kubectl -n $NS exec $pod -- adb shell dumpsys power 2>/dev/null || true)
                uptime_ms=$(printf '%s' "$uptime_raw" | awk '{printf "%d", $1*1000}')
                last_ms=$(printf '%s' "$dump" | awk -F= '/mLastUserActivityTime\(excludingAttention\)/{v=$2} END{gsub(/[^0-9]/,"",v); print v}')
                if [ -z "$uptime_ms" ] || [ -z "$last_ms" ]; then
                  echo "could not read activity (emulator booting / adb not ready) — not sleeping"
                  exit 0
                fi
                idle_s=$(( (uptime_ms - last_ms) / 1000 ))
                echo "idle for $idle_s s (limit $IDLE_LIMIT_SECONDS s / 1h)"
                if [ "$idle_s" -ge "$IDLE_LIMIT_SECONDS" ]; then
                  echo "idle >= 1h with no user activity — scaling to zero"
                  kubectl -n $NS patch deploy $DEPLOY --type=merge -p '{"spec":{"replicas":0}}'
                else
                  echo "used within 1h — staying up"
                fi
              EOT
              ]
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
}
