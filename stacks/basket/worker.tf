# Background work for Basket (main.tf): one pg-boss worker from the app
# image, with the fetch sidecar beside it (basket specs/001-prices research
# R1 and R3, contracts/fetch-sidecar.md). Modelled on Wrongmove's worker
# (stacks/real-estate-crawler wrongmove-jobs.tf).
#
# The worker runs every Source's collection Runs on pg-boss schedules kept in
# the app's database, assigns Product types and reads Receipts through
# claude-agent-service, so no CronJob is needed: turning a Source off is a
# row change in the app, not an apply here.
#
# Postgres connections (role basket, connection_limit 10, stacks/dbaas):
#   web pod 5 (pool 4 + 1 LISTEN), migrate init container 1   = 6
#   worker JOB_POOL_MAX 3 (pg-boss and Drizzle share it)       = 3
#   every process at once                                     = 9
# Both Deployments use Recreate, so a rollout never holds two of either.
#
# The sidecar is a transport only: the worker sends it one request at a time
# and it sends exactly one upstream request with Chrome's TLS fingerprint
# (curl_cffi), never retrying. It listens on 127.0.0.1:8081, so nothing
# outside the pod reaches it and it needs no Service or NetworkPolicy.

variable "fetch_image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Tag of ghcr.io/viktorbarzin/basket-fetch used when the worker Deployment is (re)created. The running tag is set by the app's Woodpecker deploy (kubectl set image)."
}

locals {
  worker_labels = { app = "basket-worker" }
  # The module's error-reports Secret, which the worker reads too.
  errors_secret = "basket-errors"

  fetch_port = 8081
}

resource "kubernetes_deployment_v1" "worker" {
  # CI owns rollouts, and the first apply may run before the image exists;
  # waiting would taint the Deployment.
  wait_for_rollout = false

  metadata {
    name      = "basket-worker"
    namespace = module.app.namespace
    labels    = local.worker_labels
    annotations = {
      # Not basket-db-creds: the password file is read on every new
      # connection, so a Vault rotation needs no restart.
      "secret.reloader.stakater.com/reload" = "${local.app_secret},${local.bucket_secret},${local.errors_secret}"
    }
  }

  spec {
    # One worker: Recreate, so a rollout never runs two on the same queues.
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.worker_labels
    }

    template {
      metadata {
        labels = local.worker_labels
      }
      spec {
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
        }
        # On SIGTERM pg-boss stops taking jobs and waits for the running
        # handlers; a Run cut short is marked failed (abandoned) by the next
        # Run of its Source.
        termination_grace_period_seconds = 60

        container {
          name  = "worker"
          image = "ghcr.io/viktorbarzin/basket:${var.image_tag}"
          # The image's entrypoint is bun, in /app, as for the module's
          # migrate init container.
          args = ["entrypoints/worker.js"]

          port {
            name           = "metrics"
            container_port = 9090
          }

          dynamic "env" {
            for_each = concat([
              { name = "DATABASE_URL", value = module.app.database_url },
              { name = "DATABASE_PASSWORD_FILE", value = "/secrets/db/password" },
              { name = "NODE_ENV", value = "production" },
              # The worker's share of the connection budget above.
              { name = "JOB_POOL_MAX", value = "3" },
              # The sidecar in this pod: Tesco, Sainsbury's, Waitrose, M&S
              # and the Lidl leaflet PDFs.
              { name = "FETCH_SIDECAR_URL", value = "http://127.0.0.1:${local.fetch_port}" },
              # Ocado, through the shared Chrome. Its NetworkPolicy admits
              # this pod's label only (stacks/chrome-service main.tf).
              { name = "CHROME_CDP_URL", value = "http://chrome-service.chrome-service.svc.cluster.local:9222" },
              # No LONDON_PROXY_URL: a Source set to egress london ends
              # failed with egress_unavailable until that proxy exists
              # (research R5, a later change that needs Viktor's go).
            ], local.claude_env)
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          # The Claude caller token, from the module's basket-secrets.
          dynamic "env" {
            for_each = sort(keys(local.claude_secret_env))
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = local.app_secret
                  key  = env.value
                }
              }
            }
          }
          # The Bucket: gov ZIPs (kzp/), leaflet PDFs (leaflets/) and the
          # Receipt tiles it reads (receipts/).
          dynamic "env" {
            for_each = local.bucket_env
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = local.bucket_secret
                  key  = env.value
                }
              }
            }
          }
          # Server error reports to GlitchTip basket-server, as the web pod.
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = local.errors_secret
                key      = "SENTRY_DSN"
                optional = true
              }
            }
          }

          volume_mount {
            name       = "db-password"
            mount_path = "/secrets/db"
            read_only  = true
          }

          # The gov file is a ZIP of about 9,500 store CSVs, parsed in
          # streams; the first load assigns about 58,000 Products in batches
          # of 100. Raise the limit from measurements after the first loads.
          resources {
            requests = { cpu = "50m", memory = "256Mi" }
            limits   = { memory = "1Gi" }
          }
        }

        container {
          name  = "fetch"
          image = "ghcr.io/viktorbarzin/basket-fetch:${var.fetch_image_tag}"

          # The sidecar binds 127.0.0.1 only, which the kubelet's httpGet
          # probe (sent to the pod IP) cannot reach, so the probe runs inside
          # the container.
          liveness_probe {
            exec {
              command = ["python3", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:${local.fetch_port}/healthz', timeout=3)"]
            }
            initial_delay_seconds = 10
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          # Rendering a leaflet page with no text layer to a 1568 px JPEG
          # (pypdfium2) is the largest use.
          resources {
            requests = { cpu = "20m", memory = "64Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        volume {
          name = "db-password"
          secret {
            secret_name  = "basket-db-creds"
            default_mode = "0440"
            items {
              key  = "DB_PASSWORD"
              path = "password"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: moves with the app image
      spec[0].template[0].spec[0].container[1].image, # CI_SETS_IMAGE: basket-fetch, built from the same commit
      metadata[0].labels["tier"],                     # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [module.app, kubernetes_manifest.bucket]
}

# The Bucket: bucket basket on Garage, which stacks/garage makes
# (local.app_buckets, 20 GiB) and whose S3 settings and key it writes to
# Vault secret/garage-apps/basket. A rotated key reaches both pods within the
# refresh interval, and Reloader restarts them.
resource "kubernetes_manifest" "bucket" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.bucket_secret
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.bucket_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        for name in local.bucket_env : {
          secretKey = name
          remoteRef = { key = "garage-apps/basket", property = name }
        }
      ]
    }
  }
}

# The worker's /metrics: pg-boss queue and job series. The Source gauges the
# Basket alert group reads come from the web pod (module Service). The
# module's NetworkPolicy selects only the web pods, so Prometheus reaches
# this port.
resource "kubernetes_service_v1" "worker_metrics" {
  metadata {
    name      = "basket-worker-metrics"
    namespace = module.app.namespace
    labels    = local.worker_labels
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9090"
    }
  }
  spec {
    type     = "ClusterIP"
    selector = local.worker_labels
    port {
      name        = "metrics"
      port        = 9090
      target_port = 9090
    }
  }
}
