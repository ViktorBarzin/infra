# woodpecker-log-purge: nightly retention for pipelines and their step logs.
#
# Woodpecker has no log retention of its own (upstream issue #1068), so every
# pipeline and its log_entries rows stayed in the woodpecker database on
# pg-cluster-v18 from February on: 2.8 GB on 2026-12-26, 97% of the database,
# all of it copied by the nightly pg_dump. Viktor approved this policy on
# 2026-12-26: delete pipelines older than 30 days, always keeping each repo's
# newest 50, over every repo. Deleting a pipeline through the API deletes its
# workflows, steps and log rows (Woodpecker v3+).
#
# The work is upstream's `woodpecker-cli pipeline purge`; log-purge.sh loops it
# over the admin repo list (GET /api/repos) and pushes the result to the
# Pushgateway (job woodpecker-log-purge, alert WoodpeckerLogPurgeStale). The
# CLI binary comes from the official image through an init container, because
# the image has no curl or jq and job-runtime has no CLI.
#
# It talks to the in-cluster Service, not ci.viktorbarzin.me: the public
# ingress rate-limits, and a dry run from the devvm hit 429 after ~200 GETs.
#
# 20:00 UTC so the run ends long before the 00:00 UTC nightly dump chain. A
# normal night deletes a few hundred pipelines in minutes; the 3 h deadline is
# for a backlog, and whatever a cut-off run leaves the next night finishes.
# Postgres keeps the freed pages for reuse rather than shrinking the files, so
# the table's on-disk size stops growing while the dump shrinks at once.

locals {
  log_purge_labels = { app = "woodpecker-log-purge" }
}

resource "kubernetes_manifest" "log_purge_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "woodpecker-log-purge"
      namespace = kubernetes_namespace.woodpecker.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "woodpecker-log-purge"
      }
      data = [{
        # The admin user token: GET /api/repos (every repo) and deleting
        # another owner's pipelines both need admin. woodpecker_token is
        # deploy-scoped and cannot.
        secretKey = "WOODPECKER_TOKEN"
        remoteRef = { key = "ci/global", property = "woodpecker_api_token" }
      }]
    }
  }
}

resource "kubernetes_config_map" "log_purge" {
  metadata {
    name      = "woodpecker-log-purge"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
  }
  data = {
    "log-purge.sh" = file("${path.module}/log-purge.sh")
  }
}

resource "kubernetes_cron_job_v1" "log_purge" {
  metadata {
    name      = "woodpecker-log-purge"
    namespace = kubernetes_namespace.woodpecker.metadata[0].name
    labels    = local.log_purge_labels
  }
  spec {
    schedule                      = "0 20 * * *"
    timezone                      = "Etc/UTC"
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {
        labels = local.log_purge_labels
      }
      spec {
        # One attempt a night: a rerun would only redo the same deletes, and
        # a run that keeps failing ages WoodpeckerLogPurgeStale.
        backoff_limit              = 0
        active_deadline_seconds    = 10800
        ttl_seconds_after_finished = 86400
        template {
          metadata {
            labels = local.log_purge_labels
          }
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            init_container {
              name    = "cli"
              image   = "docker.io/woodpeckerci/woodpecker-cli:v3.19.0-alpine"
              command = ["cp", "/bin/woodpecker-cli", "/tools/woodpecker-cli"]
              volume_mount {
                name       = "tools"
                mount_path = "/tools"
              }
              # cp writes the ~40 MB binary into the emptyDir, and on cgroup v2
              # the dirty page cache is charged to this container's memcg. At
              # 32Mi the copy was OOMKilled on the 2026-12-28 and 12-29 runs
              # (KernelOOMKiller proc=cp). The pod already requests 64Mi for
              # the purge container, so matching it here costs nothing.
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
            container {
              name    = "purge"
              image   = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"
              command = ["/bin/sh", "/scripts/log-purge.sh"]
              env {
                name  = "WOODPECKER_SERVER"
                value = "http://woodpecker-server.woodpecker.svc.cluster.local"
              }
              env {
                name  = "WOODPECKER_DISABLE_UPDATE_CHECK"
                value = "true"
              }
              env {
                name  = "OLDER_THAN"
                value = "720h"
              }
              env {
                name  = "KEEP_MIN"
                value = "50"
              }
              env {
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "WOODPECKER_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "woodpecker-log-purge"
                    key  = "WOODPECKER_TOKEN"
                  }
                }
              }
              volume_mount {
                name       = "script"
                mount_path = "/scripts"
                read_only  = true
              }
              volume_mount {
                name       = "tools"
                mount_path = "/tools"
              }
              resources {
                requests = {
                  cpu    = "20m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
            }
            volume {
              name = "script"
              config_map {
                name = kubernetes_config_map.log_purge.metadata[0].name
              }
            }
            volume {
              name = "tools"
              empty_dir {}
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
  depends_on = [kubernetes_manifest.log_purge_external_secret]
}
