# =============================================================================
# GitGuardian open secret incidents -> Pushgateway (2026-12-10)
# =============================================================================
# Every hour, lists GitGuardian's open secret incidents for Viktor's
# GitHub repos and PUTs one gitguardian_incident_open{incident_id} series per
# incident. GitGuardianIncidentOpen (alert_rules/gitguardian.yaml) hands each
# one to the alert fixer, which ignores, resolves or escalates it through the
# GitGuardian API. GitGuardianPollStale fires when no run has pushed for 3
# hours.
#
# Hourly since 2026-12-28 (was every 15 minutes, 96 pods a day; Viktor's
# etcd and disk write cut, docs/plans/2026-12-27-iops-ci-programme.md).
# GitGuardian e-mails Viktor about a new incident itself, so the poll only
# feeds the alert fixer, and an hour's delay there costs nothing.
#
# The token is a free-plan personal access token (incidents:read,
# incidents:write), Vault secret/gitguardian property api_token. One attempt
# per run, no retries: a 401, 403 or 429 fails the job and the next run tries
# again in an hour. Runbook: docs/runbooks/gitguardian.md.
#
# job-runtime has python3 baked in; the script is ConfigMap-mounted
# (tests: python3 gitguardian_test.py).
# =============================================================================

resource "kubernetes_config_map" "gitguardian_script" {
  metadata {
    name      = "gitguardian-script"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
  }
  data = {
    "gitguardian.py" = file("${path.module}/gitguardian.py")
  }
}

resource "kubernetes_cron_job_v1" "gitguardian" {
  metadata {
    name      = "gitguardian"
    namespace = kubernetes_namespace.monitoring.metadata[0].name
    labels = {
      app  = "gitguardian"
      tier = var.tier
    }
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    successful_jobs_history_limit = 1
    schedule                      = "23 * * * *"
    timezone                      = "Etc/UTC"
    starting_deadline_seconds     = 300
    job_template {
      metadata {}
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 3600
        template {
          metadata {
            labels = {
              app = "gitguardian"
            }
            annotations = {
              "dependency.kyverno.io/wait-for" = "prometheus-prometheus-pushgateway.monitoring:9091"
            }
          }
          spec {
            priority_class_name = var.restart_group.class
            restart_policy      = "Never"
            container {
              name    = "gitguardian"
              image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["python3", "/scripts/gitguardian.py"]
              env {
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "GITGUARDIAN_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "gitguardian"
                    key  = "GITGUARDIAN_TOKEN"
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
                  memory = "128Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.gitguardian_script.metadata[0].name
              }
            }
            dns_config {
              option {
                name  = "ndots"
                value = "2"
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config]
  }
}
