# The Stockfish worker for Chess Coach (main.tf): Python, from its own image
# ghcr.io/viktorbarzin/chess-coach-engine (engine/ in the app repo), modelled
# on the Reels worker (stacks/reels main.tf). It claims engine_job rows from the
# app's database with FOR UPDATE SKIP LOCKED, writes evaluations in one
# transaction with the job's status and sends NOTIFY engine_done; the jobs pod
# (jobs.tf) derives Mistakes from them. Contract: contract/README.md in the
# app repo.
#
# ENGINE_PROCESSES=4 runs 4 single-thread Stockfish processes, one Game each.
# A node-limited search on one thread gives the same result every run, so
# Analyses are repeatable and tests exact (research R2). Each process holds
# one Postgres connection and the heartbeat and sweep loop one more: 5 of the
# role's 20 (budget in jobs.tf).

locals {
  engine_labels = { app = "chess-coach-engine" }
}

resource "kubernetes_deployment_v1" "engine" {
  # CI owns rollouts; the first apply comes before the first engine image.
  wait_for_rollout = false

  metadata {
    name      = "chess-coach-engine"
    namespace = module.app.namespace
    labels    = local.engine_labels
    annotations = {
      # Not chess-coach-db-creds: the worker reads the password file on every
      # new connection, so the weekly rotation needs no restart.
      "secret.reloader.stakater.com/reload" = local.errors_secret
    }
  }

  spec {
    replicas = local.replicas
    # One worker. Its jobs survive a restart (a job with no heartbeat for
    # 2 minutes is queued again), but a rollout must not run 8 Stockfish
    # processes on the 4 cores it requests.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.engine_labels
    }
    template {
      metadata {
        labels = local.engine_labels
      }
      spec {
        priority_class_name = local.rg.class
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
        }

        # A Game in progress is dropped and claimed again after the restart;
        # 30 s lets the worker hand its jobs back cleanly.
        termination_grace_period_seconds = 30

        container {
          name  = "engine"
          image = "ghcr.io/viktorbarzin/chess-coach-engine:${var.image_tag}"

          env {
            name  = "DATABASE_URL"
            value = module.app.database_url
          }
          env {
            name  = "DATABASE_PASSWORD_FILE"
            value = "/secrets/db/password"
          }
          env {
            name  = "ENGINE_PROCESSES"
            value = "4"
          }
          # A job that fails twice is logged at ERROR (spec 001,
          # queue.gives-up), which reaches GlitchTip chess-coach-server
          # through this DSN, as for the web and jobs pods.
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

          # Four Stockfish processes, one core each when busy. The request is
          # 1 CPU, not 4: the aux tier quota allows 2 CPU of requests for the
          # namespace, and the engine sits idle between imports. With no CPU
          # limit on this cluster the processes use spare cores, and as
          # background work they give way to user-facing pods.
          resources {
            requests = { cpu = "1", memory = "1Gi" }
            limits   = { memory = "2Gi" }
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
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      metadata[0].labels["tier"], # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [module.app]
}
