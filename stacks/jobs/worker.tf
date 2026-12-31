# Background work for Jobs (main.tf): one pg-boss worker from the app image,
# modelled on Basket's (stacks/basket worker.tf). It polls Mailboxes and Job
# Sources on pg-boss schedules kept in the app's database, drafts replies
# through claude-agent-service (calls of up to 15 minutes) and parses pay
# survey PDFs, so the web pod keeps its connections for requests. No CronJob:
# turning a Source off is a row change in the app, not an apply here.
#
# Postgres connections (role jobs, connection_limit 10, stacks/dbaas):
#   web pod 5 (pool 4 + 1 LISTEN), migrate init container 1   = 6
#   worker JOB_POOL_MAX 3 (pg-boss and Drizzle share it)       = 3
#   every process at once                                     = 9
# Both Deployments use Recreate, so a rollout never holds two of either.
#
# The legacy import (plan research R8) runs inside this pod with kubectl exec
# at build step 16, so there is no Job resource for it.

locals {
  worker_labels = { app = "jobs-worker" }
  # The module's error-reports Secret, which the worker reads too.
  errors_secret = "jobs-errors"
}

resource "kubernetes_deployment_v1" "worker" {
  # CI owns rollouts, and the first apply may run before the image exists;
  # waiting would taint the Deployment.
  wait_for_rollout = false

  metadata {
    name      = "jobs-worker"
    namespace = module.app.namespace
    labels    = local.worker_labels
    annotations = {
      # Not jobs-db-creds: the password file is read on every new
      # connection, so a Vault rotation needs no restart.
      "secret.reloader.stakater.com/reload" = "${local.app_secret},${local.errors_secret},${local.telemetry_secret}"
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
          name  = "worker"
          image = "ghcr.io/viktorbarzin/jobs:${var.image_tag}"
          # The image's entrypoint is bun, in /app, as for the module's
          # migrate init container.
          args = ["entrypoints/worker.js"]

          dynamic "env" {
            for_each = concat([
              { name = "DATABASE_URL", value = module.app.database_url },
              { name = "DATABASE_PASSWORD_FILE", value = "/secrets/db/password" },
              { name = "NODE_ENV", value = "production" },
              # The Digest's links; the worker refuses to start without it.
              { name = "PUBLIC_ORIGINS", value = join(",", module.app.public_origins) },
              # The worker's share of the connection budget above.
              { name = "JOB_POOL_MAX", value = "3" },
            ], local.extra_env)
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          # Every app_secret_env key, from the module's jobs-secrets.
          dynamic "env" {
            for_each = sort(keys(local.app_secret_env))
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
          # The telemetry Write key, as the web pod (telemetry.tf).
          dynamic "env" {
            for_each = local.telemetry_secret_env
            content {
              name = env.value.name
              value_from {
                secret_key_ref {
                  name     = env.value.secret
                  key      = env.value.key
                  optional = true
                }
              }
            }
          }
          # Server error reports to GlitchTip jobs-server, as the web pod.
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

          # Parsing survey PDFs (unpdf) is the largest use.
          resources {
            requests = { cpu = "50m", memory = "256Mi" }
            limits   = { memory = "768Mi" }
          }
        }

        volume {
          name = "db-password"
          secret {
            secret_name  = "jobs-db-creds"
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

  depends_on = [module.app, kubernetes_manifest.telemetry]
}
