# Background work for Chess Coach (main.tf): one pg-boss process from the app
# image, as stacks/jobs worker.tf. It runs the chess.com import and Backfill
# (one `chesscom` queue with localConcurrency 1, so chess.com requests never
# overlap: spec 001 import.serial-requests), derive after each Analysis, the
# weekly Focus cron and account cleanup. Since spec 002 it also runs the
# monthly lichess puzzle import (streamed, so the 512Mi limit stays) and the
# every-minute reminder cron, which sends web pushes with the VAPID keys
# (push.tf). It takes no HTTP traffic; /metrics on 9090 is its only port.
#
# Egress to database.lichess.org and the browser push services needs nothing
# here: the jobs and web NetworkPolicies are Ingress-only, and the namespace's
# tier (4-aux) falls through to the Allow in stacks/calico
# wave1-egress-observe-tier34.
#
# Postgres connections (role chess_coach, connection_limit 20, stacks/dbaas):
#   web pod 5 (pool 4 + 1 LISTEN), migrate init container 1   = 6
#   jobs JOB_POOL_MAX 4 (pg-boss and Drizzle share it)         = 4
#   engine 5 (4 Stockfish workers + 1 heartbeat and sweep)     = 5
#   every process at once                                     = 15
# Every Deployment uses Recreate, so a rollout never holds two of one.

locals {
  jobs_labels = { app = "chess-coach-jobs" }
  # The module's error-reports Secret, which the jobs and engine pods read too.
  errors_secret = "chess-coach-errors"
  # The module's password Secret, written by ESO from Vault pg-chess-coach.
  db_secret = "chess-coach-db-creds"
}

resource "kubernetes_deployment_v1" "jobs" {
  # CI owns rollouts, and the first apply may run before the image exists;
  # waiting would taint the Deployment.
  wait_for_rollout = false

  metadata {
    name      = "chess-coach-jobs"
    namespace = module.app.namespace
    labels    = local.jobs_labels
    annotations = {
      # Not chess-coach-db-creds: the password file is read on every new
      # connection, so a Vault rotation needs no restart.
      "secret.reloader.stakater.com/reload" = join(",", [local.errors_secret, local.push_secret, local.lichess_secret])
    }
  }

  spec {
    # One process: Recreate, so a rollout never runs two crons or two
    # chess.com clients at once.
    replicas = local.replicas
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.jobs_labels
    }

    template {
      metadata {
        labels = local.jobs_labels
      }
      spec {
        priority_class_name = local.rg.class
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
        }
        # On SIGTERM pg-boss stops taking jobs and waits for the running
        # handlers.
        termination_grace_period_seconds = 75

        container {
          name  = "jobs"
          image = "ghcr.io/viktorbarzin/chess-coach:${var.image_tag}"
          # The image's entrypoint is bun, in /app, as for the module's
          # migrate init container.
          args = ["entrypoints/jobs.js"]

          port {
            name           = "metrics"
            container_port = 9090
          }

          dynamic "env" {
            for_each = [
              { name = "DATABASE_URL", value = module.app.database_url },
              { name = "DATABASE_PASSWORD_FILE", value = "/secrets/db/password" },
              { name = "NODE_ENV", value = "production" },
              # The jobs pod's share of the connection budget above.
              { name = "JOB_POOL_MAX", value = "4" },
              { name = "METRICS_PORT", value = "9090" },
            ]
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          # Server error reports to GlitchTip chess-coach-server, as the web pod.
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

          # Web push for reminders (push.tf). Not optional: the reminder
          # cron cannot send without them.
          dynamic "env" {
            for_each = ["VAPID_PUBLIC_KEY", "VAPID_PRIVATE_KEY", "VAPID_SUBJECT"]
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name     = local.push_secret
                  key      = env.value
                  optional = false
                }
              }
            }
          }

          # The lichess opening explorer token (lichess.tf). Optional: the
          # pod starts without it, and the app reports the explorer
          # unavailable until Viktor creates the dedicated lichess account
          # (chess-coach@viktorbarzin.me) and seeds secret/chess-coach
          # lichess_token. Reloader runs without --reload-on-create, so after
          # that first seeding the pod needs one restart (lichess.tf).
          env {
            name = "LICHESS_TOKEN"
            value_from {
              secret_key_ref {
                name     = local.lichess_secret
                key      = "LICHESS_TOKEN"
                optional = true
              }
            }
          }

          volume_mount {
            name       = "db-password"
            mount_path = "/secrets/db"
            read_only  = true
          }

          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        # The module's chess-coach-db-creds, mounted as a directory (no
        # subPath) so the kubelet refreshes the file when ESO writes a rotated
        # password.
        volume {
          name = "db-password"
          secret {
            secret_name  = local.db_secret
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
      metadata[0].labels["tier"],                     # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [module.app]
}

# For Prometheus: the kubernetes-service-endpoints job scrapes it with the same
# annotations as the module's own Service, so the jobs pod's chess_coach_*
# series (chess.com requests, queue state) are kept (allowlist in
# stacks/monitoring prometheus_chart_values.tpl).
resource "kubernetes_service_v1" "jobs" {
  metadata {
    name      = "chess-coach-jobs"
    namespace = module.app.namespace
    labels    = local.jobs_labels
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9090"
    }
  }

  spec {
    type     = "ClusterIP"
    selector = local.jobs_labels
    port {
      name        = "metrics"
      port        = 9090
      target_port = 9090
    }
  }
}

# /metrics only from Prometheus, as the module's NetworkPolicy does for the
# web pod (whose policy selects app = chess-coach only); the jobs pod takes no
# other traffic.
resource "kubernetes_network_policy_v1" "jobs" {
  metadata {
    name      = "chess-coach-jobs-ingress"
    namespace = module.app.namespace
  }
  spec {
    pod_selector {
      match_labels = local.jobs_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "monitoring"
          }
        }
      }
      ports {
        port     = "9090"
        protocol = "TCP"
      }
    }
  }
}
