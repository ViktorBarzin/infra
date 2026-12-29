# Stop `etcdctl watch` processes in the etcd container that outlived their
# client (NodeLowFreeMemory on k8s-master, 2026-12-27 and again 2026-12-28).
#
# An `etcdctl watch` started through `kubectl exec` without a TTY keeps running
# in the etcd container after the client goes away (Ctrl-C, `timeout`, a closed
# agent session). Nothing reads its stdout, so it buffers every event in the
# keyspace and its RSS is charged to the etcd container's cgroup.
# Measured: 2026-12-27, five of them held 5.7 GiB and MemAvailable on the
# 16 GiB master fell 8 -> 2.2 GiB; killing them was the whole fix. A day later
# three more (started 23:06Z, 23:56Z and 09:37Z) held 2.2, 2.1 and 1.3 GiB
# (~0.1 GiB/h each) and MemAvailable was 3.4 GiB; killing them gave 8.4 GiB.
# The known-issues entry alone did not stop new ones, so this reaps them.
#
# Hourly, kills only processes whose command line starts with `etcdctl` and
# contains ` watch `, and only those older than 2 h: the etcd measurements
# that start these watches run for 10 to 60 minutes. A watch left behind can
# grow for at most ~3 h, a few hundred MiB. Hourly rather than more often
# because each pod run costs ~40 etcd writes (memory #23064).
#
# hostPID lets it see the etcd container's processes; kube-system is exempt
# from the Kyverno host-namespace policy. It runs as root with the default
# capabilities (CAP_KILL) and the same AppArmor profile as etcd, which is
# enough to signal a process in another container. Not privileged.

resource "kubernetes_cron_job_v1" "etcd_watch_reaper" {
  metadata {
    name      = "etcd-watch-reaper"
    namespace = "kube-system"
    labels = {
      "app.kubernetes.io/name" = "etcd-watch-reaper"
    }
  }

  spec {
    schedule                      = "17 * * * *"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 2
    starting_deadline_seconds     = 600

    job_template {
      metadata {}
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 3600
        active_deadline_seconds    = 300

        template {
          metadata {
            labels = {
              "app.kubernetes.io/name" = "etcd-watch-reaper"
            }
          }
          spec {
            restart_policy                   = "Never"
            host_pid                         = true
            automount_service_account_token  = false
            enable_service_links             = false
            termination_grace_period_seconds = 5

            node_selector = {
              "kubernetes.io/hostname" = "k8s-master"
            }
            toleration {
              key      = "node-role.kubernetes.io/control-plane"
              operator = "Exists"
              effect   = "NoSchedule"
            }

            container {
              name  = "reaper"
              image = "busybox:1.38@sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4"
              env {
                name  = "MAX_AGE_SECONDS"
                value = "7200"
              }
              command = ["sh", "-c", <<-EOT
                # /proc is the host's (hostPID). CLK_TCK is 100 on these nodes.
                up=$(cut -d. -f1 /proc/uptime)
                n=0
                for d in /proc/[0-9]*; do
                  cmd=$(tr '\0' ' ' < "$d/cmdline" 2>/dev/null) || continue
                  case "$cmd" in
                    etcdctl\ *\ watch\ *) ;;
                    *) continue ;;
                  esac
                  start=$(sed 's/^.*) //' "$d/stat" 2>/dev/null | awk '{print $20}')
                  [ -n "$start" ] || continue
                  age=$((up - start / 100))
                  [ "$age" -gt "$MAX_AGE_SECONDS" ] || continue
                  pid=$${d#/proc/}
                  rss=$(awk '/^VmRSS/ {print $2 $3}' "$d/status" 2>/dev/null)
                  echo "killing pid $pid age $${age}s rss $rss: $cmd"
                  kill "$pid" && n=$((n + 1))
                done
                echo "etcd-watch-reaper: killed $n"
              EOT
              ]
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "16Mi"
                }
                limits = {
                  memory = "32Mi"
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
}
