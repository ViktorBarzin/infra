variable "tls_secret_name" {}
variable "tier" { type = string }
variable "restart_group" {
  type = object({ group = string, class = string, gpu_class = string, hub = bool, ns_labels = map(string), ns_annotations = map(string) })
}
variable "nfs_server" { type = string }

resource "kubernetes_namespace" "redis" {
  metadata {
    name = "redis"
    labels = merge({
      tier = var.tier
    }, var.restart_group.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

#### Redis — SINGLE standalone instance (reverted from 3-node Sentinel HA 2026-05-30)
#
# History: a 3-node StatefulSet + Sentinel + HAProxy (the "redis-v2" rework of
# 2026-04-19, beads code-v2b) was built to eliminate the 2-sentinel split-brain
# of the 2026-04-19 PM incident. It STILL split-brained on 2026-05-30:
# redis-v2-0 booted during a network partition, hit the init script's
# "pod-0 is always the bootstrap master" fallback, and became a SECOND master
# alongside the sentinel-elected redis-v2-2. HAProxy's `expect rstring
# role:master` matched BOTH, so it round-robined client connections across
# both masters — Immich enqueued BullMQ jobs on one instance while its workers
# blocked-popped on the other, wedging every queue (new-upload thumbnails 404'd
# cluster-wide). Third Redis HA incident in ~6 weeks.
#
# Decision (Viktor, 2026-05-30): revert to a SINGLE instance. A homelab
# cache/broker does not need HA; a few seconds of downtime on a pod restart is
# an acceptable trade for structurally removing the entire split-brain class
# (no sentinel quorum, no second master, no HAProxy master fan-out).
#
# eviction policy `volatile-lru` (was `allkeys-lru`): the instance is shared by
# ~15 consumers split between CACHES (want LRU eviction of disposable keys) and
# QUEUES (Immich BullMQ `bull:*`, Celery `_kombu:*` — must NEVER be evicted or
# jobs vanish). `volatile-lru` evicts only keys that carry a TTL (caches set
# them) and never touches TTL-less keys (queue jobs), so it serves both
# correctly in one instance. Backstop: PrometheusRule RedisMemoryHigh (>80%)
# in the monitoring stack — if it ever fills with non-volatile keys, writes
# error like noeviction, and we want to know before that happens.
#
# Service name `redis-master.redis.svc.cluster.local:6379` is UNCHANGED so all
# ~15 consumers keep working without edits — it now selects the redis pod
# directly instead of HAProxy. Confirmed (2026-05-30) no consumer used the
# Sentinel port (26379); Nextcloud dropped its in-process sentinel query in the
# 2026-04-19 rework. Pattern mirrors the MySQL standalone (memory 711).

resource "kubernetes_config_map" "redis_v2_conf" {
  metadata {
    name      = "redis-v2-conf"
    namespace = kubernetes_namespace.redis.metadata[0].name
  }
  data = {
    "redis.conf" = <<-EOT
      bind 0.0.0.0 -::*
      port 6379
      protected-mode no
      dir /data

      maxmemory 640mb
      # volatile-lru: evict only keys WITH a TTL (caches) under memory
      # pressure; never evict TTL-less keys (Immich BullMQ + Celery jobs).
      # See the header comment for the full rationale. Was allkeys-lru, which
      # silently evicted queue jobs.
      maxmemory-policy volatile-lru

      # RDB auto-snapshots cut to ONE lazy save point (2026-08-16, code-oflt).
      # Was `save 900 1 / 300 100 / 60 10000`. With `appendonly yes` Redis
      # recovers from appendonlydir/ and never reads dump.rdb, so the old
      # cadence wrote a full copy of the dataset that nothing read back.
      # Measured over this pod's 8.9-day life: rdb_saves=3462 (~390/day, the
      # `save 60 10000` rule saturating its 60s floor — 19 saves in one
      # sampled hour) against 155.6 GB written by the redis process, of which
      # RDB is ~131 GB (~14.7 GB/day) and AOF ~25 GB (~2.8 GB/day). At device
      # level this PVC (dm-266) averaged 18.3 GB/day over 30d on the
      # IOPS-bound sdc RAID1, and redis is essentially all of it.
      #
      # `save 3600 1` keeps ~94% of that saving (~24 dumps/day) while keeping
      # two properties that `save ""` gives up:
      #   1. dump.rdb stays <=1h stale instead of <=7 days (the weekly backup
      #      CronJob's interval). That only matters when the AOF will not
      #      load, which has happened here — the 2026-05-26 node2 unclean
      #      reboot corrupted an incremental AOF, which is why
      #      aof-load-corrupt-tail-max-size exists below. That knob only
      #      tolerates <=1KB of tail garbage; past that the operator boots
      #      from dump.rdb.
      #   2. Redis performs a final blocking SAVE on clean SIGTERM only when
      #      at least one save point is configured, so every pod roll leaves
      #      a fresh dump.rdb rather than a stale one.
      # Durability is unchanged-or-better either way: the AOF caps loss at
      # ~30s (appendfsync below) versus the ~4min the old RDB cadence
      # delivered.
      # Explicit BGSAVE is unaffected by save points, so the weekly
      # redis-backup CronJob below still works. DO NOT restore the old
      # three save points while appendonly is yes.
      save 3600 1
      rdbcompression yes
      rdbchecksum yes
      stop-writes-on-bgsave-error no

      appendonly yes
      # no (was everysec), 2026-12-29 (Viktor: "we can rely more on daily
      # backups. I am not worried about power loss losing some chunks of
      # data"). everysec fsynced the AOF once a second, about 5 physical
      # writes/s on the SAS mirror with the AOF data and journal writes
      # (docs/research/2026-12-29-r730-host-io/sas.md). With no, Redis writes
      # the AOF and the kernel writes it back, about every 30 s. Cost: a node
      # crash or power loss loses up to ~30 s of writes instead of ~1 s. A
      # Redis crash alone loses nothing (the data is in the page cache), and
      # a clean shutdown still fsyncs. A crash leaves a truncated AOF, which
      # aof-load-truncated below loads. Dynamic: CONFIG SET applies it, but
      # checksum/conf rolls the pod on any change here.
      appendfsync no
      no-appendfsync-on-rewrite no
      auto-aof-rewrite-percentage 200
      # 1gb (was 128mb), 2026-12-10. A rewrite writes the whole dataset again
      # as a new base file (~43 MB). With 128mb it fired every time the AOF
      # reached 3x the base, 64 times a day, ~2.7 GB/day for no gain. The tv
      # app sends ~98% of the AOF bytes (HSET + PEXPIREAT on tv:chan:f:*,
      # XADD on tv:v1:channels:writes), ~6 GB/day. At 1gb a rewrite comes
      # every few hours. Cost: the AOF grows to ~1 GB on the 5Gi PVC, and a
      # restart replays up to ~1 GB of commands (seconds; the probes accept
      # the LOADING reply). Dynamic: CONFIG SET applies it without a restart.
      auto-aof-rewrite-min-size 1gb
      aof-load-truncated yes
      aof-use-rdb-preamble yes
      # Allow loading an AOF with up to 1KB of garbage at the tail (post-2026-05-26
      # node2 unclean reboot corrupted an incremental AOF; without this redis
      # crashlooped). Redis truncates the corrupted tail and continues.
      aof-load-corrupt-tail-max-size 1024

      timeout 0
      tcp-keepalive 300
      tcp-backlog 511
      databases 16

      loglevel notice

      # ACL users (B40, acl.tf; runbook docs/runbooks/redis-acl.md). The file
      # is on the data PVC. The acl-seed init container writes the first one,
      # because Redis does not start when its aclfile is missing; after that
      # redis-acl-sync keeps it (ACL SETUSER, then ACL SAVE). aclfile cannot be
      # set at runtime, so adding this line restarted Redis once.
      aclfile /data/acl/users.acl
    EOT
  }
}

resource "kubernetes_service" "redis_v2_headless" {
  metadata {
    name      = "redis-v2-headless"
    namespace = kubernetes_namespace.redis.metadata[0].name
    labels = {
      app = "redis-v2"
    }
  }
  spec {
    cluster_ip                  = "None"
    publish_not_ready_addresses = false
    selector = {
      app = "redis-v2"
    }
    port {
      name = "redis"
      port = 6379
    }
    port {
      name = "exporter"
      port = 9121
    }
  }
}

# Stable client-facing service for all ~15 Redis consumers.
# Name/DNS (redis-master.redis.svc.cluster.local) unchanged across the HA
# teardown; now selects the redis pod directly (HAProxy removed).
resource "kubernetes_service" "redis_master" {
  metadata {
    name      = "redis-master"
    namespace = kubernetes_namespace.redis.metadata[0].name
    labels = {
      app = "redis-v2"
    }
  }
  spec {
    # Publish the pod before it is Ready. Pod readiness needs EVERY container
    # ready, the redis_exporter sidecar included, and with one replica there
    # is no other endpoint to fail over to. On 2026-12-14 the pod moved to
    # k8s-node5 during a kured drain of node4: redis was serving at 03:40, but
    # the exporter image waited 13m43s in node5's serialized pull queue, so
    # the Service had no endpoint until 03:53 and every client (Anubis,
    # Immich, Celery brokers...) got "connection refused" for 16 min instead
    # of ~2. Unpublished, a not-ready redis is unreachable anyway; published,
    # clients reach it as soon as it listens (during AOF load they get
    # LOADING, which they retry like a refused connection).
    publish_not_ready_addresses = true
    selector = {
      app = "redis-v2"
    }
    port {
      name        = "redis"
      port        = 6379
      target_port = 6379
    }
  }
}

module "nfs_backup_host" {
  source             = "../../../../modules/kubernetes/nfs_volume"
  name               = "redis-backup-host"
  namespace          = kubernetes_namespace.redis.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/redis-backup"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_stateful_set_v1" "redis_v2" {
  metadata {
    name      = "redis-v2"
    namespace = kubernetes_namespace.redis.metadata[0].name
    labels = {
      app = "redis-v2"
      # Declared because the sync-tier-label-from-namespace Kyverno policy
      # stamps it live; without it every apply strips the label and the
      # policy re-adds it (perma-drift that fed provider identity bugs).
      tier = var.tier
    }
  }
  spec {
    service_name = kubernetes_service.redis_v2_headless.metadata[0].name
    replicas     = 1
    # pod_management_policy is immutable on a StatefulSet — kept as "Parallel"
    # (unchanged from the 3-node era) so this revert does NOT force a
    # destroy/recreate of the STS (which would detach the data PVC).
    pod_management_policy = "Parallel"

    selector {
      match_labels = {
        app = "redis-v2"
      }
    }

    template {
      metadata {
        labels = {
          app = "redis-v2"
        }
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9121"
          "checksum/conf"        = sha256(kubernetes_config_map.redis_v2_conf.data["redis.conf"])
        }
      }
      spec {
        priority_class_name = var.restart_group.class
        # 90s (was 30) so a slow AOF/RDB flush finishes cleanly on shutdown
        # instead of self-SIGKILLing at 30 (2026-07-19 shutdown tuning).
        termination_grace_period_seconds = 90

        # Writes /data/acl/users.acl from the redis-acl-seed Secret when it is
        # missing, and refreshes its acl-admin line otherwise (acl_init.sh).
        init_container {
          name    = "acl-seed"
          image   = "docker.io/library/redis:8.12.1-alpine"
          command = ["/bin/sh", "-c", file("${path.module}/acl_init.sh")]
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "acl-seed"
            mount_path = "/seed"
            read_only  = true
          }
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

        container {
          name = "redis"
          # PINNED, and it must stay pinned. `redis:8-alpine` is a floating
          # tag and imagePullPolicy is IfNotPresent, so the version that
          # actually ran was decided by whatever each NODE happened to have
          # cached. On 2026-08-16 a config change rolled this pod from its
          # old node onto k8s-node3, which still had 8.8.0 cached; the AOF
          # base file on the PVC had been written by 8.10.0 (RDB format
          # version 15), so the older binary refused it with "Can't handle
          # RDB format version 15 / AOF loading aborted" and crashlooped.
          # Nothing was corrupted -- an RDB/AOF is simply not readable by a
          # binary older than the one that wrote it, and a floating tag makes
          # that downgrade a coin-flip on every reschedule. An immutable tag
          # removes the whole class. Renovate proposes bumps (never
          # downwards) through the CI rails; check the release notes of a
          # major before it lands.
          image   = "docker.io/library/redis:8.12.1-alpine"
          command = ["redis-server", "/etc/redis/redis.conf"]

          port {
            container_port = 6379
            name           = "redis"
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "768Mi"
            }
            limits = {
              memory = "768Mi"
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "conf"
            mount_path = "/etc/redis"
            read_only  = true
          }

          # Only the probes use this; redis-server ignores it. Not named
          # REDISCLI_AUTH, so a `redis-cli` typed in this container still
          # starts as default. Optional, here and on the exporter: a missing
          # redis-infra-users Secret must never keep Redis from starting.
          env {
            name = "REDIS_PROBE_PASSWORD"
            value_from {
              secret_key_ref {
                name     = kubernetes_manifest.redis_infra_users.manifest.spec.target.name
                key      = "probe"
                optional = true
              }
            }
          }

          liveness_probe {
            exec {
              command = ["sh", "-c", file("${path.module}/probe.sh")]
            }
            initial_delay_seconds = 15
            period_seconds        = 10
            timeout_seconds       = 10
            failure_threshold     = 5
          }
          # ready.sh: probe.sh that also fails while Redis is LOADING (infra#315).
          readiness_probe {
            exec {
              command = ["sh", "-c", file("${path.module}/ready.sh")]
            }
            initial_delay_seconds = 5
            period_seconds        = 5
            timeout_seconds       = 3
            failure_threshold     = 3
          }
        }

        container {
          name  = "exporter"
          image = "docker.io/oliver006/redis_exporter:v1.100.0"

          port {
            container_port = 9121
            name           = "exporter"
          }

          env {
            name  = "REDIS_ADDR"
            value = "redis://localhost:6379"
          }
          # ACL user exporter: INFO, CONFIG GET, SLOWLOG, LATENCY, COMMAND
          # INFO, CLIENT SETNAME and no key access (acl_users.json).
          env {
            name  = "REDIS_USER"
            value = "exporter"
          }
          env {
            name = "REDIS_PASSWORD"
            value_from {
              secret_key_ref {
                name     = kubernetes_manifest.redis_infra_users.manifest.spec.target.name
                key      = "exporter"
                optional = true
              }
            }
          }

          resources {
            requests = {
              cpu    = "10m"
              memory = "32Mi"
            }
            limits = {
              memory = "32Mi"
            }
          }

          liveness_probe {
            http_get {
              path = "/"
              port = 9121
            }
            initial_delay_seconds = 15
            period_seconds        = 30
            timeout_seconds       = 5
          }
        }

        volume {
          name = "conf"
          config_map {
            name = kubernetes_config_map.redis_v2_conf.metadata[0].name
          }
        }
        volume {
          name = "acl-seed"
          secret {
            secret_name = kubernetes_manifest.redis_acl_seed.manifest.spec.target.name
          }
        }
      }
    }

    volume_claim_template {
      metadata {
        name = "data"
        annotations = {
          # NOTE: VCT is immutable on a live StatefulSet — this must match the
          # live value (drifted to 80% out-of-band) or apply fails with
          # "updates to statefulset spec ... forbidden". Don't "fix" to 10%.
          "resize.topolvm.io/threshold"     = "80%"
          "resize.topolvm.io/increase"      = "100%"
          "resize.topolvm.io/storage_limit" = "20Gi"
        }
      }
      spec {
        access_modes = ["ReadWriteOnce"]
        # SAS pool since 2026-11-03 (database engines live there). The live PVC
        # was moved by copy + rebind; this VCT is ignored below, so the value
        # here is the record of where the data is.
        storage_class_name = "proxmox-lvm-encrypted-sas"
        resources {
          requests = {
            storage = "5Gi"
          }
        }
      }
    }
  }

  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,
      # The VCT is immutable on a live StatefulSet (see the annotations note
      # above); ignoring it lets the record above change without a failed apply.
      spec[0].volume_claim_template,
    ]
  }
}

# Weekly backup: copy RDB snapshot to NFS
resource "kubernetes_cron_job_v1" "redis-backup" {
  metadata {
    name      = "redis-backup"
    namespace = kubernetes_namespace.redis.metadata[0].name
    # Run by the Proxmox host's nightly-chain (scripts/nightly-chain.sh), not by
    # this schedule: "sunday" means every night that is a Sunday (UTC).
    annotations = {
      "backup.viktorbarzin.me/nightly-chain" = "sunday"
    }
  }
  spec {
    concurrency_policy        = "Replace"
    failed_jobs_history_limit = 3
    schedule                  = "0 3 * * 0"
    # Suspended since 2026-11-10: nightly-chain starts this with
    # `kubectl create job --from=cronjob/...` after the night's drains and
    # before nfs-mirror copies /srv/nfs, which still updates
    # lastSuccessfulTime for the *BackupStale alerts. The schedule is kept
    # only as documentation of the old time.
    suspend                       = true
    starting_deadline_seconds     = 10
    successful_jobs_history_limit = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 60
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            container {
              name  = "redis-backup"
              image = "redis:8-alpine"
              command = ["/bin/sh", "-c", <<-EOT
                set -eux
                _t0=$(date +%s)
                _rb0=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb0=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)

                TIMESTAMP=$(date +%Y%m%d-%H%M)
                # As the ACL user backup (BGSAVE, SYNC, PSYNC, REPLCONF);
                # redis-cli reads the password from REDISCLI_AUTH. After a
                # refused AUTH redis-cli carries on as default and exits 0,
                # so check the login first: a refusal prints "AUTH failed".
                login=$(redis-cli -h redis-master.redis --no-auth-warning --user backup PING 2>&1)
                [ "$login" = PONG ] || { echo "login as backup failed: $login"; exit 1; }
                # Trigger a fresh RDB save on the master
                redis-cli -h redis-master.redis --no-auth-warning --user backup BGSAVE
                sleep 5
                # Copy the RDB via redis-cli --rdb
                redis-cli -h redis-master.redis --no-auth-warning --user backup --rdb /backup/redis-$TIMESTAMP.rdb
                # Rotate — 28-day retention
                find /backup -name 'redis-*.rdb' -type f -mtime +28 -delete

                _dur=$(($(date +%s) - _t0))
                _rb1=$(awk '/^read_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                _wb1=$(awk '/^write_bytes/{print $2}' /proc/$$/io 2>/dev/null || echo 0)
                echo "=== Backup IO Stats ==="
                echo "duration: $${_dur}s"
                echo "read:    $(( (_rb1 - _rb0) / 1048576 )) MiB"
                echo "written: $(( (_wb1 - _wb0) / 1048576 )) MiB"
                echo "output:  $(ls -lh /backup/redis-$TIMESTAMP.rdb | awk '{print $5}')"

                _out_bytes=$(stat -c%s /backup/redis-$TIMESTAMP.rdb)
                wget -qO- --post-data "backup_duration_seconds $${_dur}
                backup_read_bytes $(( _rb1 - _rb0 ))
                backup_written_bytes $(( _wb1 - _wb0 ))
                backup_output_bytes $${_out_bytes}
                backup_last_success_timestamp $(date +%s)
                " "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/redis-backup" || true
              EOT
              ]
              env {
                name = "REDISCLI_AUTH"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.redis_infra_users.manifest.spec.target.name
                    key  = "backup"
                  }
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
                claim_name = module.nfs_backup_host.claim_name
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

# Rewrites the append-only log just before the nightly volume snapshots
# (compact_aof.sh says why). Suspended: only the Proxmox host's
# lvm-pvc-snapshot starts it (PRE_SNAPSHOT_JOBS in scripts/lvm-pvc-snapshot.sh)
# and waits up to 120 s for it. It carries no nightly-chain annotation, since
# the chain would run it alongside the snapshots instead of before them.
resource "kubernetes_cron_job_v1" "redis-aof-compact" {
  metadata {
    name      = "redis-aof-compact"
    namespace = kubernetes_namespace.redis.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    schedule                      = "0 0 * * *"
    suspend                       = true
    successful_jobs_history_limit = 3
    job_template {
      metadata {}
      spec {
        backoff_limit              = 0
        active_deadline_seconds    = 110
        ttl_seconds_after_finished = 86400
        template {
          metadata {}
          spec {
            priority_class_name = var.restart_group.class
            restart_policy      = "Never"
            container {
              name    = "redis-aof-compact"
              image   = "redis:8-alpine"
              command = ["/bin/sh", "-c", file("${path.module}/compact_aof.sh")]
              env {
                name  = "REDIS_HOST"
                value = "redis-master.redis"
              }
              env {
                name = "REDISCLI_AUTH"
                value_from {
                  secret_key_ref {
                    name = kubernetes_manifest.redis_infra_users.manifest.spec.target.name
                    key  = "backup"
                  }
                }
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

#### NetworkPolicy — who may reach redis-master
#
# This instance runs WITHOUT requirepass. That was risk-accepted in the
# 2026-04-19 rework (bead code-iho) on the assumption that a NetworkPolicy
# fenced the port off; no such policy existed until now, so every one of the
# 151 namespaces in the cluster could read and write the shared session store.
# Viktor's ruling (2026-09-04) on code-iho: ship the fence, keep the port
# unauthenticated. An 18-client simultaneous credential change risks logging
# the whole estate out of its session store, and buys less than the fence does.
#
# The allow-list below was derived from live state on 2026-09-04, not from the
# bead (whose "17 clients" was stale). Three sources, unioned:
#
#   1. redis-cli CLIENT LIST on redis-v2-0, every remote addr resolved against
#      RUNNING pods only. Pod IPs get recycled, and resolving against all pods
#      including Completed ones wrongly named technitium and tts as clients.
#   2. Cluster-wide scan of ConfigMap and Secret contents for redis-master,
#      which is how authentik surfaced (AUTHENTIK_REDIS__HOST arrives via
#      secret/goauthentik, so it is absent from the pod spec) and how the
#      uptime-kuma Redis monitor surfaced.
#   3. Deployment specs of parked workloads, for clients that are configured
#      and scaled to zero rather than gone.
#
# CONNECTED at the snapshot (12): cyberchef, dawarich, f1-stream, homepage,
#   immich, jsoncrack, kms, nextcloud, paperless-ngx, realestate-crawler,
#   trading-bot, website. The single-connection ones are Anubis sidecars using
#   redis as their shared challenge store.
# CONFIGURED but idle (3): authentik (5 running pods carry the env; it opens
#   connections lazily), redis itself (the redis-backup CronJob below runs
#   weekly and connects to redis-master.redis), uptime-kuma (Redis monitor).
# PARKED at 0/0 replicas but configured (1): grampsweb. Its Deployment spec
#   still names redis-master, so scaling it back up must not hit a closed
#   port. Drop the name here if its stack is ever retired.
# Retired since the snapshot, and dropped from the list: realestate-crawler
#   (the old Wrongmove app) and netbox, on 2026-12-26; ytdlp (yt-highlights)
#   and affine on 2026-12-28.
#
# Two extra rules cover the exporter sidecar on 9121: Prometheus scrapes the
# pod IP directly from the monitoring namespace, and the sidecar's httpGet
# liveness probe is dialled by kubelet from the node's own address, which is
# not a pod and so needs the node CIDR rather than a namespace selector.
# Losing either would restart redis, which is the outcome this policy exists
# to avoid.
#
# Ingress-only: egress is deliberately left unpoliced, and no pod restarts.
locals {
  redis_client_namespaces = [
    "authentik",
    # browser-bridge, added 2026-09-20. Every record it keeps lives in Redis
    # under the bb: prefix, so without this entry the pod starts, answers
    # /healthz, fails /readyz and every action returns store_unavailable.
    "browser-bridge",
    "cyberchef",
    "dawarich",
    "f1-stream",
    # forgejo, added 2026-09-09. A NEW Anubis instance is the one thing that
    # reaches redis from a namespace this snapshot could not have contained,
    # and it fails hard rather than degrading: Anubis validates its valkey
    # store while PARSING the policy file, so the pod crashloops with
    # "can't parse policy file: valkey.Factory: ping failed" and every request
    # to the site behind it gets a 503. Measured: 6 restarts in 10 minutes and
    # forgejo.viktorbarzin.me down until this name was added. Adding an
    # anubis_instance with shared_store_url set means adding its namespace
    # here, in the same change.
    "forgejo",
    "grampsweb",
    "homepage",
    "immich",
    "jsoncrack",
    "kms",
    # mailserver, added 2026-10-31: rspamd keeps Bayes, history and replies
    # state in db 5.
    "mailserver",
    "nextcloud",
    "paperless-ngx",
    "redis",
    # rybbit, added 2026-11-09: Rybbit 2.9 keeps sessions, sticky identity and
    # bot counters in Redis (ADR-0041). It cannot pick a database, so it uses
    # db 0; its prefixes (session:, user:, org:, m:, ...) were checked against
    # db 0's keys and do not collide.
    "rybbit",
    "trading-bot",
    # turnstile-gate, added 2026-10-16: the shared Anubis (forwardAuth mode,
    # db 13), the fallback for sites without their own Anubis. Same crashloop
    # as forgejo's below without it.
    "turnstile-gate",
    # tv, added 2026-11-01: f1-stream renamed (f1-stream plan
    # 2026-11-01-tv-rebrand). f1-stream stays above until its namespace is gone.
    "tv",
    "uptime-kuma",
    # verify, added 2026-10-10: the redis verify Job (stacks/redis/verify.sh,
    # docs/runbooks/verify-jobs.md) writes, reads and deletes one key in db 15.
    "verify",
    # wardrobe, added 2026-12-28: Wardrowbe's arq queues (arq:tagging,
    # arq:images) and caches in db 6, as ACL user wardrobe (specs/013-wardrobe).
    "wardrobe",
    "website",
  ]
}

resource "kubernetes_network_policy_v1" "redis_ingress" {
  metadata {
    name      = "redis-client-namespaces"
    namespace = kubernetes_namespace.redis.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { app = "redis-v2" }
    }
    policy_types = ["Ingress"]

    ingress {
      dynamic "from" {
        for_each = local.redis_client_namespaces
        content {
          namespace_selector {
            match_labels = { "kubernetes.io/metadata.name" = from.value }
          }
        }
      }
      ports {
        port     = "6379"
        protocol = "TCP"
      }
    }

    # redis_exporter scrape from Prometheus.
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
      }
      ports {
        port     = "9121"
        protocol = "TCP"
      }
    }

    # redis_exporter httpGet liveness probe, dialled by kubelet from the node.
    ingress {
      from {
        ip_block {
          cidr = "10.0.20.0/24"
        }
      }
      ports {
        port     = "9121"
        protocol = "TCP"
      }
    }
  }
}
