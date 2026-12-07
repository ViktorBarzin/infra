# Module to run some infra-specific things like updating the public ip
variable "nfs_server" { type = string }


# DISABLED WHILST USING CLOUDFLARE NS. Its four credentials were module
# variables read from Vault secret/platform; ADR-0046 removed them. To revive
# it, read them through an ExternalSecret and secret_key_ref, not a variable.
# resource "kubernetes_cron_job_v1" "update-public-ip" {
#   metadata {
#     name      = "update-public-ip"
#     namespace = "default"
#   }
#   spec {
#     schedule                      = "*/5 * * * *"
#     successful_jobs_history_limit = 1
#     failed_jobs_history_limit     = 1
#     concurrency_policy            = "Forbid"
#     job_template {
#       metadata {
#         name = "update-public-ip"
#       }
#       spec {
#         template {
#           metadata {
#             name = "update-public-ip"
#           }
#           spec {
#             priority_class_name = "system-cluster-critical"
#             container {
#               name    = "update-public-ip"
#               image   = "viktorbarzin/infra"
#               command = ["./infra_cli"]
#               args    = ["-use-case", "update-public-ip"]

#               env {
#                 name  = "GIT_USER"
#                 value = var.git_user
#               }
#               env {
#                 name  = "GIT_TOKEN"
#                 value = var.git_token
#               }
#               env {
#                 name  = "TECHNITIUM_USERNAME"
#                 value = var.technitium_username
#               }
#               env {
#                 name  = "TECHNITIUM_PASSWORD"
#                 value = var.technitium_password
#               }
#             }
#             restart_policy = "Never"
#             # service_account_name = "descheduler-sa"
#             # volume {
#             #   name = "policy-volume"
#             #   config_map {
#             #     name = "policy-configmap"
#             #   }
#             # }
#           }
#         }
#       }
#     }
#   }
# }

module "nfs_etcd_backup_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "infra-etcd-backup-host"
  namespace          = "default"
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/etcd-backup"
  storage_class_name = "nfs-pve"
}

# # backup etcd
#
# Daily since 2026-09-08 (was "0 1 * * 0", weekly on Sunday). etcd runs as a
# single member, so a lost disk loses the cluster state, and a weekly snapshot
# put the recovery point up to 7 days back. Measured before the change: five
# snapshots on /srv/nfs/etcd-backup dated 2026-08-09 through 2026-09-06, one
# per week.
#
# docs/runbooks/restore-etcd.md already describes this job as daily, so the
# schedule now matches the runbook. Retention was and stays 30 days, set by the
# find -mtime +30 in the backup-manage container below.
#
# Cost of the change: ~30 snapshots retained instead of ~5, at 540-580 MB each,
# so /srv/nfs/etcd-backup grows from ~2.8 GB to ~17 GB. It had 861 GB free when
# this was measured. The extra write is ~570 MB/day against the ~24 GB/day that
# VM 200's disk already writes, so it does not move the IOPS picture.
resource "kubernetes_cron_job_v1" "backup-etcd" {
  metadata {
    name      = "backup-etcd"
    namespace = "default"
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    schedule = "0 1 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    concurrency_policy            = "Forbid"
    job_template {
      metadata {
        name = "backup-etcd"
      }
      spec {
        template {
          metadata {
            name = "backup-etcd"
          }
          spec {
            node_name           = "k8s-master"
            priority_class_name = "system-cluster-critical"
            host_network        = true
            dns_policy          = "ClusterFirstWithHostNet"
            init_container {
              name    = "backup-etcd"
              image   = "registry.k8s.io/etcd:3.7.4-0"
              command = ["etcdctl", "snapshot", "save", "/backup/etcd-snapshot-latest.db"]
              resources {
                requests = {
                  memory = "256Mi"
                  cpu    = "50m"
                }
                limits = {
                  memory = "512Mi"
                }
              }
              env {
                name  = "ETCDCTL_API"
                value = "3"
              }
              env {
                name  = "ETCDCTL_ENDPOINTS"
                value = "https://127.0.0.1:2379"
              }
              env {
                name  = "ETCDCTL_CACERT"
                value = "/etc/kubernetes/pki/etcd/ca.crt"
              }
              env {
                name  = "ETCDCTL_CERT"
                value = "/etc/kubernetes/pki/etcd/healthcheck-client.crt"
              }
              env {
                name  = "ETCDCTL_KEY"
                value = "/etc/kubernetes/pki/etcd/healthcheck-client.key"
              }
              volume_mount {
                mount_path = "/backup"
                name       = "backup"
              }
              volume_mount {
                mount_path = "/etc/kubernetes/pki/etcd"
                name       = "etcd-certs"
                read_only  = true
              }
            }
            container {
              name    = "backup-manage"
              image   = "busybox:1.38"
              command = ["/bin/sh", "-c"]
              args = [<<-EOT
                set -eu
                # Rename snapshot with timestamp
                TIMESTAMP=$(date +%Y%m%d-%H%M%S)
                mv /backup/etcd-snapshot-latest.db /backup/etcd-snapshot-$TIMESTAMP.db
                _out_bytes=$(stat -c%s /backup/etcd-snapshot-$TIMESTAMP.db 2>/dev/null || echo 0)
                echo "Backup done: etcd-snapshot-$TIMESTAMP.db ($${_out_bytes} bytes)"

                # Rotate — 30 day retention
                find /backup -type f -mtime +30 -name '*.db' -exec rm -- '{}' \;

                # Push metrics to Pushgateway
                wget -qO- --post-data "backup_output_bytes $${_out_bytes}
                backup_last_success_timestamp $(date +%s)
                " "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/backup-etcd" || true
              EOT
              ]
              volume_mount {
                mount_path = "/backup"
                name       = "backup"
              }
            }

            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_etcd_backup_host.claim_name
              }
            }
            volume {
              name = "etcd-certs"
              host_path {
                path = "/etc/kubernetes/pki/etcd"
                type = "DirectoryOrCreate"
              }
            }
            restart_policy = "Never"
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

# Weekly etcd defragmentation — prevents fragmentation buildup that causes slow requests
resource "kubernetes_cron_job_v1" "defrag-etcd" {
  metadata {
    name      = "defrag-etcd"
    namespace = "default"
  }
  spec {
    schedule                      = "0 3 * * 0"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    concurrency_policy            = "Forbid"
    job_template {
      metadata {
        name = "defrag-etcd"
      }
      spec {
        template {
          metadata {
            name = "defrag-etcd"
          }
          spec {
            node_name           = "k8s-master"
            priority_class_name = "system-cluster-critical"
            host_network        = true
            container {
              name    = "defrag-etcd"
              image   = "registry.k8s.io/etcd:3.7.4-0"
              command = ["etcdctl"]
              args    = ["--endpoints=https://127.0.0.1:2379", "--cacert=/etc/kubernetes/pki/etcd/ca.crt", "--cert=/etc/kubernetes/pki/etcd/healthcheck-client.crt", "--key=/etc/kubernetes/pki/etcd/healthcheck-client.key", "--command-timeout=60s", "defrag"]
              env {
                name  = "ETCDCTL_API"
                value = "3"
              }
              volume_mount {
                mount_path = "/etc/kubernetes/pki/etcd"
                name       = "etcd-certs"
                read_only  = true
              }
            }
            volume {
              name = "etcd-certs"
              host_path {
                path = "/etc/kubernetes/pki/etcd"
                type = "DirectoryOrCreate"
              }
            }
            restart_policy = "Never"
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

# Clean up evicted/failed pods cluster-wide, and reap finished CronJob pods.
#
# The Succeeded half was added 2026-09-06. 31 CronJobs across ~20 stacks carry no
# ttlSecondsAfterFinished, so their Completed pods sit at whatever
# successfulJobsHistoryLimit allows: 106 cluster-wide when this was written, led
# by descheduler (10), tripit (13) and monitoring (12).
#
# They hold no scheduler reservation. kube-state-metrics keeps publishing
# kube_pod_container_resource_requests for them until the pod object is GC'd, so
# the raw request sum read 151.6 GiB against the 134.4 GiB the scheduler actually
# holds. That 17.2 GiB of phantom is how a 54 GiB "unused memory" gap was read off
# a dashboard. ClusterCannotTolerateNonGpuNodeLoss already filters on pod phase
# for the same reason (2026-08-08, when it flapped for days and drove a real
# 4Gi->3Gi cut to prometheus chasing an unreal problem); this fixes the number at
# the source instead, and covers any CronJob added later without a TTL.
#
# The 1-hour floor keeps a just-finished job inspectable with `kubectl get pods`.
# Anything older is in Loki for 30 days regardless.
resource "kubernetes_cron_job_v1" "cleanup-failed-pods" {
  metadata {
    name      = "cleanup-failed-pods"
    namespace = "default"
  }
  spec {
    schedule                      = "17 * * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    concurrency_policy            = "Forbid"
    job_template {
      metadata {
        name = "cleanup-failed-pods"
      }
      spec {
        ttl_seconds_after_finished = 600
        # The run is a serial kubectl delete per pod, so it takes minutes rather
        # than seconds, and it talks to the apiserver throughout. On 2026-09-06 the
        # apiserver restarted mid-run (its own liveness probe, unrelated to this
        # job) and the pod sat in Error while the Job kept retrying. With
        # concurrency_policy Forbid, a run that never finishes silently cancels
        # every later schedule, so the deadline is what keeps the hourly cadence.
        active_deadline_seconds = 600
        template {
          metadata {
            name = "cleanup-failed-pods"
          }
          spec {
            service_account_name = kubernetes_service_account.cleanup_sa.metadata[0].name
            container {
              name  = "cleanup"
              image = "bitnami/kubectl:latest"
              command = ["/bin/sh", "-c", <<-EOT
                set -u
                kubectl delete pods -A --field-selector=status.phase=Failed --ignore-not-found

                # Succeeded pods older than an hour. finishedAt comes from the first
                # container status; a pod without one is skipped rather than guessed at.
                now=$(date +%s)
                kubectl get pods -A --field-selector=status.phase=Succeeded \
                  -o go-template='{{range .items}}{{.metadata.namespace}} {{.metadata.name}} {{if .status.containerStatuses}}{{with (index .status.containerStatuses 0).state.terminated}}{{.finishedAt}}{{end}}{{end}}{{"\n"}}{{end}}' \
                | while read -r ns name fin; do
                    [ -n "$fin" ] || continue
                    end=$(date -d "$fin" +%s 2>/dev/null) || continue
                    [ $((now - end)) -gt 3600 ] || continue
                    kubectl -n "$ns" delete pod "$name" --ignore-not-found
                  done
              EOT
              ]
            }
            restart_policy = "Never"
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

resource "kubernetes_service_account" "cleanup_sa" {
  metadata {
    name      = "failed-pod-cleanup"
    namespace = "default"
  }
}

resource "kubernetes_cluster_role" "cleanup_role" {
  metadata {
    name = "failed-pod-cleanup"
  }
  rule {
    api_groups = [""]
    resources  = ["pods"]
    verbs      = ["list", "delete"]
  }
}

resource "kubernetes_cluster_role_binding" "cleanup_binding" {
  metadata {
    name = "failed-pod-cleanup"
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = kubernetes_cluster_role.cleanup_role.metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account.cleanup_sa.metadata[0].name
    namespace = "default"
  }
}
