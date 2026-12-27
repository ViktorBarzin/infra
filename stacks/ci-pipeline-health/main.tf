# ci-pipeline-health — daily sweep of the off-infra CI chain (ADR-0002).
#
# Viktor's standing instruction (2026-06-12): monitor the pipelines closely
# during/after the off-infra builds migration (PRD infra#10). Deterministic
# shell sweep (files/sweep.sh) on the claude-agent-service image: GitHub
# Actions failures/stuck runs across owned repos, Woodpecker pipeline
# failures, GHA free-tier minutes burn. Healthy => one quiet Slack line;
# issues => Slack alert + a comment on infra#10.
#
# Runs IN-CLUSTER (not a claude.ai cloud routine) because Vault and the
# Woodpecker token are LAN-only — cloud agents can't reach them.
#
# First apply rode the DIFF_BASE fix (pipeline-128 merge-commit detection bug).
#
# A second CronJob, infra-ci-status (bottom of this file), checks every 30
# minutes whether canonical infra CI (Woodpecker repo 82) is applying; alert
# InfraCIRed, runbook docs/runbooks/infra-ci-red.md.

variable "schedule" {
  type = string
  # 07:30 UTC = 08:30 London in summer (07:30 in winter — acceptable drift,
  # CronJob schedules are UTC-only).
  default = "30 7 * * *"
}

# :latest + Always per the owned-app CronJob convention. NOTE: the registry
# no longer holds the sha tag the other claude-agent-service CronJobs pin
# (2fd7670d) — they survive on node image caches only. When issue infra#19
# migrates claude-agent-service to ghcr, repoint this image too.
variable "image_tag" {
  type    = string
  default = "latest"
}

locals {
  namespace = "ci-pipeline-health"
  image     = "ghcr.io/viktorbarzin/claude-agent-service:${var.image_tag}"
  labels = {
    app = "ci-pipeline-health"
  }
}

resource "kubernetes_namespace" "ci_pipeline_health" {
  metadata {
    name = local.namespace
    labels = {
      tier            = local.tiers.aux
      "restart-group" = "3-nice-to-have"
    }
  }
}

# github_pat (NOT the ghcr_pull_token alias): the sweep reads Actions runs +
# billing on PRIVATE mirrors, which a future scoped read:packages rotation of
# the alias could not do. Blast radius = this single-CronJob namespace.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "ci-pipeline-health-creds"
      namespace = kubernetes_namespace.ci_pipeline_health.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "ci-pipeline-health-creds"
      }
      data = [
        {
          secretKey = "GITHUB_PAT"
          remoteRef = { key = "viktor", property = "github_pat" }
        },
        {
          secretKey = "WOODPECKER_API_TOKEN"
          remoteRef = { key = "ci/global", property = "woodpecker_api_token" }
        },
        {
          secretKey = "SLACK_WEBHOOK"
          remoteRef = { key = "ci/global", property = "slack_webhook" }
        },
        {
          # Mirror-drift guard (infra#43). Reads repo + push_mirror inventory
          # from Forgejo; needs no write scope.
          secretKey = "FORGEJO_TOKEN"
          remoteRef = { key = "ci/global", property = "forgejo_repo_token" }
        },
        {
          # Forward-auth authorization assertion (infra#53, story 18). Only
          # reads groups and POSTs to the policy-test endpoint, which evaluates
          # without changing anything.
          secretKey = "AUTHENTIK_TOKEN"
          remoteRef = { key = "authentik", property = "tf_api_token" }
        },
      ]
    }
  }
}

resource "kubernetes_config_map" "sweep_script" {
  metadata {
    name      = "ci-pipeline-health-sweep"
    namespace = kubernetes_namespace.ci_pipeline_health.metadata[0].name
  }
  data = {
    "sweep.sh" = file("${path.module}/files/sweep.sh")
  }
}

resource "kubernetes_cron_job_v1" "sweep" {
  metadata {
    name      = "ci-pipeline-health"
    namespace = kubernetes_namespace.ci_pipeline_health.metadata[0].name
    labels    = local.labels
  }
  spec {
    schedule                      = var.schedule
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = local.labels
      }
      spec {
        backoff_limit              = 1
        active_deadline_seconds    = 600
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = local.labels
          }
          spec {
            restart_policy = "Never"
            image_pull_secrets {
              name = "registry-credentials"
            }
            container {
              name              = "sweep"
              image             = local.image
              image_pull_policy = "Always"
              command           = ["/bin/sh", "/scripts/sweep.sh"]
              env_from {
                secret_ref {
                  name = "ci-pipeline-health-creds"
                }
              }
              volume_mount {
                name       = "sweep-script"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
            }
            volume {
              name = "sweep-script"
              config_map {
                name = kubernetes_config_map.sweep_script.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

# infra-ci-status: every 30 minutes, are infra's Scheduled runs (ADR-0064,
# cron ci-scheduled on Woodpecker repo 1) applying? Pushes infra_ci_red_streak,
# infra_ci_last_success_timestamp_seconds, infra_ci_last_finished_timestamp_seconds
# and a heartbeat to the Pushgateway. Alerts InfraCIRed,
# InfraCIScheduledRunMissing and InfraCIStatusStale
# (stacks/monitoring/modules/monitoring/alert_rules/infra-ci.yaml) read them. Added after 2026-11-26, when every repo-82 pipeline
# ended `error` at lint time for a day and no alert fired. Woodpecker's own
# /metrics is not enabled here (404), and its counters carry no timestamp.
# job-runtime has python3; tests: python3 files/infra_ci_status_test.py
resource "kubernetes_config_map" "infra_ci_status_script" {
  metadata {
    name      = "infra-ci-status"
    namespace = kubernetes_namespace.ci_pipeline_health.metadata[0].name
  }
  data = {
    "infra_ci_status.py" = file("${path.module}/files/infra_ci_status.py")
  }
}

resource "kubernetes_cron_job_v1" "infra_ci_status" {
  metadata {
    name      = "infra-ci-status"
    namespace = kubernetes_namespace.ci_pipeline_health.metadata[0].name
    labels = {
      app = "infra-ci-status"
    }
  }
  spec {
    # Every 30 minutes since 2026-12-05: InfraCIRed waits 1 h anyway.
    schedule                      = "*/30 * * * *"
    timezone                      = "Etc/UTC"
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 300
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = {
          app = "infra-ci-status"
        }
      }
      spec {
        # One attempt: the next run is 10 minutes away, and a run that keeps
        # failing shows up as InfraCIStatusStale.
        backoff_limit              = 0
        active_deadline_seconds    = 300
        ttl_seconds_after_finished = 3600
        template {
          metadata {
            labels = {
              app = "infra-ci-status"
            }
          }
          spec {
            restart_policy = "Never"
            container {
              name              = "infra-ci-status"
              image             = "ghcr.io/viktorbarzin/job-runtime:latest"
              image_pull_policy = "Always"
              command           = ["python3", "/scripts/infra_ci_status.py"]
              env {
                name = "WOODPECKER_API_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "ci-pipeline-health-creds"
                    key  = "WOODPECKER_API_TOKEN"
                  }
                }
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "64Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.infra_ci_status_script.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.external_secret]
}
