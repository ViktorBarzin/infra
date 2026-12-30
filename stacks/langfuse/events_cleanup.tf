# Langfuse writes every ingested batch to the bucket's events/ prefix and never
# deletes it. The worker loads each file into ClickHouse within minutes, so a
# file older than a week is only a copy. This job deletes those files daily,
# so the 20 GiB quota (stacks/garage local.app_buckets) never fills and blocks
# the intake. The bucket is also left out of the nightly Garage backup
# (backup = false there): the Session store is the lasting record (ADR-0057).
resource "kubernetes_cron_job_v1" "events_cleanup" {
  metadata {
    name      = "langfuse-events-cleanup"
    namespace = kubernetes_namespace.langfuse.metadata[0].name
  }
  spec {
    schedule                      = "40 3 * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit = 1
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            container {
              name  = "rclone"
              image = "docker.io/rclone/rclone:1.76.0@sha256:7cbeec24a44f206067597c0368be4de90ae19a64d5113c7d1938bd737a81e466"
              args  = ["delete", "garage:langfuse/events/", "--min-age", "7d", "-v"]
              env {
                name  = "RCLONE_CONFIG_GARAGE_TYPE"
                value = "s3"
              }
              env {
                name  = "RCLONE_CONFIG_GARAGE_PROVIDER"
                value = "Other"
              }
              env {
                name  = "RCLONE_CONFIG_GARAGE_ENDPOINT"
                value = "http://garage.garage.svc.cluster.local:3900"
              }
              env {
                name  = "RCLONE_CONFIG_GARAGE_REGION"
                value = "garage"
              }
              env {
                name = "RCLONE_CONFIG_GARAGE_ACCESS_KEY_ID"
                value_from {
                  secret_key_ref {
                    name = local.bucket_secret
                    key  = "S3_ACCESS_KEY_ID"
                  }
                }
              }
              env {
                name = "RCLONE_CONFIG_GARAGE_SECRET_ACCESS_KEY"
                value_from {
                  secret_key_ref {
                    name = local.bucket_secret
                    key  = "S3_SECRET_ACCESS_KEY"
                  }
                }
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
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [spec[0].job_template[0].spec[0].template[0].spec[0].dns_config] # KYVERNO_LIFECYCLE_V1
  }
  depends_on = [kubernetes_manifest.bucket_external_secret]
}
