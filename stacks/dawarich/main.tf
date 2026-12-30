variable "tls_secret_name" {
  type      = string
  sensitive = true
}

variable "image_version" {
  type = string
  # renovate: datasource=docker depName=freikin/dawarich
  default = "1.26.6"
}
variable "nfs_server" { type = string }
variable "redis_host" { type = string }
variable "postgresql_host" { type = string }

locals { rg = local.restart_groups.nice_to_have } # ADR-0066: restart group and PriorityClass of this namespace

resource "kubernetes_namespace" "dawarich" {
  metadata {
    name = "dawarich"
    labels = merge({
      "istio-injection" : "disabled"
      tier = local.tiers.edge
    }, local.rg.ns_labels)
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
      name      = "dawarich-secrets"
      namespace = "dawarich"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "dawarich-secrets"
      }
      dataFrom = [{
        extract = {
          key = "dawarich"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.dawarich]
}

# The shared Redis as the ACL user dawarich: only this namespace's own key of
# Vault secret/redis/users (docs/runbooks/redis-acl.md). REDIS_URL carries no
# db: Dawarich passes each client's db on its own (cache 0, Sidekiq 1, Action
# Cable 2, Rack::Attack 3). The secret_key_refs are not optional, so a pod started before ESO has
# written the key waits for it. The match annotation lets Reloader, in search
# mode on the Deployment, restart it when the password changes.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "dawarich-redis"
      namespace = "dawarich"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "dawarich-redis"
        template = {
          engineVersion = "v2"
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            REDIS_URL = "redis://dawarich:{{ .password }}@${var.redis_host}:6379"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "dawarich"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.dawarich]
}

# Overrides Dawarich's stock Devise session settings so web sign-ins last a
# year from the last visit. The reasoning lives in session_lifetime.rb.
resource "kubernetes_config_map" "session_lifetime" {
  metadata {
    name      = "dawarich-session-lifetime"
    namespace = kubernetes_namespace.dawarich.metadata[0].name
    annotations = {
      "reloader.stakater.com/match" = "true"
    }
  }
  data = {
    "zz_session_lifetime.rb" = file("${path.module}/session_lifetime.rb")
  }
}

resource "kubernetes_deployment" "dawarich" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "dawarich"
    namespace = kubernetes_namespace.dawarich.metadata[0].name
    labels = {
      app  = "dawarich"
      tier = local.tiers.edge
    }
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "dawarich"
      }
    }
    template {
      metadata {
        labels = {
          app = "dawarich"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432,redis-master.redis:6379"
        }
      }
      spec {
        priority_class_name              = local.rg.class
        termination_grace_period_seconds = 60

        container {
          image = "freikin/dawarich:${var.image_version}"
          name  = "dawarich"
          port {
            name           = "http"
            container_port = 3000
          }
          command = ["web-entrypoint.sh"]
          args    = ["bin/rails", "server", "-p", "3000", "-b", "::"]
          env {
            name = "REDIS_URL"
            value_from {
              secret_key_ref {
                name = "dawarich-redis"
                key  = "REDIS_URL"
              }
            }
          }
          env {
            name  = "DATABASE_HOST"
            value = var.postgresql_host
          }
          env {
            name  = "DATABASE_USERNAME"
            value = "dawarich"
          }
          env {
            name = "DATABASE_PASSWORD"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "DATABASE_NAME"
            value = "dawarich"
          }
          env {
            name  = "MIN_MINUTES_SPENT_IN_CITY"
            value = "60"
          }
          env {
            name  = "TIME_ZONE"
            value = "Europe/London"
          }
          env {
            name  = "DISTANCE_UNIT"
            value = "km"
          }
          env {
            name  = "ENABLE_TELEMETRY"
            value = "true"
          }
          env {
            name  = "APPLICATION_HOSTS"
            value = "dawarich.viktorbarzin.me"
          }
          # Metrics, re-enabled 2026-09-04. 1.7.11 dropped the prometheus_exporter
          # gem for yabeda, so there is no client/server split and no sidecar to
          # run: the Sidekiq container starts its own in-process WEBrick exporter
          # on 9394 (see that container below), and this container mounts
          # /metrics on the Rails router (port 3000). That route serves its own
          # rails_/puma_/activerecord_ series merged with whatever it fetches
          # from SIDEKIQ_METRICS_URL, so ONE scrape of :3000/metrics covers both
          # processes. The flag gates both halves — config/routes.rb only mounts
          # the route when it is "true", and config/initializers/sidekiq.rb only
          # starts the exporter thread then. PROMETHEUS_EXPORTER_HOST is dead in
          # this version (grepped the image, nothing reads it); the exporter
          # always binds 0.0.0.0.
          env {
            name  = "PROMETHEUS_EXPORTER_ENABLED"
            value = "true"
          }
          # Upstream's default is http://dawarich_sidekiq:9394/metrics, a
          # docker-compose hostname that does not resolve here. Both containers
          # share this pod's network namespace, so loopback is the address.
          env {
            name  = "SIDEKIQ_METRICS_URL"
            value = "http://127.0.0.1:9394/metrics"
          }
          # Both /metrics endpoints sit behind Dawarich::MetricsBasicAuth, which
          # secure_compares the request credentials against these two vars AFTER
          # .to_s. Leaving them unset is therefore not "auth off", it is "the
          # empty username and empty password are valid" — any client on the pod
          # network could read the endpoint. Vault secret/dawarich, synced by the
          # dawarich-secrets ExternalSecret above. The web container needs them
          # twice over: to guard its own route, and to authenticate its fetch of
          # the Sidekiq exporter.
          env {
            name = "METRICS_USERNAME"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "metrics_username"
              }
            }
          }
          env {
            name = "METRICS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "metrics_password"
              }
            }
          }
          env {
            name  = "RAILS_ENV"
            value = "production"
          }
          # Same glibc arena behaviour already diagnosed and fixed on
          # dawarich-sidekiq (2026-08-29, see its resources block below): one
          # malloc arena per thread, up to 8x ncores, and Ruby never returns the
          # freed-but-fragmented pages. Measured on the WEB container
          # 2026-08-31 — two Puma cluster workers at 557900 KB and 275480 KB
          # plus a 208504 KB master against a 896Mi ceiling, 439 cgroup reclaim
          # events since its last restart, and four OOMKills that day. Capping
          # arenas trades a little allocator contention for a far flatter
          # profile; it is the same trade sidekiq took, and its restarts went to
          # zero the next day.
          env {
            name  = "MALLOC_ARENA_MAX"
            value = "2"
          }
          env {
            name = "SECRET_KEY_BASE"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "secret_key_base"
              }
            }
          }
          env {
            name  = "RAILS_LOG_TO_STDOUT"
            value = "true"
          }
          env {
            name  = "SELF_HOSTED"
            value = "true"
          }
          # env {
          #   name  = "PHOTON_API_HOST"
          #   value = "photon.dawarich"
          # }


          #   volume_mount {
          #     name       = "watched"
          #     mount_path = "/var/app/tmp/imports/watched"
          #   }
          volume_mount {
            name       = "session-lifetime"
            mount_path = "/var/app/config/initializers/zz_session_lifetime.rb"
            sub_path   = "zz_session_lifetime.rb"
            read_only  = true
          }
          resources {
            requests = {
              cpu    = "15m"
              memory = "896Mi"
            }
            limits = {
              # Limit decoupled from request 2026-08-31 (896Mi -> 2Gi). Puma
              # runs two cluster workers plus a master; with MALLOC_ARENA_MAX=2
              # the plateau should fall well under this, and the headroom means
              # a transient spike no longer costs a restart. Request stays at
              # 896Mi deliberately so the scheduler reservation on k8s-node5 is
              # unchanged (see ClusterCannotTolerateNonGpuNodeLoss); only the
              # ceiling moves. Re-measure the plateau before trimming it back.
              memory = "2Gi"
            }
          }
        }
        container {
          image   = "freikin/dawarich:${var.image_version}"
          name    = "dawarich-sidekiq"
          command = ["sidekiq-entrypoint.sh"]
          args    = ["bundle exec sidekiq"]
          # Moved here from the web container 2026-09-04. The listener is in
          # this process, not that one. Informational either way, since a
          # containerPort declaration does not open anything, but the manifest
          # should say where the socket is.
          port {
            name           = "prometheus"
            container_port = 9394
          }
          env {
            name = "REDIS_URL"
            value_from {
              secret_key_ref {
                name = "dawarich-redis"
                key  = "REDIS_URL"
              }
            }
          }
          env {
            name  = "DATABASE_HOST"
            value = var.postgresql_host
          }
          env {
            name  = "DATABASE_USERNAME"
            value = "dawarich"
          }
          env {
            name = "DATABASE_PASSWORD"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "db_password"
              }
            }
          }
          env {
            name  = "DATABASE_NAME"
            value = "dawarich"
          }
          env {
            name  = "MIN_MINUTES_SPENT_IN_CITY"
            value = "60"
          }
          env {
            name  = "TIME_ZONE"
            value = "Europe/London"
          }
          env {
            name  = "DISTANCE_UNIT"
            value = "km"
          }
          env {
            name  = "BACKGROUND_PROCESSING_CONCURRENCY"
            value = "2"
          }
          env {
            name  = "ENABLE_TELEMETRY"
            value = "true"
          }
          env {
            name  = "APPLICATION_HOSTS"
            value = "dawarich.viktorbarzin.me"
          }
          # On :startup the Sidekiq server thread starts a WEBrick exporter on
          # PROMETHEUS_EXPORTER_PORT bound 0.0.0.0, serving the yabeda-sidekiq
          # series (queue latency, waiting/dead/retry counts, job outcomes). The
          # 1.6.1 behaviour this replaces was the opposite shape — a push client
          # with no listener, which is why the flag was false and why the old
          # plan called for a sidecar. Nothing pushes any more, so there is no
          # log spam and nothing to add.
          env {
            name  = "PROMETHEUS_EXPORTER_ENABLED"
            value = "true"
          }
          env {
            name  = "PROMETHEUS_EXPORTER_PORT"
            value = "9394"
          }
          # Guards the 9394 endpoint. Same empty-string hazard as the web
          # container: unset means empty credentials authenticate.
          env {
            name = "METRICS_USERNAME"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "metrics_username"
              }
            }
          }
          env {
            name = "METRICS_PASSWORD"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "metrics_password"
              }
            }
          }
          env {
            name  = "RAILS_ENV"
            value = "production"
          }
          env {
            name = "SECRET_KEY_BASE"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "secret_key_base"
              }
            }
          }
          env {
            name  = "RAILS_LOG_TO_STDOUT"
            value = "true"
          }
          env {
            name  = "SELF_HOSTED"
            value = "true"
          }
          env {
            name = "GEOAPIFY_API_KEY"
            value_from {
              secret_key_ref {
                name = "dawarich-secrets"
                key  = "geoapify_api_key"
              }
            }
          }
          # glibc allocates one malloc arena per thread (up to 8x ncores), and
          # Ruby never returns the freed-but-fragmented pages — that is what
          # drove steady-state RSS from 242 MiB at boot to a ~890 MiB plateau.
          # Capping arenas trades a little allocator contention (sidekiq runs
          # concurrency=2) for a far flatter memory profile.
          env {
            name  = "MALLOC_ARENA_MAX"
            value = "2"
          }
          # The nightly `cache_preheating_job` (schedule.yml, "0 0 * * *") is
          # DISABLED in Sidekiq-Cron since 2026-12-29 (Viktor, R730 disk
          # cuts). It read about 220k blocks from the shared Postgres every
          # night, and its caches rarely lived to be read: each hourly stats
          # recalculation for a month with new points deletes them, and only
          # the iOS app reads them (/api/v1/stats; no web stats page visit in
          # 60 days). They are read-through, so a cold read recomputes the
          # same data (about 23 s for /api/v1/stats, as 69 of its 115 calls
          # in 30 days already were). Dawarich has no setting for this job;
          # the switch is Sidekiq-Cron's per-job status, which the admin-only
          # /sidekiq/cron page sets and which survives restarts and schedule
          # reloads (status_from_redis, kept in Redis db 1, which has AOF on).
          # Check or undo:
          #   kubectl -n dawarich exec deploy/dawarich -c dawarich-sidekiq -- bin/rails runner \
          #     'j = Sidekiq::Cron::Job.find("cache_preheating_job"); p j.status'   # .enable! undoes it
          # The web container still enqueues one preheat when it boots
          # (config/initializers/cache_jobs.rb), so once per deploy.
          #
          # The hourly `bulk_stats_calculating_job` (schedule.yml, "0 */1 * * *")
          # enqueues Stats::CalculatingJob(user, year, month), which holds the
          # CURRENT month's points in memory. Its peak therefore scales with
          # points-in-that-month (~5-6 KiB/point above a ~250 MiB baseline), so
          # this ceiling is a moving target rather than a fixed requirement:
          #   2026-08-08  ~125k points/month -> 978 MiB peak; limit 1Gi -> 2Gi
          #   2026-08-29   340,903 points/month -> 2Gi outgrown in ~3 weeks,
          #                one OOM kill per hour, August stats frozen at Aug 27
          # 4Gi covers August's ~2.4 GiB projection plus a heavier September.
          # Expect the pattern to go quiet on the 1st of a month and return
          # mid-month; re-measure rather than assume when it does. Request
          # stays at 768Mi so this does not add scheduling pressure (see
          # ClusterCannotTolerateNonGpuNodeLoss); only the ceiling moves.
          resources {
            requests = {
              cpu    = "50m"
              memory = "768Mi"
            }
            limits = {
              memory = "4Gi"
            }
          }
          liveness_probe {
            exec {
              command = ["/bin/sh", "-c", "pgrep -f 'bundle exec sidekiq' >/dev/null"]
            }
            initial_delay_seconds = 90
            period_seconds        = 30
            timeout_seconds       = 5
            failure_threshold     = 3
          }
          readiness_probe {
            exec {
              command = ["/bin/sh", "-c", "pgrep -f 'bundle exec sidekiq' >/dev/null"]
            }
            initial_delay_seconds = 30
            period_seconds        = 15
            timeout_seconds       = 5
          }
        }
        volume {
          name = "session-lifetime"
          config_map {
            name = kubernetes_config_map.session_lifetime.metadata[0].name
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


# resource "kubernetes_deployment" "photon" {
#   metadata {
#     name      = "photon"
#    namespace = kubernetes_namespace.dawarich.metadata[0].name
#     labels = {
#       app = "photon"
#     }
#   }
#   spec {
#     replicas = 1
#     strategy {
#       type = "Recreate"
#     }
#     selector {
#       match_labels = {
#         app = "photon"
#       }
#     }
#     template {
#       metadata {
#         labels = {
#           app = "photon"
#         }
#       }
#       spec {

#         container {
#           image = "rtuszik/photon-docker:latest"
#           name  = "photon"
#           port {
#             name           = "tcp"
#             container_port = 2322
#           }
#           env {
#             name  = "COUNTRY_CODE"
#             value = "bg"
#           }

#           volume_mount {
#             name       = "data"
#             mount_path = "/photon/photon_data"
#           }
#         }
#         volume {
#           name = "data"
#           nfs {
#             path   = "/mnt/main/photon"
#             server = var.nfs_server
#           }
#         }
#       }

#     }
#   }
# }



resource "kubernetes_service" "dawarich" {
  metadata {
    name      = "dawarich"
    namespace = kubernetes_namespace.dawarich.metadata[0].name
    labels = {
      "app" = "dawarich"
    }
  }

  spec {
    selector = {
      app = "dawarich"
    }
    port {
      name        = "http"
      port        = 80
      target_port = 3000
      protocol    = "TCP"
    }
  }
}

# resource "kubernetes_service" "photon" {
#   metadata {
#     name      = "photon"
#    namespace = kubernetes_namespace.dawarich.metadata[0].name
#     labels = {
#       "app" = "photon"
#     }
#   }

#   spec {
#     selector = {
#       app = "photon"
#     }
#     port {
#       name        = "http"
#       port        = 2322
#       target_port = 2322
#       protocol    = "TCP"
#     }
#   }
# }
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # Mobile location apps POST programmatically with an api_key. Forward-auth would 302 these clients into a login they can't
  # complete. Dawarich enforces api_key at app layer.
  # auth = "none": Location tracking API — mobile apps POST via api_key; forward-auth 302s break programmatic clients.
  auth            = "none"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.dawarich.metadata[0].name
  name            = "dawarich"
  tls_secret_name = var.tls_secret_name
  # Rails serves all its fingerprinted assets itself and the map view adds an
  # API burst per page load — the default 10/50 limiter 429s the asset tail
  # from a single client IP (and risks dropping mobile ingestion
  # POSTs on the same host). Dedicated 100/1000 limiter defined in
  # stacks/traefik/modules/traefik/middleware.tf.
  skip_default_rate_limit = true
  extra_middlewares       = ["traefik-dawarich-rate-limit@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Dawarich"
    "gethomepage.dev/description"  = "Location history"
    "gethomepage.dev/icon"         = "dawarich.png"
    "gethomepage.dev/group"        = "Smart Home"
    "gethomepage.dev/pod-selector" = ""
  }
}

# Paired with DawarichIngestionStale alert in monitoring/alert_rules/application-health.yaml.
# Runs hourly: the alert reads the pushed gauge, so the gauge can only be as
# fresh as the last run. When this ran once a day (06:30), a phone that
# resumed uploading at 18:38 on 2026-12-16 after a 42 h gap still tripped the
# 48 h alert at 00:45 the next morning from the stale 06:30 snapshot, and it
# would have kept firing until the next 06:30 run. The query is an index-only
# scan on index_points_on_user_id_and_created_at (0.1 ms), so hourly is cheap.
resource "kubernetes_cron_job_v1" "ingestion_freshness_monitor" {
  metadata {
    name      = "ingestion-freshness-monitor"
    namespace = kubernetes_namespace.dawarich.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    failed_jobs_history_limit     = 3
    schedule                      = "17 * * * *"
    starting_deadline_seconds     = 300
    successful_jobs_history_limit = 1
    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 3600
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "OnFailure"
            container {
              name  = "ingestion-freshness-monitor"
              image = "docker.io/library/postgres:19.0-alpine"
              env {
                name = "PGPASSWORD"
                value_from {
                  secret_key_ref {
                    name = "dawarich-secrets"
                    key  = "db_password"
                  }
                }
              }
              command = ["/bin/sh", "-c", <<-EOT
                set -eu
                apk add --no-cache curl >/dev/null 2>&1 || true

                TS=$(PGPASSWORD=$PGPASSWORD psql -h ${var.postgresql_host} -U dawarich -d dawarich -t -A -c \
                  "SELECT COALESCE(EXTRACT(epoch FROM MAX(created_at))::bigint, 0) FROM points WHERE user_id = 1;")
                NOW=$(date +%s)

                if [ -z "$TS" ] || [ "$TS" = "0" ]; then
                  echo "ERROR: no points found for user_id=1"
                  exit 1
                fi

                AGE_H=$(( (NOW - TS) / 3600 ))
                echo "last_point_ts=$TS now=$NOW age_hours=$AGE_H"

                curl -sf --data-binary @- "http://prometheus-prometheus-pushgateway.monitoring:9091/metrics/job/dawarich-ingestion-freshness/user/viktor" <<METRICS
                # TYPE dawarich_last_point_ingested_timestamp gauge
                dawarich_last_point_ingested_timestamp $TS
                # TYPE dawarich_ingestion_monitor_last_push_timestamp gauge
                dawarich_ingestion_monitor_last_push_timestamp $NOW
                METRICS
              EOT
              ]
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
