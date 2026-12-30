variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
variable "redis_host" { type = string }

# Sign-up stays off. It is switched on only for the few minutes it takes to
# create the first admin account (docs/runbooks/rybbit.md, "Bootstrap").
variable "rybbit_signup_open" {
  type    = bool
  default = false
}

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "rybbit" {
  metadata {
    name = "rybbit"
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "rybbit-secrets"
      namespace = "rybbit"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "rybbit-secrets"
      }
      dataFrom = [{
        extract = {
          key = "rybbit"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.rybbit]
}

# The shared Redis's default password: the only consumer that reads it
# (stacks/redis local.redis_default_user_namespaces, docs/runbooks/redis-acl.md
# "Rybbit stays on default"). Reloader (auto) rolls rybbit when it changes.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "rybbit-redis"
      namespace = "rybbit"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "rybbit-redis"
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "default"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.rybbit]
}

# Better Auth's signing secret (BETTER_AUTH_SECRET). Vault holds it, so no
# state does (ADR-0046); rotating it signs every user out. The value came from
# the stack's old random_string, through the module's seed.
module "better_auth_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/rybbit/better-auth"
  keys       = { BETTER_AUTH_SECRET = { length = 32 } }
  wo_version = 1
  external_secret = {
    namespace   = kubernetes_namespace.rybbit.metadata[0].name
    name        = "rybbit-better-auth"
    annotations = { "reloader.stakater.com/match" = "true" }
  }
}

removed {
  from = random_string.random
  lifecycle {
    destroy = false
  }
}

locals {
  clickhouse_db = "clickhouse"
}


resource "kubernetes_persistent_volume_claim" "clickhouse_data_proxmox" {
  wait_until_bound = false
  metadata {
    name      = "rybbit-clickhouse-data-proxmox"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    annotations = {
      # 20Gi holds the 90-day replay steady state (~13 GiB on disk at the
      # Nov 2026 rate of ~0.15 GiB/day) with headroom; 5Gi filled in weeks
      # (infra#214).
      "resize.topolvm.io/threshold"     = "10%"
      "resize.topolvm.io/increase"      = "100%"
      "resize.topolvm.io/storage_limit" = "20Gi"
    }
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm"
    resources {
      requests = {
        storage = "1Gi"
      }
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

resource "kubernetes_config_map" "clickhouse_memory" {
  metadata {
    name      = "clickhouse-memory-config"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
  }
  data = {
    "memory.xml" = <<-EOF
      <clickhouse>
          <max_server_memory_usage>1258291200</max_server_memory_usage>
          <!-- Disable high-churn system logs to reduce disk writes -->
          <trace_log remove="1"/>
          <text_log remove="1"/>
          <metric_log remove="1"/>
          <asynchronous_metric_log remove="1"/>
          <query_log remove="1"/>
          <part_log remove="1"/>
          <processors_profile_log remove="1"/>
          <query_metric_log remove="1"/>
          <error_log remove="1"/>
          <latency_log remove="1"/>
      </clickhouse>
    EOF
    # ClickHouse's built-in Prometheus endpoint, scraped by the annotation-driven
    # kubernetes-pods job (pod annotations below). Gives the DB checks and the
    # ClickHouseDown alert a signal (software-currency design, Groundwork).
    # Measured on a scratch 26.9.14.10 pod: about 1,300 series with events off,
    # 2,884 with them on (1,586 ProfileEvents counters, mostly zero). Events and
    # errors stay off until a dashboard or alert needs them.
    "prometheus.xml" = <<-EOF
      <clickhouse>
          <prometheus>
              <endpoint>/metrics</endpoint>
              <port>9363</port>
              <metrics>true</metrics>
              <events>false</events>
              <asynchronous_metrics>true</asynchronous_metrics>
              <errors>false</errors>
          </prometheus>
      </clickhouse>
    EOF
    # ClickHouse 26.8 changed the default of input_format_read_datetime_number_as_raw_value
    # to 0: a bare JSON integer for a DateTime64 column is now read as Unix SECONDS.
    # Rybbit inserts session replay events with timestamp = rrweb milliseconds as a JSON
    # number, so every row landed 1000x in the future (saturated at 9999-12-31) and the
    # 90-day replay TTL never fired (infra#206). 1 restores the pre-26.8 reading (raw
    # ticks), which is what Rybbit is written against. Rybbit and Vector both use the
    # default user; nothing here sends integer seconds to a DateTime64 column.
    "profile.xml" = <<-EOF
      <clickhouse>
          <profiles>
              <default>
                  <input_format_read_datetime_number_as_raw_value>1</input_format_read_datetime_number_as_raw_value>
              </default>
          </profiles>
      </clickhouse>
    EOF
  }
}

resource "kubernetes_deployment" "clickhouse" {
  metadata {
    name      = "clickhouse"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      app  = "clickhouse"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "clickhouse"
      }
    }
    template {
      metadata {
        labels = {
          app = "clickhouse"
        }
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9363"
          "prometheus.io/path"   = "/metrics"
        }
      }
      spec {
        priority_class_name = local.rg.class
        security_context {
          run_as_user  = 101
          run_as_group = 101
          fs_group     = 101
        }
        container {
          name = "clickhouse"
          # Exact pin, owned by Terraform (not in lifecycle.ignore_changes).
          # Parts written on 26.x cannot be read by 25.x (Map/JSON/String
          # serialization changes), so dump clickhouse.events in Native format
          # before bumping, and keep each hop within ClickHouse's one-year
          # compatibility window.
          image = "clickhouse/clickhouse-server:26.11.22.26"
          env {
            name  = "CLICKHOUSE_DB"
            value = local.clickhouse_db
          }
          env {
            name = "CLICKHOUSE_PASSWORD"
            value_from {
              secret_key_ref {
                name = "rybbit-secrets"
                key  = "clickhouse_password"
              }
            }
          }
          port {
            name           = "clickhouse"
            protocol       = "TCP"
            container_port = 8123
          }
          port {
            name           = "metrics"
            protocol       = "TCP"
            container_port = 9363
          }
          # Liveness killed ClickHouse mid-load after 137-158 s while the disk was slow after a cold start (2026-12-30).
          # Up to 10 min (120 x 5 s) to start before liveness takes over.
          startup_probe {
            http_get {
              path = "/ping"
              port = 8123
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 120
          }
          liveness_probe {
            http_get {
              path = "/ping"
              port = 8123
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/ping"
              port = 8123
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          volume_mount {
            name       = "data"
            mount_path = "/var/lib/clickhouse"
          }
          volume_mount {
            name       = "memory-config"
            mount_path = "/etc/clickhouse-server/config.d/memory.xml"
            sub_path   = "memory.xml"
          }
          volume_mount {
            name       = "memory-config"
            mount_path = "/etc/clickhouse-server/config.d/prometheus.xml"
            sub_path   = "prometheus.xml"
          }
          volume_mount {
            name       = "memory-config"
            mount_path = "/etc/clickhouse-server/users.d/profile.xml"
            sub_path   = "profile.xml"
          }
          resources {
            requests = {
              cpu    = "500m"
              memory = "1Gi"
            }
            limits = {
              memory = "1536Mi"
            }
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.clickhouse_data_proxmox.metadata[0].name
          }
        }
        volume {
          name = "memory-config"
          config_map {
            name = kubernetes_config_map.clickhouse_memory.metadata[0].name
          }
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
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "clickhouse" {
  metadata {
    name      = "clickhouse"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      "app" = "clickhouse"
    }
  }

  spec {
    selector = {
      app = "clickhouse"
    }
    port {
      name        = "http"
      target_port = 8123
      port        = 8123
      protocol    = "TCP"
    }
    # Native protocol, for clickhouse-client (the backup CronJob below). The
    # server already listens on 9000; only the Service lacked the port.
    port {
      name        = "native"
      target_port = 9000
      port        = 9000
      protocol    = "TCP"
    }
  }
}

# CronJob to truncate ClickHouse system log tables every 6 hours.
# These tables grow unboundedly on NFS and trigger CPU-heavy background merges.
resource "kubernetes_cron_job_v1" "clickhouse_truncate_logs" {
  metadata {
    name      = "clickhouse-truncate-logs"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
  }
  spec {
    schedule                      = "0 */6 * * *"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1
    job_template {
      metadata {}
      spec {
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "OnFailure"
            container {
              name  = "truncate"
              image = "curlimages/curl:8.24.0"
              env {
                name = "CLICKHOUSE_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "rybbit-secrets"
                    key  = "clickhouse_password"
                  }
                }
              }
              # The password goes in a header from the env, so neither the
              # Job spec nor the state holds it (ADR-0046).
              command = [
                "sh", "-c",
                join(" && ", [
                  "curl -s -H 'X-ClickHouse-User: default' -H \"X-ClickHouse-Key: $CLICKHOUSE_PASSWORD\" 'http://clickhouse.rybbit.svc.cluster.local:8123/' -d 'TRUNCATE TABLE IF EXISTS system.metric_log'",
                  "curl -s -H 'X-ClickHouse-User: default' -H \"X-ClickHouse-Key: $CLICKHOUSE_PASSWORD\" 'http://clickhouse.rybbit.svc.cluster.local:8123/' -d 'TRUNCATE TABLE IF EXISTS system.trace_log'",
                  "curl -s -H 'X-ClickHouse-User: default' -H \"X-ClickHouse-Key: $CLICKHOUSE_PASSWORD\" 'http://clickhouse.rybbit.svc.cluster.local:8123/' -d 'TRUNCATE TABLE IF EXISTS system.text_log'",
                  "curl -s -H 'X-ClickHouse-User: default' -H \"X-ClickHouse-Key: $CLICKHOUSE_PASSWORD\" 'http://clickhouse.rybbit.svc.cluster.local:8123/' -d 'TRUNCATE TABLE IF EXISTS system.asynchronous_metric_log'",
                  "curl -s -H 'X-ClickHouse-User: default' -H \"X-ClickHouse-Key: $CLICKHOUSE_PASSWORD\" 'http://clickhouse.rybbit.svc.cluster.local:8123/' -d 'TRUNCATE TABLE IF EXISTS system.query_log'",
                  "curl -s -H 'X-ClickHouse-User: default' -H \"X-ClickHouse-Key: $CLICKHOUSE_PASSWORD\" 'http://clickhouse.rybbit.svc.cluster.local:8123/' -d 'TRUNCATE TABLE IF EXISTS system.part_log'",
                  "echo 'System logs truncated'"
                ])
              ]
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

# Daily logical backup of ClickHouse to the PVE NFS share
# (192.168.1.127:/srv/nfs/clickhouse-backup). Software-currency groundwork
# (docs/plans/2026-10-09-software-currency-design.md): the pre-upgrade
# snapshot step needs a backup to run before a ClickHouse bump.
#
# Each run writes /backup/<UTC yyyymmdd-hhmm>/ with, per user table, the
# schema (<db>.<table>.sql, from SHOW CREATE) and the data in Native format
# (<db>.<table>.native.zst, zstd; .native.gz before 2026-11-20), plus VERSION, counts.tsv and SHA256SUMS. Before
# the directory is written, the job restores the whole dump into
# clickhouse-local from the same image and checks every table's row count, so
# a dump that does not read back never lands. 14-day retention. Restore:
# docs/runbooks/restore-clickhouse.md.
#
# The image must match the server tag above: Native files and SHOW CREATE
# output are read back by the same release that wrote them.
module "nfs_clickhouse_backup" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "rybbit-clickhouse-backup-host"
  namespace          = kubernetes_namespace.rybbit.metadata[0].name
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/clickhouse-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_cron_job_v1" "clickhouse_backup" {
  metadata {
    name      = "clickhouse-backup"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "daily" means every night.
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "daily"
    }
  }
  spec {
    concurrency_policy = "Forbid"
    schedule           = "10 1 * * *"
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
            container {
              name  = "clickhouse-backup"
              image = "clickhouse/clickhouse-server:26.11.22.26"
              env {
                name  = "CH_HOST"
                value = "${kubernetes_service.clickhouse.metadata[0].name}.${kubernetes_namespace.rybbit.metadata[0].name}.svc.cluster.local"
              }
              env {
                name  = "PUSHGATEWAY"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "CLICKHOUSE_PASSWORD"
                value_from {
                  secret_key_ref {
                    name = "rybbit-secrets"
                    key  = "clickhouse_password"
                  }
                }
              }
              command = ["/bin/bash", "-c", <<-EOT
                set -eu
                # Runs in the clickhouse-server image that matches the server. Dumps every
                # user table (schema as SQL, data in Native format), restores the dump into
                # clickhouse-local to prove it reads back, then writes it to NFS.
                #
                # Tables in CHUNKED (session_replay_events, ~99.9% of the bytes) are dumped
                # one UTC day at a time into a content store shared by every run,
                # /backup/chunks/<db>.<table>/<day>-<rows>-<fp>.native.zst, where fp is
                # sum(cityHash64) over the day's key columns. A day already in the store is
                # reused, not dumped or restored again, so nightly time and new bytes track
                # the days that changed, not the 90-day replay window (infra#215). Each run
                # directory lists the chunks it is made of in chunks.tsv. Chunks no retained
                # run lists are deleted. On Sundays every reused chunk is checked against its
                # .sha256 sidecar; a chunk that fails is set aside and dumped again.
                CHUNKED=" clickhouse.session_replay_events "
                CHUNK_KEY="cityHash64(session_id, sequence_number, timestamp)"
                ch() { clickhouse-client --host "$CH_HOST" --port 9000 --user default --password "$CLICKHOUSE_PASSWORD" "$@" < /dev/null; }
                t0=$(date -u +%s)
                TS=$(date -u +%Y%m%d-%H%M)
                sunday=0; [ "$(date -u +%u)" = 7 ] && sunday=1
                work=/tmp/dump
                store=/backup/chunks
                mkdir -p "$work/new" "$store"
                ch -q "SELECT version()" > "$work/VERSION"
                ch -q "SELECT name FROM system.databases WHERE name NOT IN ('system', 'information_schema', 'INFORMATION_SCHEMA') ORDER BY name FORMAT TSV" > "$work/databases"
                ch -q "SELECT database, name, engine LIKE '%MergeTree' OR engine IN ('Log', 'TinyLog', 'StripeLog', 'Memory') FROM system.tables WHERE database NOT IN ('system', 'information_schema', 'INFORMATION_SCHEMA') AND NOT is_temporary ORDER BY database, name FORMAT TSV" > "$work/tables.tsv"
                # counts.tsv: rows per table at dump time (the record). checks.tsv: rows the
                # restore check must find (the whole table, or a chunked table's new days).
                # chunks.tsv: db, table, day, rows, chunk path under /backup, sha256.
                # new.tsv: chunks dumped tonight (db, table, chunk path, local file).
                : > "$work/counts.tsv"; : > "$work/checks.tsv"; : > "$work/chunks.tsv"; : > "$work/new.tsv"
                reused=0; dumped=0
                while read -r db; do
                  ch -q "SHOW CREATE DATABASE \`$db\` FORMAT TSVRaw" > "$work/$db.database.sql"
                done < "$work/databases"
                while IFS="$(printf '\t')" read -r db t hasdata; do
                  ch -q "SHOW CREATE TABLE \`$db\`.\`$t\` FORMAT TSVRaw" > "$work/$db.$t.sql"
                  if [ "$hasdata" = 1 ]; then
                    # Replacing/Aggregating/Collapsing/Summing engines fold rows
                    # with the same key when a part is written, so the restore's
                    # single INSERT keeps fewer rows than a plain count() of a
                    # source with unmerged parts (16 vs 14 on 2026-11-10). FINAL
                    # counts what the table holds after merging.
                    final=""
                    case "$(ch -q "SELECT engine FROM system.tables WHERE database = '$db' AND name = '$t'")" in
                      Replacing*|Aggregating*|Collapsing*|VersionedCollapsing*|Summing*|Coalescing*|Graphite*) final=FINAL ;;
                    esac
                    n=$(ch -q "SELECT count() FROM \`$db\`.\`$t\` $final")
                    printf '%s\t%s\t%s\n' "$db" "$t" "$n" >> "$work/counts.tsv"
                    case "$CHUNKED" in
                      *" $db.$t "*)
                        mkdir -p "$store/$db.$t" "$work/new/$db.$t"
                        ch -q "SELECT toDate(timestamp) AS d, count(), lower(hex(sum($CHUNK_KEY))) FROM \`$db\`.\`$t\` GROUP BY d ORDER BY d FORMAT TSV" > "$work/$db.$t.days"
                        want=0
                        while IFS="$(printf '\t')" read -r day rows fp; do
                          rel="chunks/$db.$t/$day-$rows-$fp.native.zst"
                          if [ -s "/backup/$rel" ] && [ -s "/backup/$rel.sha256" ] && [ "$sunday" = 1 ]; then
                            if [ "$(sha256sum < "/backup/$rel" | cut -d' ' -f1)" != "$(cat "/backup/$rel.sha256")" ]; then
                              echo "chunk $rel fails its sha256, setting it aside and dumping the day again"
                              mv "/backup/$rel" "/backup/$rel.corrupt-$TS"
                            fi
                          fi
                          if [ -s "/backup/$rel" ] && [ -s "/backup/$rel.sha256" ]; then
                            sum=$(cat "/backup/$rel.sha256"); reused=$((reused + 1))
                          else
                            # zstd written by the client itself, not gzip -6 (infra#214).
                            loc="$work/new/$db.$t/$day-$rows-$fp.native.zst"
                            ch -q "SELECT * FROM \`$db\`.\`$t\` WHERE toDate(timestamp) = '$day' INTO OUTFILE '$loc' COMPRESSION 'zstd' LEVEL 3 FORMAT Native"
                            sum=$(sha256sum < "$loc" | cut -d' ' -f1)
                            printf '%s\t%s\t%s\t%s\n' "$db" "$t" "$rel" "$loc" >> "$work/new.tsv"
                            want=$((want + rows)); dumped=$((dumped + 1))
                          fi
                          printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$db" "$t" "$day" "$rows" "$rel" "$sum" >> "$work/chunks.tsv"
                        done < "$work/$db.$t.days"
                        printf '%s\t%s\t%s\n' "$db" "$t" "$want" >> "$work/checks.tsv"
                        ;;
                      *)
                        # zstd written by the client itself, not gzip -6 (single-threaded,
                        # the dump's bottleneck before infra#214). file() in the restore
                        # check picks the codec from the .zst extension.
                        ch -q "SELECT * FROM \`$db\`.\`$t\` INTO OUTFILE '$work/$db.$t.native.zst' COMPRESSION 'zstd' LEVEL 3 FORMAT Native"
                        printf '%s\t%s\t%s\n' "$db" "$t" "$n" >> "$work/checks.tsv"
                        ;;
                    esac
                  fi
                done < "$work/tables.tsv"
                echo "chunks: $dumped dumped, $reused reused"

                # Restore check: tables that hold data first, then everything else (views).
                # A chunked table gets only tonight's new chunks; reused ones were read
                # back on the night they were written.
                r="$work/restore.sql"
                : > "$r"
                while read -r db; do
                  [ "$db" = default ] || { cat "$work/$db.database.sql"; echo ";"; } >> "$r"
                done < "$work/databases"
                for pass in 1 0; do
                  while IFS="$(printf '\t')" read -r db t hasdata; do
                    [ "$hasdata" = "$pass" ] || continue
                    { cat "$work/$db.$t.sql"; echo ";"; } >> "$r"
                    [ "$hasdata" = 1 ] || continue
                    if [ -f "$work/$db.$t.native.zst" ]; then
                      echo "INSERT INTO \`$db\`.\`$t\` SELECT * FROM file('$work/$db.$t.native.zst', 'Native');" >> "$r"
                    else
                      while IFS="$(printf '\t')" read -r cdb ct rel loc; do
                        if [ "$cdb.$ct" = "$db.$t" ]; then echo "INSERT INTO \`$db\`.\`$t\` SELECT * FROM file('$loc', 'Native');" >> "$r"; fi
                      done < "$work/new.tsv"
                    fi
                  done < "$work/tables.tsv"
                done
                # clickhouse-local caps itself at 0.9 x the container limit. By default it
                # measures usage from the cgroup, which counts the page cache of the NFS
                # dump it reads and the parts it writes, so a big dump hit that cap with
                # little real memory in use (infra#205). Count its own allocations instead,
                # and squash inserts into 32 MiB blocks on one thread rather than 256 MiB
                # ones. Even so the process RSS it caps on reached ~920 MiB on a 1.9 GB
                # session_replay_events dump, so the container limit is 2Gi (infra#208).
                printf '<clickhouse><memory_worker_use_cgroup>0</memory_worker_use_cgroup></clickhouse>\n' > "$work/local.xml"
                chl() { clickhouse-local -C "$work/local.xml" --path /tmp/restore --max_threads=1 --max_insert_threads=1 --min_insert_block_size_rows=0 --min_insert_block_size_bytes=33554432 "$@" < /dev/null; }
                chl --queries-file "$r"
                fail=0
                while IFS="$(printf '\t')" read -r db t n; do
                  got=$(chl -q "SELECT count() FROM \`$db\`.\`$t\`")
                  echo "table $db.$t want>=$n restored=$got"
                  [ "$got" -ge "$n" ] || fail=1
                done < "$work/checks.tsv"
                [ "$fail" -eq 0 ] || { echo "restore check failed, not writing the backup"; exit 1; }

                # New chunks go into the store first (each under a temporary name, then
                # renamed), so a run directory never lists a chunk that is not there.
                newbytes=0
                while IFS="$(printf '\t')" read -r db t rel loc; do
                  cp "$loc" "/backup/$rel.partial"
                  sha256sum < "$loc" | cut -d' ' -f1 > "/backup/$rel.sha256"
                  mv "/backup/$rel.partial" "/backup/$rel"
                  newbytes=$((newbytes + $(stat -c %s "$loc")))
                done < "$work/new.tsv"

                out=/backup/$TS
                mkdir -p "$out.partial"
                cp "$work"/*.sql "$work/VERSION" "$work/databases" "$work/tables.tsv" "$work/counts.tsv" "$work/chunks.tsv" "$out.partial/"
                cp "$work"/*.native.zst "$out.partial/" 2>/dev/null || true
                rm -f "$out.partial/restore.sql"
                (cd "$out.partial" && sha256sum * > SHA256SUMS)
                mv "$out.partial" "$out"
                find /backup -mindepth 1 -maxdepth 1 -type d -name '20*' -mtime +14 -exec rm -rf {} +
                find /backup -mindepth 1 -maxdepth 1 -type d -name '*.partial' -mtime +1 -exec rm -rf {} +
                # Chunk GC: delete chunks no retained run directory lists. The 3 h guard
                # spares chunks a concurrent manual run has stored but not yet listed.
                cat /backup/20*/chunks.tsv 2>/dev/null | cut -f5 | sort -u > "$work/referenced"
                [ -s "$work/referenced" ] && find "$store" -type f -name '*.native.zst' -mmin +180 | while read -r f; do
                  grep -qxF "$(printf '%s' "$f" | sed 's|^/backup/||')" "$work/referenced" || { echo "chunk gc: $f"; rm -f "$f" "$f.sha256"; }
                done
                find "$store" -type f \( -name '*.partial' -o -name '*.corrupt-*' \) -mtime +14 -exec rm -f {} +

                dur=$(( $(date -u +%s) - t0 ))
                bytes=$(( $(du -sb "$out" | cut -f1) + newbytes ))
                storebytes=$(du -sb "$store" | cut -f1)
                echo "backup written: $out ($bytes bytes new, chunk store $storebytes bytes, $dur s)"; ls -l "$out"
                printf 'backup_duration_seconds %s\nbackup_output_bytes %s\nbackup_chunk_store_bytes %s\nbackup_chunks_dumped %s\nbackup_chunks_reused %s\nbackup_last_success_timestamp %s\n' "$dur" "$bytes" "$storebytes" "$dumped" "$reused" "$(date -u +%s)" > /tmp/metrics
                wget -qO- --post-file=/tmp/metrics "$PUSHGATEWAY/metrics/job/clickhouse-backup" || echo "pushgateway push failed"
              EOT
              ]
              resources {
                requests = {
                  cpu    = "50m"
                  memory = "256Mi"
                }
                limits = {
                  memory = "2Gi"
                }
              }
              volume_mount {
                name       = "backup"
                mount_path = "/backup"
              }
            }
            volume {
              name = "backup"
              persistent_volume_claim {
                claim_name = module.nfs_clickhouse_backup.claim_name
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

# Ensure the rybbit Postgres database exists before the app starts. The rybbit
# ROLE is managed elsewhere (Vault/ESO) and has CREATEDB; the DATABASE itself
# was missing after a past CNPG rebuild (role survived, db did not), so
# rybbit's node-cron logged 'database "rybbit" does not exist' every minute
# (found via Loki 2026-06-06). Idempotent: connect as rybbit to the default
# 'postgres' db and CREATE DATABASE only if absent. Self-contained — uses the
# rybbit password from rybbit-secrets (no root creds needed).
resource "kubernetes_job" "db_init" {
  metadata {
    name      = "rybbit-db-init"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
  }
  spec {
    template {
      metadata {}
      spec {
        container {
          name  = "db-init"
          image = "postgres:19.0-alpine"
          command = [
            "sh", "-c",
            <<-EOT
              set -e
              psql -h ${var.postgresql_host} -U rybbit -d postgres -tc "SELECT 1 FROM pg_database WHERE datname='rybbit'" | grep -q 1 || \
                psql -h ${var.postgresql_host} -U rybbit -d postgres -c "CREATE DATABASE rybbit OWNER rybbit"
              echo "rybbit database ensured"
            EOT
          ]
          env {
            name = "PGPASSWORD"
            value_from {
              secret_key_ref {
                name = "rybbit-secrets"
                key  = "postgres_password"
              }
            }
          }
        }
        restart_policy = "Never"
      }
    }
    backoff_limit = 3
  }
  wait_for_completion = true
  timeouts {
    create = "2m"
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno mutates the pod dns_config (ndots) on
    # admission; ignore it so a completed job doesn't show perpetual drift.
    ignore_changes = [spec[0].template[0].spec[0].dns_config]
  }
  depends_on = [kubernetes_manifest.external_secret]
}

resource "kubernetes_deployment" "rybbit" {
  depends_on = [kubernetes_job.db_init]
  metadata {
    name      = "rybbit"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      app  = "rybbit"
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
        app = "rybbit"
      }
    }
    template {
      metadata {
        labels = {
          app = "rybbit"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432,clickhouse.rybbit:8123"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          image = "ghcr.io/rybbit-io/rybbit-backend:v2.10.0"
          name  = "rybbit"

          env {
            name  = "NODE_ENV"
            value = "production"
          }
          env {
            name  = "CLICKHOUSE_HOST"
            value = "http://clickhouse.rybbit.svc.cluster.local:8123"
          }
          env {
            name  = "CLICKHOUSE_DB"
            value = local.clickhouse_db
          }
          env {
            name  = "CLICKHOUSE_USER"
            value = "default"
          }
          env {
            name = "CLICKHOUSE_PASSWORD"
            value_from {
              secret_key_ref {
                name = "rybbit-secrets"
                key  = "clickhouse_password"
              }
            }
          }
          env {
            name  = "POSTGRES_HOST"
            value = var.postgresql_host
          }
          env {
            name  = "POSTGRES_PORT"
            value = "5432"
          }
          env {
            name  = "POSTGRES_DB"
            value = "rybbit"
          }
          env {
            name  = "POSTGRES_USER"
            value = "rybbit"
          }
          env {
            name = "POSTGRES_PASSWORD"
            value_from {
              secret_key_ref {
                name = "rybbit-secrets"
                key  = "postgres_password"
              }
            }
          }
          env {
            name  = "BASE_URL"
            value = "https://rybbit.viktorbarzin.me"
          }
          env {
            name  = "DISABLE_SIGNUP"
            value = var.rybbit_signup_open ? "false" : "true"
          }
          # Rybbit 2.9 keeps sessions, sticky identity and bot counters in
          # Redis; without it every call waits for an ioredis timeout.
          env {
            name  = "REDIS_HOST"
            value = var.redis_host
          }
          env {
            name  = "REDIS_PORT"
            value = "6379"
          }
          # Rybbit 2.9.3 reads no Redis username, so it stays on the default
          # user with default's Vault password (rybbit-redis below). While
          # default is nopass, ioredis logs Redis's one-argument AUTH error as
          # a warning and stays connected; after B40 R4 the password is
          # default's. Not optional: a pod started before ESO has written the
          # key waits for it.
          env {
            name = "REDIS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "rybbit-redis"
                key  = "password"
              }
            }
          }
          env {
            name = "BETTER_AUTH_SECRET"
            value_from {
              secret_key_ref {
                name = module.better_auth_secret.secret_name
                key  = "BETTER_AUTH_SECRET"
              }
            }
          }
          env {
            name  = "AUTH_ENABLED"
            value = "true"
          }
          port {
            container_port = 3001
          }
          # Liveness killed the backend mid-migrations after 137 s while the disk was slow after a cold start (2026-12-30).
          # Up to 10 min (120 x 5 s) to start before liveness takes over.
          startup_probe {
            http_get {
              path = "/api/health"
              port = 3001
            }
            period_seconds    = 5
            timeout_seconds   = 5
            failure_threshold = 120
          }
          liveness_probe {
            http_get {
              path = "/api/health"
              port = 3001
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/api/health"
              port = 3001
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "25m"
              memory = "384Mi"
            }
            limits = {
              memory = "384Mi"
            }
          }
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
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "rybbit" {
  metadata {
    name      = "rybbit"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      "app" = "rybbit"
    }
  }

  spec {
    selector = {
      "app" = "rybbit"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3001
    }
  }
}

resource "kubernetes_deployment" "rybbit-client" {
  metadata {
    name      = "rybbit-client"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      app  = "rybbit-client"
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 1
    selector {
      match_labels = {
        app = "rybbit-client"
      }
    }
    template {
      metadata {
        labels = {
          app = "rybbit-client"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "rybbit.rybbit:80"
        }
      }
      spec {
        priority_class_name = local.rg.class
        container {
          name  = "rybbit-client"
          image = "ghcr.io/rybbit-io/rybbit-client:v2.10.0"
          env {
            name  = "NODE_ENV"
            value = "production"
          }
          env {
            name  = "DISABLE_SIGNUP"
            value = "true"
          }
          port {
            name           = "rybbit-client"
            protocol       = "TCP"
            container_port = 3002
          }
          liveness_probe {
            http_get {
              path = "/"
              port = 3002
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 5
          }
          readiness_probe {
            http_get {
              path = "/"
              port = 3002
            }
            initial_delay_seconds = 5
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "192Mi"
            }
            limits = {
              memory = "192Mi"
            }
          }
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
    ]
  }
}

resource "kubernetes_service" "rybbit-client" {
  metadata {
    name      = "rybbit-client"
    namespace = kubernetes_namespace.rybbit.metadata[0].name
    labels = {
      "app" = "rybbit-client"
    }
  }

  spec {
    selector = {
      "app" = "rybbit-client"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3002
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  auth            = "required"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.rybbit.metadata[0].name
  name            = "rybbit"
  service_name    = "rybbit-client"
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Rybbit"
    "gethomepage.dev/description"  = "Web analytics"
    "gethomepage.dev/icon"         = "rybbit.png"
    "gethomepage.dev/group"        = "Finance & Personal"
    "gethomepage.dev/pod-selector" = ""
  }
}

module "ingress-api" {
  source = "../../modules/kubernetes/ingress_factory"
  # Analytics tracker beacon — public websites embed Rybbit's /api/script.js
  # and post events to /api/event. Forward-auth would 302 every tracking
  # request and break analytics collection. Rybbit's site_id is the gate.
  # auth = "none": Analytics tracker API — public websites embed /api/script.js and POST events; forward-auth breaks tracking collection.
  auth            = "none"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.rybbit.metadata[0].name
  name            = "rybbit-api"
  homepage_group  = "Finance & Personal"
  host            = "rybbit"
  service_name    = "rybbit"
  ingress_path    = ["/api"]
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00
