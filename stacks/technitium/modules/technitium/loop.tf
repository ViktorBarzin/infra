# The technitium Loop (ADR-0069, docs/agents/loops.md): supercronic in the
# "loop" container of the primary's pod runs the namespace's periodic tasks.
# They were six CronJobs, one pod per run, until 2026-12-30. Each task reaches
# all three instances over their web Services, so it runs from one pod.
#
# One image runs every task: job-runtime (images/job-runtime) has curl, jq,
# psql and octoDNS. Each crontab line runs scripts/run.sh (below), which reads
# the secrets from their mounted files at every run, as a CronJob pod read them
# at its start, so a rotated password reaches the next run without a restart.
#
# Two tasks start a job on an event instead of a clock:
#   password-sync-on-rotation     the mounted pg-technitium password differs
#                                 from the one last pushed (Tuesday rotation,
#                                 and once at pod start). It replaced the
#                                 db-rotation-watcher's after-sync annotation,
#                                 which needed a Role to create Jobs here.
#   internal-view-sync-requested  scripts/tg-after-apply touched
#                                 /tmp/internal-view-sync.requested after an
#                                 apply changed what internal-view-sync copies.
# A job and its trigger never run at once: run.sh holds a lock per job.
#
# The scripts are plain shell in a ConfigMap: `$` is `$`, not the `$$` a
# container command needs. tests/technitium-loop.test.sh renders and parses them.
#
# A change to the crontab or the container rolls the primary's pod (Recreate);
# the secondary and tertiary answer meanwhile, and readiness.tf reruns the gate.
# A script change in the ConfigMap needs no restart.

module "loop" {
  source = "../../../../modules/kubernetes/loop"
  tasks = {
    internal-view-sync = {
      schedule = "20 * * * *"
      command  = "sh /scripts/run.sh"
    }
    internal-view-sync-requested = {
      schedule = "* * * * *"
      command  = "sh /scripts/run.sh"
    }
    password-sync = {
      schedule = "0 */6 * * *"
      command  = "sh /scripts/run.sh"
    }
    password-sync-on-rotation = {
      schedule = "* * * * *"
      command  = "sh /scripts/run.sh"
    }
    split-horizon-sync = {
      schedule = "15 */6 * * *"
      command  = "sh /scripts/run.sh"
    }
    blocking-sync = {
      schedule = "20 */6 * * *"
      command  = "sh /scripts/run.sh"
    }
    dns-optimization = {
      schedule = "30 */6 * * *"
      command  = "sh /scripts/run.sh"
    }
    dns-anomaly-monitor = {
      schedule = "25 * * * *"
      command  = "sh /scripts/run.sh"
    }
  }
}

locals {
  # job-runtime, as the CronJobs used.
  loop_image = "ghcr.io/viktorbarzin/job-runtime:latest@sha256:ce4a7fd5cf90aa92e763bb6e134e3fb76a743281542f46efc2c02df560468a5d"

  # Secret name => mount directory under /secrets. Optional in the pod: the DNS
  # server must start without them (a new cluster before External Secrets has
  # synced); the tasks then fail and LoopTaskFailing says so.
  loop_secrets = {
    "technitium-api"           = kubernetes_manifest.technitium_api.manifest.spec.target.name
    "technitium-db-creds"      = kubernetes_manifest.external_secret.manifest.spec.target.name
    "internal-view-cloudflare" = kubernetes_manifest.internal_view_cloudflare.manifest.spec.target.name
    "internal-view-tsig"       = "internal-view-tsig"
  }

  loop_run_script = <<-EOT
    # One run of a technitium Loop task; LOOP_TASK names it (loop.tf).
    set -u
    s() { cat "/secrets/$1"; }
    export TECH_USER="$(s technitium-api/TECH_USER)"
    export TECH_PASS="$(s technitium-api/TECH_PASS)"
    export DB_PASSWORD="$(s technitium-db-creds/db_password)"
    export PGPASSWORD="$DB_PASSWORD"
    export CLOUDFLARE_TOKEN="$(s internal-view-cloudflare/token)"
    export INTERNAL_VIEW_TSIG="$(s internal-view-tsig/secret)"
    # This pod's IPv4 address, where internal-view-sync sends its AXFR and
    # updates. Through the technitium-primary ClusterIP they would hairpin
    # back to this pod SNATed to the node's address, outside the update ACL.
    export TECHNITIUM_PRIMARY_IP="$(awk -v h="$(hostname)" '$2 == h && $1 ~ /^[0-9.]+$/ { print $1; exit }' /etc/hosts)"

    # One run of a job at a time, whichever task starts it.
    job() {
      case "$1" in
        internal-view-sync) flock /tmp/internal-view-sync.lock python /app/run.py ;;
        password-sync)
          # Both parts run; the job fails if either does.
          flock /tmp/password-sync.lock sh -c 'sh /scripts/password-sync.sh; a=$?; sh /scripts/dns-logs-unlogged.sh || exit 1; exit $a' ;;
        *) flock "/tmp/$1.lock" sh "/scripts/$1.sh" ;;
      esac
    }

    case "$LOOP_TASK" in
      internal-view-sync-requested)
        # Starts when no apply has asked for 120 s: a CI run that applies many
        # stacks starts one run, and the kubelet has updated the mounted
        # internal-view-sync ConfigMap (about a minute) before it reads it.
        R=/tmp/internal-view-sync.requested
        [ -f "$R" ] || exit 0
        [ $(( $(date +%s) - $(stat -c %Y "$R") )) -ge 120 ] || exit 0
        rm -f "$R"
        echo "run requested by scripts/tg-after-apply"
        job internal-view-sync
        ;;
      password-sync-on-rotation)
        H=$(sha256sum /secrets/technitium-db-creds/db_password | cut -d' ' -f1)
        [ "$H" = "$(cat /tmp/password-sync.pushed 2>/dev/null)" ] && exit 0
        echo "pg-technitium password changed since the last push"
        job password-sync && echo "$H" > /tmp/password-sync.pushed
        ;;
      *) job "$LOOP_TASK" ;;
    esac
  EOT
}

resource "kubernetes_config_map" "technitium_loop" {
  metadata {
    name      = "technitium-loop"
    namespace = kubernetes_namespace.technitium.metadata[0].name
  }
  data = {
    "run.sh"                 = local.loop_run_script
    "password-sync.sh"       = local.password_sync_script
    "dns-logs-unlogged.sh"   = local.dns_logs_unlogged_script
    "split-horizon-sync.sh"  = local.split_horizon_sync_script
    "dns-optimization.sh"    = local.dns_optimization_script
    "blocking-sync.sh"       = local.blocking_sync_script
    "dns-anomaly-monitor.sh" = local.dns_anomaly_monitor_script
  }
}
