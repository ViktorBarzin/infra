# Module to run some infra-specific things like updating the public ip
variable "nfs_server" { type = string }
# The namespace's entry of local.restart_groups (root terragrunt.hcl): its
# restart-group label and its pods' PriorityClass.
variable "restart_group" {
  type = object({
    group          = string
    class          = string
    gpu_class      = string
    hub            = bool
    ns_labels      = map(string)
    ns_annotations = map(string)
  })
}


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
# schedule now matches the runbook. Retention was 30 days until 2026-12-28 and
# is 7 days since (Viktor): 30 days had grown to 74 files and 25 GB, and a
# restore uses the newest snapshot. Set by the find -mtime +6 in the
# backup-manage container below.
#
# The extra write of a daily snapshot (~150 MB gzip+age since 2026-12-26) is
# small against the ~24 GB/day that VM 200's disk already writes.
#
# Encrypted with age since 2026-12-26. The API server has no encryption
# provider, so every Secret, the Vault unseal key included, is plain text
# inside a snapshot, and the snapshots are copied to sda and the Synology.
# Each snapshot is now encrypted to the offline recipient that the
# terraform_state dump uses (state/age-recipient.txt; the identity is in
# Vaultwarden "sops age offline recovery key" and the emergency kit only).
# The plaintext lives only in a memory-backed emptyDir: it never reaches NFS,
# and writing it to k8s-master's disk would compete with etcd's own WAL.
# The plaintext etcd-snapshot-*.db files written before that day age out
# with the same 7-day rule.
#
# Compressed with gzip before age since the evening of 2026-12-26
# (etcd-snapshot-*.db.gz.age). Encrypted data does not compress, and the
# folder had reached 26 GB (72 snapshots of 440-500 MB), copied again to sda
# and the Synology. Measured on the 481,427,488-byte snapshot of 2026-12-26
# 09:47: busybox gzip writes 165,013,436 bytes in 30 s (this busybox ignores
# -1 to -9; both give that size). zstd -3 writes 135,933,959, but busybox has no zstd and the etcd
# image has neither, so it would be one more binary to fetch and pin here,
# and every restore host would need zstd where gzip is always present.
locals {
  # Same pin as state_dump_age_* in stacks/dbaas and devvm_age_version in
  # playbooks/devvm.yml. age 1.3 or later reads age1pq recipients.
  etcd_backup_age_version   = "1.4.0"
  etcd_backup_age_sha256    = "63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd"
  etcd_backup_age_recipient = trimspace(file("${path.module}/../../../../state/age-recipient.txt"))
}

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
            # Fetched before the snapshot, so a failed download costs etcd nothing.
            init_container {
              name  = "age"
              image = "docker.io/library/alpine:3.25"
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                cd /scratch
                wget -qO age.tgz "https://github.com/FiloSottile/age/releases/download/v${local.etcd_backup_age_version}/age-v${local.etcd_backup_age_version}-linux-amd64.tar.gz"
                echo "${local.etcd_backup_age_sha256}  age.tgz" | sha256sum -c -
                tar -xzf age.tgz age/age
                rm age.tgz
              EOT
              ]
              volume_mount {
                mount_path = "/scratch"
                name       = "scratch"
              }
            }
            init_container {
              name    = "backup-etcd"
              image   = "registry.k8s.io/etcd:3.7.5-0"
              command = ["etcdctl", "snapshot", "save", "/scratch/etcd-snapshot.db"]
              # The snapshot's tmpfs pages are charged to this container, so the
              # limit covers the scratch volume's 2Gi cap plus etcdctl itself.
              resources {
                requests = {
                  memory = "768Mi"
                  cpu    = "50m"
                }
                limits = {
                  memory = "2560Mi"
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
                mount_path = "/scratch"
                name       = "scratch"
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
              env {
                name  = "AGE_RECIPIENT"
                value = local.etcd_backup_age_recipient
              }
              # The "Backup done: <file> (<bytes> bytes)" line is parsed by
              # stacks/k8s-version-upgrade (upgrade-step.sh preflight): <file>
              # goes into the snapshot-path annotation, and <bytes> is the
              # snapshot's size, which the preflight refuses below 1 KiB. The
              # encrypted size would not do there: age's post-quantum header
              # alone is over 1 KiB. backup_output_bytes is the size on NFS.
              args = [<<-EOT
                set -eu
                set -o pipefail
                TIMESTAMP=$(date +%Y%m%d-%H%M%S)
                snap=/scratch/etcd-snapshot.db
                name=etcd-snapshot-$TIMESTAMP.db.gz.age
                # Written under a hidden temp name and renamed when complete,
                # so a partial file never looks like a snapshot.
                part=/backup/.$name.part
                fifo=/scratch/gz.fifo
                trap 'rm -f "$snap" "$part" "$fifo"' EXIT
                _snap_bytes=$(stat -c%s "$snap")
                # gzip before age, because encrypted data does not compress.
                # One pipe, so no compressed copy takes tmpfs memory. tee
                # counts the gzip stream through a fifo for the size check.
                mkfifo "$fifo"
                wc -c <"$fifo" >/scratch/gz.bytes &
                _wc=$!
                gzip -c "$snap" | tee "$fifo" | /scratch/age/age -r "$AGE_RECIPIENT" -o "$part"
                wait "$_wc"
                _gz_bytes=$(tr -dc 0-9 </scratch/gz.bytes)
                _out_bytes=$(stat -c%s "$part")
                # age adds a header and 16 bytes per 64 KiB, so a complete
                # file is always larger than the gzip stream it encrypted.
                if [ "$_gz_bytes" -eq 0 ] || [ "$_out_bytes" -le "$_gz_bytes" ]; then
                  echo "age wrote $_out_bytes bytes for a $_gz_bytes-byte gzip stream" >&2
                  exit 1
                fi
                mv "$part" "/backup/$name"
                echo "Backup done: $name ($_snap_bytes bytes)"

                # 7-day retention (-mtime +6 is 7 days old or more): the
                # gzip+age snapshots, the age-only ones of 2026-12-26, the
                # plaintext ones written before that day, and temp files a
                # killed run left.
                find /backup -type f -mtime +6 \( -name 'etcd-snapshot-*.db' -o -name 'etcd-snapshot-*.db.age' -o -name 'etcd-snapshot-*.db.gz.age' -o -name '.etcd-snapshot-*.part' \) -exec rm -- '{}' \;

                # Push metrics to Pushgateway
                wget -qO- --post-data "backup_output_bytes $_out_bytes
                backup_last_success_timestamp $(date +%s)
                " "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/backup-etcd" || true
              EOT
              ]
              resources {
                requests = {
                  memory = "64Mi"
                  cpu    = "50m"
                }
                limits = {
                  memory = "512Mi"
                }
              }
              volume_mount {
                mount_path = "/backup"
                name       = "backup"
              }
              volume_mount {
                mount_path = "/scratch"
                name       = "scratch"
              }
            }

            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_etcd_backup_host.claim_name
              }
            }
            # tmpfs for the age binary and the plaintext snapshot (~480 MB
            # at the end of a defrag week in 2026-12, quota 4 GiB). A larger
            # snapshot fails the run, which NightlyChainStepFailed reports.
            volume {
              name = "scratch"
              empty_dir {
                medium     = "Memory"
                size_limit = "2Gi"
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
              image   = "registry.k8s.io/etcd:3.7.5-0"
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
            priority_class_name  = var.restart_group.class
            service_account_name = kubernetes_service_account.cleanup_sa.metadata[0].name
            container {
              name  = "cleanup"
              image = "bitnami/kubectl:latest@sha256:dcd171e373cc4d94003388f7f63aa95a67ec17aef68cdb65f122ee324d72da3f"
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
