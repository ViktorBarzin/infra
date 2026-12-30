# =============================================================================
# chesscom-streak — keep Viktor's Chess.com activity streak alive while he is
# not playing, by solving the unrated Daily Puzzle once a day.
#
# Design: docs/plans/2026-08-08-chesscom-streak-automation.md
# Code:   ~/code/chesscom-streak (ghcr.io/viktorbarzin/chesscom-streak)
#
# How it works: the job connects over CDP to the shared cluster Chrome and
# attaches to its MASTER PERSISTENT PROFILE, where Viktor's chess.com session
# already lives (he logged in by hand via noVNC). It never logs in, so it never
# meets Cloudflare Turnstile. The solution comes from chess.com's own public
# api.chess.com/pub/puzzle, so no engine is involved and no rating moves.
#
# PREREQUISITE: the "chesscom-streak" namespace MUST be in the ghcr-credentials
# Kyverno allowlist (stacks/kyverno/modules/kyverno/ghcr-credentials.tf,
# local.ghcr_private_namespaces) or the image pull 401s.
# =============================================================================

locals {
  name = "chesscom-streak"
  # Terraform creates the CronJob with :latest. After that each build's
  # deploy (chesscom-streak .woodpecker/deploy.yml) sets its 8-char commit
  # tag (CI_SETS_IMAGE below), so a run starts from a pinned image that each
  # node pulls once.
  image = "ghcr.io/viktorbarzin/chesscom-streak:latest"

  labels = {
    app = local.name
  }
}

locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace_v1" "chesscom_streak" {
  metadata {
    name = local.name
    labels = merge({
      name = local.name
      # Tier 4-aux: a tiny, off-path scheduled job.
      tier = local.tiers.aux
      # Admits this namespace through chrome-service's CDP NetworkPolicy
      # (chrome-service-ws-ingress) — without it the CDP dial is dropped.
      "chrome-service.viktorbarzin.me/client" = "true"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# -----------------------------------------------------------------------------
# Daily run
# -----------------------------------------------------------------------------
# One run a day at 12:00 Europe/Sofia that retries inside a 4h window. The
# streak's day boundary is midnight account-local (Europe/Sofia, see the
# repo README), so 12:00-16:00 leaves the rest of the day as recovery room.
#
# After up to JITTER_SECONDS of random delay the run attempts the puzzle; a
# failed attempt (dead session, unproven solve, crash) is retried every
# RETRY_EVERY_SECONDS until one succeeds or the next would start more than
# RETRY_FOR_SECONDS after the first: attempts at about 12, 13, 14, 15 and 16
# o'clock, as the five hourly runs did until 2026-12-30. A success or a day
# already counted ends the run; when every attempt failed the run exits 1 and
# the Job fails. backoff_limit 0: the run owns its retries, and a pod retry
# after a final failure would only add attempts past the window.
resource "kubernetes_cron_job_v1" "solve" {
  metadata {
    name      = local.name
    namespace = kubernetes_namespace_v1.chesscom_streak.metadata[0].name
    labels    = local.labels
  }
  spec {
    schedule                      = "0 12 * * *"
    timezone                      = "Europe/Sofia"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    starting_deadline_seconds     = 600

    job_template {
      metadata {
        labels = local.labels
      }
      spec {
        backoff_limit = 0
        # Jitter (25 min) + 4h of retries + the last attempt: 5h bounds a hang.
        active_deadline_seconds    = 18000
        ttl_seconds_after_finished = 86400

        template {
          metadata {
            labels = local.labels
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"

            image_pull_secrets {
              name = "ghcr-credentials"
            }

            container {
              name  = "solve"
              image = local.image

              env {
                name  = "CDP_URL"
                value = "http://chrome-service.chrome-service.svc.cluster.local:9222"
              }
              env {
                name  = "CHESSCOM_USERNAME"
                value = "viktorbarzin"
              }
              # Runtime off-switch: set to anything but "true" and every run is a
              # no-op. Flip this when Viktor is back to playing daily.
              env {
                name  = "ENABLED"
                value = "true"
              }
              # Up to 25 minutes of spread before the first attempt, so the hit
              # is not on the exact hour.
              env {
                name  = "JITTER_SECONDS"
                value = "1500"
              }

              env {
                name  = "RETRY_FOR_SECONDS"
                value = "14400"
              }
              env {
                name  = "RETRY_EVERY_SECONDS"
                value = "3600"
              }
              resources {
                requests = {
                  cpu    = "25m"
                  memory = "96Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }

              security_context {
                allow_privilege_escalation = false
                run_as_non_root            = true
                # Numeric UID is required: with only `USER runner` in the image,
                # the kubelet cannot verify the user is non-root and refuses to
                # start the container.
                run_as_user = 10001
                capabilities {
                  drop = ["ALL"]
                }
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1: Kyverno injects dns_config on pod CREATE
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: chesscom-streak .woodpecker/deploy.yml
    ]
  }
}
