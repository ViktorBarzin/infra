variable "tls_secret_name" {
  type      = string
  sensitive = true
}

variable "nfs_server" { type = string }

variable "beadboard_image_tag" {
  type    = string
  default = "17a38e43"
}

locals {
  # 2-user-facing, not 3-nice-to-have: presence keeps its claims in this
  # Dolt, so it must be back early in a release (spec 007, cli.presence),
  # and every session's bd and presence calls need it on a full cluster
  # (Viktor, 2026-12-27).
  rg = local.restart_groups.user_facing
}

resource "kubernetes_namespace" "beads" {
  metadata {
    name = "beads-server"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_persistent_volume_claim" "dolt_data" {
  wait_until_bound = false
  metadata {
    name      = "dolt-data"
    namespace = kubernetes_namespace.beads.metadata[0].name
    annotations = {
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "10Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm"
    resources {
      requests = { storage = "2Gi" }
    }
  }
  lifecycle {
    # The autoresizer expands requests.storage up to storage_limit and
    # PVCs can't shrink. Without this, every TF apply tries to revert
    # to the spec value, K8s rejects the shrink, and the PVC ends up
    # in Terminating-but-in-use limbo.
    ignore_changes = [spec[0].resources[0].requests]
  }
}

resource "kubernetes_config_map" "dolt_init" {
  metadata {
    name      = "dolt-init"
    namespace = kubernetes_namespace.beads.metadata[0].name
  }
  data = {
    "01-create-beads-user.sql"     = <<-EOT
      CREATE USER IF NOT EXISTS 'beads'@'%' IDENTIFIED BY '';
      GRANT ALL PRIVILEGES ON *.* TO 'beads'@'%' WITH GRANT OPTION;
    EOT
    "02-create-presence-table.sql" = <<-EOT
      CREATE DATABASE IF NOT EXISTS beads;
      USE beads;
      CREATE TABLE IF NOT EXISTS presence_claims (
        session_id      VARCHAR(128)  NOT NULL,
        resource_label  VARCHAR(255)  NOT NULL,
        purpose         TEXT          NOT NULL,
        claimed_at      DATETIME(3)   NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
        expires_at      DATETIME(3)   NOT NULL,
        host            VARCHAR(128)  NOT NULL,
        user            VARCHAR(64)   NOT NULL,
        agent_name      VARCHAR(64)   DEFAULT 'claude-code',
        PRIMARY KEY (session_id, resource_label),
        INDEX idx_resource (resource_label),
        INDEX idx_expires  (expires_at)
      );
    EOT
  }
}

resource "kubernetes_deployment" "dolt" {
  metadata {
    name      = "dolt"
    namespace = kubernetes_namespace.beads.metadata[0].name
    labels = {
      app  = "dolt"
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "dolt"
      }
    }
    template {
      metadata {
        labels = {
          app = "dolt"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # Dolt is the shared coordination store behind every session's bd and
        container {
          name = "dolt"
          # Exact pin, owned by Terraform (the image is no longer in
          # lifecycle.ignore_changes, so changing this tag rolls the pod).
          # Strategy is Recreate, so only one Dolt process opens the store.
          # The Renovate rails run every "*-backup" CronJob in this namespace
          # before applying a bump: dolt-backup (current rows) and
          # dolt-history-backup (full stores with commit history), both below.
          image = "dolthub/dolt-sql-server:2.9.0"

          port {
            name           = "mysql"
            container_port = 3306
          }

          env {
            name  = "DOLT_ROOT_HOST"
            value = "%"
          }

          volume_mount {
            name       = "dolt-data"
            mount_path = "/var/lib/dolt"
          }
          volume_mount {
            name       = "init-scripts"
            mount_path = "/docker-entrypoint-initdb.d"
            read_only  = true
          }

          startup_probe {
            tcp_socket {
              port = 3306
            }
            # Up to 10 min. The old 60 s killed dolt, workbench and beadboard
            # at 59-65 s on the 2026-12-26 and 2026-12-30 cold starts.
            failure_threshold = 300
            period_seconds    = 2
          }
          liveness_probe {
            tcp_socket {
              port = 3306
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }
          readiness_probe {
            tcp_socket {
              port = 3306
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          # 512Mi -> 1536Mi on 2026-10-19, request raised to match. At 512Mi
          # the cgroup sat at its limit (memory.current 536.6M of 536.9M,
          # workingset_refault_file 81.5M pages, 142k major faults in 5.5
          # days), so the page cache kept being evicted and re-read: the
          # server read 224 MB/s from disk on k8s-node3, MySQL handshakes
          # took ~14s, BeadBoard crash-looped, and the sql-server process was
          # OOM-killed once.
          resources {
            requests = {
              memory = "1536Mi"
              cpu    = "50m"
            }
            limits = {
              memory = "1536Mi"
            }
          }
        }

        volume {
          name = "dolt-data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.dolt_data.metadata[0].name
          }
        }
        volume {
          name = "init-scripts"
          config_map {
            name = kubernetes_config_map.dolt_init.metadata[0].name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      # The image is deliberately NOT ignored: Terraform owns the tag and
      # Renovate proposes bumps.
    ]
  }
}

# One-shot Job to apply the presence_claims schema to the running Dolt server.
# The dolt_init ConfigMap only fires on fresh PVCs; since Dolt already exists
# with persistent state, this Job is the only path to update the live schema.
# The job name is hashed off the SQL content so a new Job runs whenever the
# schema changes; the SQL itself is idempotent (CREATE ... IF NOT EXISTS).
resource "kubernetes_job" "presence_schema_migrate" {
  metadata {
    name      = "presence-schema-${substr(sha256(kubernetes_config_map.dolt_init.data["02-create-presence-table.sql"]), 0, 8)}"
    namespace = kubernetes_namespace.beads.metadata[0].name
  }
  spec {
    backoff_limit = 3
    template {
      metadata {}
      spec {
        restart_policy = "OnFailure"
        container {
          name    = "migrate"
          image   = "mysql:8.4.13"
          command = ["sh", "-c"]
          args = [
            "mysql -h dolt.beads-server.svc.cluster.local -P 3306 -u root < /sql/02-create-presence-table.sql"
          ]
          volume_mount {
            name       = "sql"
            mount_path = "/sql"
          }
        }
        volume {
          name = "sql"
          config_map {
            name = kubernetes_config_map.dolt_init.metadata[0].name
          }
        }
      }
    }
  }
  wait_for_completion = true
  timeouts {
    create = "5m"
  }
  depends_on = [kubernetes_deployment.dolt]
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "dolt" {
  metadata {
    name      = "dolt"
    namespace = kubernetes_namespace.beads.metadata[0].name
    labels = {
      app = "dolt"
    }
    annotations = {
      "metallb.universe.tf/loadBalancerIPs" = "10.0.20.200"
      "metallb.io/allow-shared-ip"          = "shared"
    }
  }
  lifecycle {
    # METALLB_LIFECYCLE_V1: MetalLB's controller writes this annotation on the
    # live object after it allocates an IP. Without the ignore, every apply
    # plans to strip it and MetalLB re-adds it — permanent drift.
    ignore_changes = [metadata[0].annotations["metallb.io/ip-allocated-from-pool"]]
  }
  spec {
    type                    = "LoadBalancer"
    external_traffic_policy = "Cluster"
    selector = {
      app = "dolt"
    }
    port {
      name        = "mysql"
      port        = 3306
      target_port = 3306
    }
  }
}

# ── Dolt backup ──
#
# Weekly logical backup of every Dolt database to the PVE NFS share
# (192.168.1.127:/srv/nfs/dolt-backup). Software-currency groundwork
# (docs/plans/2026-10-09-software-currency-design.md): the pre-upgrade
# snapshot step needs a backup to run before a Dolt bump.
#
# Two containers share an emptyDir:
#   - dump (init, mysql client): mysqldump of each user database. Dolt 2.4.2
#     has no remote `dolt dump`, and rejects mysqldump's --single-transaction
#     (SAVEPOINT), so the dump runs without it. Views are skipped by
#     mysqldump (Dolt's information_schema.views is empty, so it would only
#     write placeholders) and appended from dolt_schemas instead.
#   - verify (dolt image matching the server): restores the dump into a
#     scratch Dolt directory, checks every table and view came back, then
#     gzips it to /backup/<UTC yyyymmdd-hhmm>/ and pushes the metrics.
#
# What it does not keep: Dolt commit history (dolt-history-backup below
# does). A restore gives the current
# rows of every table, including uncommitted working-set changes (the beads
# database's presence_claims is never committed), as one new commit. Users
# and grants come from the dolt-init ConfigMap, not from the dump.
# Weekly since 2026-12-28 (Viktor): the history backup below runs nightly and
# restores current rows too, so a nightly row dump (60-371 s) was a second
# copy of the same night. 28-day retention keeps 4 dumps.
# Restore: docs/runbooks/restore-dolt.md.
module "nfs_dolt_backup" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "beads-dolt-backup-host"
  namespace          = kubernetes_namespace.beads.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/dolt-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_cron_job_v1" "dolt_backup" {
  metadata {
    name      = "dolt-backup"
    namespace = kubernetes_namespace.beads.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means Sunday nights only.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    concurrency_policy = "Forbid"
    schedule           = "25 1 * * 0"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit = 2
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            init_container {
              name  = "dump"
              image = "mysql:8.4.13"
              env {
                name  = "DOLT_HOST"
                value = "${kubernetes_service.dolt.metadata[0].name}.${kubernetes_namespace.beads.metadata[0].name}.svc.cluster.local"
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                # Runs in mysql client image. Writes a logical dump of every user database
                # into /work (emptyDir); the verify container restores it before it reaches NFS.
                q() { mysql -h "$DOLT_HOST" -P 3306 -u root -N -B "$@"; }
                date -u +%s > /work/start
                q -e "SELECT dolt_version()" > /work/VERSION
                q -e "SHOW DATABASES" | grep -v -x -E 'information_schema|mysql|performance_schema|sys' > /work/databases
                : > /work/counts.tsv
                : > /work/views.tsv
                while read -r db; do
                  ignore=""
                  q -e "SHOW FULL TABLES FROM \`$db\`" > /work/tables.$db
                  while IFS="$(printf '\t')" read -r t kind; do
                    if [ "$kind" = "VIEW" ]; then
                      ignore="$ignore --ignore-table=$db.$t"
                      printf '%s\t%s\n' "$db" "$t" >> /work/views.tsv
                    else
                      printf '%s\t%s\t%s\n' "$db" "$t" "$(q -e "SELECT COUNT(*) FROM \`$db\`.\`$t\`")" >> /work/counts.tsv
                    fi
                  done < /work/tables.$db
                  rm -f /work/tables.$db
                  # No --single-transaction: Dolt rejects mysqldump's SAVEPOINT handling.
                  # Views are excluded here because mysqldump only writes placeholder views
                  # for Dolt (its information_schema.views is empty); their real definitions
                  # come from dolt_schemas below.
                  mysqldump -h "$DOLT_HOST" -P 3306 -u root --skip-lock-tables --no-tablespaces \
                    --set-gtid-purged=OFF --column-statistics=0 --routines --triggers \
                    --databases "$db" $ignore > "/work/$db.sql"
                  if grep -q "^$db	" /work/views.tsv; then
                    printf '\nUSE `%s`;\n' "$db" >> "/work/$db.sql"
                    q --raw -e "SELECT CONCAT(fragment, ';') FROM \`$db\`.dolt_schemas WHERE type = 'view' ORDER BY name" >> "/work/$db.sql"
                  fi
                done < /work/databases
                echo "dump done:"; ls -l /work; cat /work/counts.tsv /work/views.tsv
              EOT
              ]
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "64Mi"
                }
                limits = {
                  memory = "256Mi"
                }
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
            }
            container {
              name  = "verify"
              image = "dolthub/dolt-sql-server:2.9.0"
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                # Runs in the dolt image that matches the server. Restores the dump into a
                # scratch Dolt directory, checks every table and view came back, then gzips
                # the dump onto NFS, rotates, and pushes metrics.
                export HOME=/tmp
                dolt config --global --add user.name backup >/dev/null
                dolt config --global --add user.email backup@beads-server >/dev/null
                TS=$(date -u +%Y%m%d-%H%M)
                mkdir -p /tmp/restore && cd /tmp/restore
                while read -r db; do
                  dolt sql < "/work/$db.sql"
                done < /work/databases
                fail=0
                while IFS="$(printf '\t')" read -r db t n; do
                  got=$(dolt sql -r csv -q "SELECT COUNT(*) FROM \`$db\`.\`$t\`" | tail -n 1) || got=missing
                  echo "table $db.$t source=$n restored=$got"
                  if [ "$got" = missing ] || { [ "$n" -gt 0 ] && [ "$got" -eq 0 ]; }; then fail=1; fi
                done < /work/counts.tsv
                while IFS="$(printf '\t')" read -r db v; do
                  if dolt sql -r csv -q "SELECT COUNT(*) FROM \`$db\`.\`$v\`" > /dev/null; then echo "view $db.$v ok"; else echo "view $db.$v FAILED"; fail=1; fi
                done < /work/views.tsv
                [ "$fail" -eq 0 ] || { echo "restore check failed, not writing the backup"; exit 1; }

                out=/backup/$TS
                mkdir -p "$out.partial"
                while read -r db; do gzip -9 -c "/work/$db.sql" > "$out.partial/$db.sql.gz"; done < /work/databases
                cp /work/counts.tsv /work/views.tsv /work/VERSION /work/databases "$out.partial/"
                (cd "$out.partial" && sha256sum * > SHA256SUMS)
                mv "$out.partial" "$out"
                find /backup -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +28 -exec rm -rf {} +
                find /backup -mindepth 1 -maxdepth 1 -type d -name '*.partial' -mtime +1 -exec rm -rf {} +

                t0=$(cat /work/start)
                dur=$(( $(date -u +%s) - t0 ))
                bytes=$(du -sb "$out" | cut -f1)
                echo "backup written: $out ($bytes bytes, $dur s)"; ls -l "$out"
                cat <<METRICS | curl -sf --data-binary @- "$PUSHGATEWAY/metrics/job/dolt-backup" || echo "pushgateway push failed"
                backup_duration_seconds $dur
                backup_output_bytes $bytes
                backup_last_success_timestamp $(date -u +%s)
                METRICS
              EOT
              ]
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "128Mi"
                }
                limits = {
                  memory = "512Mi"
                }
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "work"
              empty_dir {}
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_dolt_backup.claim_name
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

# ── Dolt history backup ──
#
# Daily full backup of every Dolt database with its commit history, branches,
# tags and working sets, to /srv/nfs/dolt-backup/history/<UTC yyyymmdd-hhmm>/.
# The row backup above keeps current rows only; this is the copy to restore
# from when history matters, and the Renovate rails run it (with dolt-backup)
# before applying a Dolt bump.
#
# The live server does no work for this backup. A first version called
# CALL dolt_backup('sync-url') on the server; on 2026-10-19 that call ran for
# 17 minutes on the `code` database without finishing, and every other query
# took 50-60s meanwhile. The same sync run by the CLI on a copy of the store
# took 3s. So this job:
#
#   - probe (init, mysql client): records each database's commit and branch
#     counts over SQL, before the copy.
#   - backup (dolt image matching the server): mounts dolt-data read-only (RWO,
#     so pod affinity puts it on the server's node) and copies each database
#     into a memory-backed scratch directory: the noms manifest first, then
#     the table files, then the append-only chunk journal last. That is the
#     state a crash would leave, which Dolt is built to open. `dolt fsck` must
#     pass on the copy and its counts must be at least what the probe saw;
#     otherwise it copies again (3 tries), which covers a GC rewriting files
#     mid-copy. It then runs `dolt backup sync-url` from the copy, tars the
#     resulting store to NFS, restores the NFS copy with `dolt backup restore`,
#     checks the restored counts, publishes the run directory, keeps the newest
#     14 runs, and pushes metrics.
#
# Retention is by count, not age, so a stalled job never ages out the last
# good copies. It only touches /backup/history; the row backups at the top
# level of the share are rotated by dolt-backup. Users and grants
# (.doltcfg/privileges.db) are saved alongside as doltcfg.tar. Restore:
# docs/runbooks/restore-dolt.md.
resource "kubernetes_cron_job_v1" "dolt_history_backup" {
  metadata {
    name      = "dolt-history-backup"
    namespace = kubernetes_namespace.beads.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy = "Forbid"
    schedule           = "45 1 * * *"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    starting_deadline_seconds     = 600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit           = 2
        active_deadline_seconds = 1800
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            affinity {
              pod_affinity {
                # dolt-data is RWO: only a pod on the server's node can mount it.
                required_during_scheduling_ignored_during_execution {
                  label_selector {
                    match_labels = {
                      app = "dolt"
                    }
                  }
                  topology_key = "kubernetes.io/hostname"
                }
              }
            }
            init_container {
              name  = "probe"
              image = "mysql:8.4.13"
              env {
                name  = "DOLT_HOST"
                value = "${kubernetes_service.dolt.metadata[0].name}.${kubernetes_namespace.beads.metadata[0].name}.svc.cluster.local"
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                # Runs in mysql client image. Records what the copy must contain at least.
                q() { mysql -h "$DOLT_HOST" -P 3306 -u root -N -B "$@"; }
                date -u +%s > /work/start
                q -e "SELECT dolt_version()" > /work/VERSION
                q -e "SHOW DATABASES" | grep -v -x -E 'information_schema|mysql|performance_schema|sys' > /work/databases
                : > /work/commits.tsv
                while read -r db; do
                  commits=$(q -D "$db" -e "SELECT COUNT(*) FROM dolt_log")
                  branches=$(q -D "$db" -e "SELECT COUNT(*) FROM dolt_branches")
                  printf '%s\t%s\t%s\n' "$db" "$commits" "$branches" >> /work/commits.tsv
                done < /work/databases
                cat /work/VERSION /work/commits.tsv
              EOT
              ]
              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  memory = "128Mi"
                }
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
            }
            container {
              name  = "backup"
              image = "dolthub/dolt-sql-server:2.9.0"
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name  = "KEEP"
                value = "14"
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                # Runs in the dolt image that matches the server. See the comment above the
                # resource for why it copies the store instead of asking the server.
                export HOME=/tmp
                dolt config --global --add user.name backup >/dev/null
                dolt config --global --add user.email backup@beads-server >/dev/null
                count() { dolt sql -r csv -q "SELECT COUNT(*) FROM $1" | tail -n 1; }
                copy_db() { # db -> /scratch/copy/db, journal last
                  src=/data/$1 dst=/scratch/copy/$1
                  rm -rf "$dst"; mkdir -p "$dst/.dolt/noms"
                  cp -p "$src/.dolt/noms/manifest" "$dst/.dolt/noms/"
                  for f in "$src"/.dolt/*; do [ "$${f##*/}" = noms ] || cp -a "$f" "$dst/.dolt/"; done
                  for f in "$src"/.dolt/noms/*; do
                    case "$${f##*/}" in manifest|LOCK|vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv) ;; *) cp -a "$f" "$dst/.dolt/noms/" ;; esac
                  done
                  if [ -f "$src/.dolt/noms/vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv" ]; then
                    cp -p "$src/.dolt/noms/vvvvvvvvvvvvvvvvvvvvvvvvvvvvvvvv" "$dst/.dolt/noms/"
                  fi
                  : > "$dst/.dolt/noms/LOCK"
                }
                TS=$(date -u +%Y%m%d-%H%M)
                out=/backup/history/$TS
                mkdir -p "$out.partial"
                fail=0
                while IFS="$(printf '\t')" read -r db commits branches; do
                  ok=0
                  for try in 1 2 3; do
                    copy_db "$db"
                    if (cd "/scratch/copy/$db" && dolt fsck --quiet); then
                      c=$(cd "/scratch/copy/$db" && count dolt_log) b=$(cd "/scratch/copy/$db" && count dolt_branches)
                      if [ "$c" -ge "$commits" ] && [ "$b" -ge "$branches" ]; then ok=1; break; fi
                      echo "database $db try $try: copy has $c commits, $b branches; live had $commits, $branches"
                    else
                      echo "database $db try $try: fsck failed on the copy"
                    fi
                  done
                  [ "$ok" = 1 ] || { echo "database $db: no consistent copy after 3 tries"; fail=1; continue; }
                  rm -rf "/scratch/store/$db"
                  (cd "/scratch/copy/$db" && dolt backup sync-url "file:///scratch/store/$db")
                  rm -rf "/scratch/copy/$db"
                  tar -C /scratch/store -cf "$out.partial/$db.tar" "$db"
                  rm -rf "/scratch/store/$db" /scratch/check && mkdir -p /scratch/check/store
                  tar -C /scratch/check/store -xf "$out.partial/$db.tar"
                  (cd /scratch/check && dolt backup restore "file:///scratch/check/store/$db" "$db" >/dev/null)
                  rc=$(cd "/scratch/check/$db" && count dolt_log) rb=$(cd "/scratch/check/$db" && count dolt_branches)
                  rm -rf /scratch/check
                  echo "database $db: live $commits commits $branches branches; copy $c $b; restored $rc $rb"
                  if [ "$rc" -ne "$c" ] || [ "$rb" -ne "$b" ]; then fail=1; fi
                  printf '%s\t%s\t%s\n' "$db" "$rc" "$rb" >> "$out.partial/commits.tsv"
                done < /work/commits.tsv
                [ "$fail" -eq 0 ] || { echo "backup check failed, not publishing $out"; exit 1; }

                tar -C /data -cf "$out.partial/doltcfg.tar" .doltcfg
                cp /work/VERSION /work/databases "$out.partial/"
                (cd "$out.partial" && sha256sum * > SHA256SUMS)
                mv "$out.partial" "$out"
                # Keep the newest $KEEP complete runs; never touches the row backups in /backup.
                ls -1d /backup/history/20* | grep -v '\.partial$' | sort | head -n "-$KEEP" | while read -r d; do
                  echo "rotating out $d"; rm -rf "$d"
                done
                find /backup/history -mindepth 1 -maxdepth 1 -type d -name '*.partial' -mtime +1 -exec rm -rf {} +

                t0=$(cat /work/start)
                dur=$(( $(date -u +%s) - t0 ))
                bytes=$(du -sb "$out" | cut -f1)
                echo "backup written: $out ($bytes bytes, $dur s)"; ls -l "$out"; df -h /backup
                cat <<METRICS | curl -sf --data-binary @- "$PUSHGATEWAY/metrics/job/dolt-history-backup" || echo "pushgateway push failed"
                backup_duration_seconds $dur
                backup_output_bytes $bytes
                backup_last_success_timestamp $(date -u +%s)
                METRICS
              EOT
              ]
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "256Mi"
                }
                # /scratch is memory-backed and counts against this limit: a copy of the
                # largest database, its backup store and one restore check at a time.
                limits = {
                  memory = "1536Mi"
                }
              }
              volume_mount {
                name       = "work"
                mount_path = "/work"
              }
              volume_mount {
                name       = "dolt-data"
                mount_path = "/data"
                read_only  = true
              }
              volume_mount {
                name       = "scratch"
                mount_path = "/scratch"
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "work"
              empty_dir {}
            }
            volume {
              name = "scratch"
              empty_dir {
                medium     = "Memory"
                size_limit = "1Gi"
              }
            }
            volume {
              name = "dolt-data"
              persistent_volume_claim {
                claim_name = kubernetes_persistent_volume_claim.dolt_data.metadata[0].name
                read_only  = true
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_dolt_backup.claim_name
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

# ── Dolt Workbench (web UI) ──

resource "kubernetes_config_map" "workbench_store" {
  metadata {
    name      = "workbench-store"
    namespace = kubernetes_namespace.beads.metadata[0].name
  }
  data = {
    "store.json" = jsonencode([{
      name             = "beads"
      connectionUrl    = "mysql://beads@dolt.beads-server.svc.cluster.local:3306/code"
      hideDoltFeatures = false
      useSSL           = false
      # The stored value of the DatabaseType enum (lowercase), not its GraphQL
      # name "Mysql": the API cannot serialise "Mysql" back out, and the page
      # then shows 'Enum "DatabaseType" cannot represent value: "Mysql"'.
      type = "mysql"
    }])
  }
}

resource "kubernetes_deployment" "workbench" {
  metadata {
    name      = "dolt-workbench"
    namespace = kubernetes_namespace.beads.metadata[0].name
    labels = {
      app  = "dolt-workbench"
      tier = local.tiers.aux
      # Scale-to-zero (ADR-0022): parked when idle, woken by the first
      # request through the ingress. Occasional use, about 200-280 MiB awake.
      "sablier.enable" = "true"
      "sablier.group"  = "dolt-workbench"
      # 5s settling delay after k8s readiness: covers Traefik endpoint-list
      # propagation so the first forwarded request never hits a 503 race.
      "sablier.ready-after" = "5s"
    }
  }
  spec {
    # Sablier-managed 0<->1: parked after 3h without a request.
    replicas = 0
    selector {
      match_labels = {
        app = "dolt-workbench"
      }
    }
    template {
      metadata {
        labels = {
          app = "dolt-workbench"
        }
        annotations = {
          # seed-config copies the store only at pod start, so a store change
          # rolls the pod.
          "checksum/workbench-store" = sha1(kubernetes_config_map.workbench_store.data["store.json"])
        }
      }
      spec {
        priority_class_name = local.rg.class
        init_container {
          name = "seed-config"
          # Pinned 2026-05-26: Keel rolled :latest → :0.1.0 on 2026-05-17,
          # which speaks an old GraphQL schema (missing `type` arg on
          # addDatabaseConnection) → seed-config fails, UI can't add the
          # connection. :0.3.73 was the last Keel-resolved good tag.
          image = "dolthub/dolt-workbench:0.3.78"
          command = ["sh", "-c", <<-EOT
            # Seed connection store
            cp /config/store.json /store/store.json
            # Copy static JS to writable volume and patch GraphQL URL
            cp -r /app/web/.next/static/* /static/
            for f in /static/chunks/pages/_app-*.js; do
              sed -i 's|http://localhost:9002/graphql|/graphql|g' "$f"
            done
            echo "Patched GraphQL URL and store path"
          EOT
          ]
          volume_mount {
            name       = "store-config"
            mount_path = "/config"
            read_only  = true
          }
          volume_mount {
            name       = "store"
            mount_path = "/store"
          }
          volume_mount {
            name       = "static-patched"
            mount_path = "/static"
          }
        }

        container {
          name = "workbench"
          # Pinned 2026-05-26: Keel rolled :latest → :0.1.0 on 2026-05-17,
          # which speaks an old GraphQL schema (missing `type` arg on
          # addDatabaseConnection) → seed-config fails, UI can't add the
          # connection. :0.3.73 was the last Keel-resolved good tag; Keel then
          # rolled this container to :0.3.75, which is what runs at the Renovate
          # cutover (2026-10-10). Renovate proposes bumps from here.
          image = "dolthub/dolt-workbench:0.3.78"
          command = ["sh", "-c", <<-EOT
            # Patch GraphQL server to listen on 0.0.0.0 (IPv4) — Node 18+ defaults to IPv6
            sed -i 's|app.listen(9002)|app.listen(9002,"0.0.0.0")|g' /app/graphql-server/dist/main.js
            # Start PM2, then auto-connect to Dolt after GraphQL is ready
            pm2-runtime /app/process.yml &
            PM2_PID=$!
            # Wait for GraphQL server to be ready, then auto-connect
            for i in $(seq 1 30); do
              if node -e "fetch('http://127.0.0.1:9002/graphql',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({query:'{storedConnections{name}}'})}).then(r=>{if(r.ok)process.exit(0);process.exit(1)}).catch(()=>process.exit(1))" 2>/dev/null; then
                node -e "fetch('http://127.0.0.1:9002/graphql',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({query:'mutation{addDatabaseConnection(connectionUrl:\"mysql://beads@dolt.beads-server.svc.cluster.local:3306/code\",name:\"beads\",hideDoltFeatures:false,useSSL:false,type:Mysql){currentDatabase}}'})}).then(r=>r.text()).then(t=>{console.log('Auto-connect:',t);process.exit(0)}).catch(e=>{console.error(e);process.exit(1)})" 2>&1
                break
              fi
              sleep 1
            done &
            wait $PM2_PID
          EOT
          ]

          port {
            name           = "http"
            container_port = 3000
          }
          port {
            name           = "graphql"
            container_port = 9002
          }

          env {
            name  = "NODE_OPTIONS"
            value = "--dns-result-order=ipv4first"
          }
          # The GraphQL URL the BROWSER uses. The page reads it at runtime from
          # the workbench's /api/config, so it must be the same-origin /graphql
          # route (module.ingress_graphql); localhost:9002 makes every browser
          # call fail with connection refused. Server-side rendering uses
          # INTERNAL_GRAPHQLAPI_URL instead.
          env {
            name  = "GRAPHQLAPI_URL"
            value = "/graphql"
          }

          volume_mount {
            name       = "store"
            mount_path = "/app/graphql-server/store"
          }
          volume_mount {
            name       = "static-patched"
            mount_path = "/app/web/.next/static"
          }

          startup_probe {
            http_get {
              path = "/"
              port = 3000
            }
            # Up to 10 min. The old 60 s killed dolt, workbench and beadboard
            # at 59-65 s on the 2026-12-26 and 2026-12-30 cold starts.
            failure_threshold = 300
            period_seconds    = 2
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          resources {
            requests = {
              memory = "128Mi"
              cpu    = "10m"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }

        volume {
          name = "store-config"
          config_map {
            name = kubernetes_config_map.workbench_store.metadata[0].name
          }
        }
        volume {
          name = "store"
          empty_dir {}
        }
        volume {
          name = "static-patched"
          empty_dir {}
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].replicas, # SABLIER_MANAGED_REPLICAS — sablier scales 0<->1 (ADR-0022)
    ]
  }
}

resource "kubernetes_service" "workbench" {
  metadata {
    name      = "dolt-workbench"
    namespace = kubernetes_namespace.beads.metadata[0].name
    labels = {
      app = "dolt-workbench"
    }
  }
  spec {
    selector = {
      app = "dolt-workbench"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3000
    }
    port {
      name        = "graphql"
      port        = 9002
      target_port = 9002
    }
  }
}

# Only Traefik may reach the workbench (infra#348). Its GraphQL API on 9002
# reads and changes the beads database with no login of its own, so Authentik
# on the ingress is the only gate and nothing in the cluster may go around it.
# The page on 3000 is admitted the same way. Uptime Kuma and the verify job
# probe the ingress URL, which arrives from Traefik; Sablier scales the
# Deployment through the API server and never connects to the pod; kubelet
# probes always pass. The Goldmane trail to 2026-12-27 shows only Traefik.
resource "kubernetes_network_policy_v1" "workbench_ingress" {
  metadata {
    name      = "dolt-workbench-ingress"
    namespace = kubernetes_namespace.beads.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { app = "dolt-workbench" }
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "traefik" }
        }
      }
      ports {
        port     = 3000
        protocol = "TCP"
      }
      ports {
        port     = 9002
        protocol = "TCP"
      }
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.beads.metadata[0].name
  name            = "dolt-workbench"
  tls_secret_name = var.tls_secret_name
  # Authentik forward-auth gates every request: the workbench has no login of
  # its own, and its GraphQL API reads and writes the beads database (infra#340).
  auth = "required"
  # Scale-to-zero (ADR-0022): the loading page wakes the workbench, 3h idle park.
  sablier = {
    group        = "dolt-workbench"
    display_name = "Dolt Workbench"
  }
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Dolt Workbench"
    "gethomepage.dev/description"  = "Beads task database UI"
    "gethomepage.dev/icon"         = "mdi-database"
    "gethomepage.dev/group"        = "Core Platform"
    "gethomepage.dev/pod-selector" = ""
  }
}

# GraphQL API. The page's JS is patched (seed-config above) to call /graphql on
# the same host, routed here to port 9002. Same Authentik gate as the page: the
# browser's fetch() is same-origin, so it carries the session cookie. When that
# session has expired, forward-auth answers the POST with a 302 the fetch cannot
# follow; reloading the page signs in again. Nothing but the open page calls
# this path (Traefik logs, 30 days to 2026-12-27).
module "ingress_graphql" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.beads.metadata[0].name
  name            = "dolt-workbench-graphql"
  host            = "dolt-workbench"
  service_name    = kubernetes_service.workbench.metadata[0].name
  port            = 9002
  ingress_path    = ["/graphql"]
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  # The page's ingress carries the host's monitor and dashboard tile.
  external_monitor = false
  homepage_enabled = false
  # The page's Sablier middleware (module.ingress), after the auth gate, so the
  # GraphQL calls the open page makes keep the 3h session alive. While the
  # workbench runs, the middleware passes every request straight through.
  extra_middlewares = ["${kubernetes_namespace.beads.metadata[0].name}-sablier-dolt-workbench@kubernetescrd"]
  # The middleware it names is created by module.ingress.
  depends_on = [module.ingress]
}

moved {
  from = kubernetes_ingress_v1.graphql
  to   = module.ingress_graphql.kubernetes_ingress_v1.proxied-ingress
}

# ── BeadBoard (task visualization dashboard) ──

resource "kubernetes_config_map" "beadboard_config" {
  metadata {
    name      = "beadboard-beads-config"
    namespace = kubernetes_namespace.beads.metadata[0].name
  }
  data = {
    "metadata.json" = jsonencode({
      database         = "dolt"
      backend          = "dolt"
      dolt_mode        = "server"
      dolt_server_host = "dolt.beads-server.svc.cluster.local"
      dolt_server_port = 3306
      dolt_server_user = "root"
      dolt_database    = "code"
      project_id       = "a8f8bae7-ce65-4145-a5db-a13d11d297da"
    })
    "dolt-server.port" = "3306"
  }
}

# Pulls the claude-agent-service bearer token from Vault so BeadBoard can
# dispatch agent jobs via the in-cluster HTTP API.
resource "kubernetes_manifest" "beadboard_agent_service_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "beadboard-agent-service"
      namespace = kubernetes_namespace.beads.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "beadboard-agent-service"
      }
      data = [
        {
          secretKey = "api_bearer_token"
          remoteRef = {
            key      = "claude-agent-service"
            property = "api_bearer_token"
          }
        },
      ]
    }
  }
}

resource "kubernetes_deployment" "beadboard" {
  metadata {
    name      = "beadboard"
    namespace = kubernetes_namespace.beads.metadata[0].name
    labels = {
      app  = "beadboard"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "beadboard"
      }
    }
    template {
      metadata {
        labels = {
          app = "beadboard"
        }
      }
      spec {
        priority_class_name = local.rg.class
        image_pull_secrets {
          name = "registry-credentials"
        }

        init_container {
          name    = "seed-beads-config"
          image   = "busybox:1.38.0"
          command = ["sh", "-c", "cp /config/* /beads/ && mkdir -p /beads/templates /beads/archetypes"]
          volume_mount {
            name       = "beads-config"
            mount_path = "/config"
            read_only  = true
          }
          volume_mount {
            name       = "beads-writable"
            mount_path = "/beads"
          }
        }

        container {
          name = "beadboard"
          # Phase 3 cutover 2026-05-07 — Forgejo registry consolidation.
          image = "ghcr.io/viktorbarzin/beadboard:${var.beadboard_image_tag}"

          port {
            name           = "http"
            container_port = 3000
          }

          env {
            name  = "CLAUDE_AGENT_SERVICE_URL"
            value = "http://claude-agent-restricted.claude-agent.svc.cluster.local:8080"
          }

          env {
            name = "CLAUDE_AGENT_BEARER_TOKEN"
            value_from {
              secret_key_ref {
                name = "beadboard-agent-service"
                key  = "api_bearer_token"
              }
            }
          }

          volume_mount {
            name       = "beads-writable"
            mount_path = "/app/.beads"
          }

          startup_probe {
            http_get {
              path = "/"
              port = 3000
            }
            # Up to 10 min. The old 60 s killed dolt, workbench and beadboard
            # at 59-65 s on the 2026-12-26 and 2026-12-30 cold starts.
            failure_threshold = 300
            period_seconds    = 2
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 3000
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }

          resources {
            requests = {
              memory = "256Mi"
              cpu    = "50m"
            }
            limits = {
              memory = "512Mi"
            }
          }
        }

        volume {
          name = "beads-config"
          config_map {
            name = kubernetes_config_map.beadboard_config.metadata[0].name
          }
        }
        volume {
          name = "beads-writable"
          empty_dir {}
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "beadboard" {
  metadata {
    name      = "beadboard"
    namespace = kubernetes_namespace.beads.metadata[0].name
    labels = {
      app = "beadboard"
    }
  }
  spec {
    selector = {
      app = "beadboard"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3000
    }
  }
}

module "beadboard_ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.beads.metadata[0].name
  name            = "beadboard"
  tls_secret_name = var.tls_secret_name
  auth            = "required"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "BeadBoard"
    "gethomepage.dev/description"  = "Agent task visualization dashboard"
    "gethomepage.dev/icon"         = "mdi-chart-gantt"
    "gethomepage.dev/group"        = "Core Platform"
    "gethomepage.dev/pod-selector" = ""
  }
}
