# Background work for the new Wrongmove app (wrongmove.tf): one pg-boss
# worker and the scrape CronJobs, in the module's namespace and on its
# database (realestate-crawler AGENTS.md, "web/ (new app)").
#
# This file merges at cutover with wrongmove.tf. Every scrape CronJob was
# created suspended, so the new app never scraped Rightmove beside the
# Python app's celery-beat. Bead wm-ingest-first-prod-sweeps unsuspended
# the Rightmove and OnTheMarket ones after their first production sweeps on
# 2026-12-02. OpenRent stays suspended: it is deferred from launch.
#
# The worker works every job in the app's registry and runs the pg-boss
# schedules the jobs declare (enrich, estimates, market aggregates, alerts,
# travel time refresh), so those need no CronJob. The CronJobs only queue a
# sweep job and exit; the worker sends the requests to the listing site.
#
# Postgres connections (role wrongmove, pg-cluster-v18), against its
# CONNECTION LIMIT of 40 (stacks/dbaas app_databases.tf), from the app code
# at image 3eb808ea:
#   a web pod: pool 4, 1 LISTEN, 1 beside the pool (db.server.ts)    =  6
#   3 web pods, plus 1 surge pod and 1 still draining at a rollout   = 30
#     (maxSurge 1, preStop 10 s; the surge pod's migrate holds 1
#     before its app starts, so it adds nothing)
#   worker JOB_POOL_MAX 5 + 1 for the prepared-row builder            =  6
#   one scrape CronJob, JOB_POOL_MAX 2                                =  2
#   worst case                                                        = 38
# The 2 spare cover a second CronJob. The scrape CronJobs start 30 minutes
# apart and exit within seconds, so one runs at a time (at most 1 running
# in the 30 days to 2026-12-26); two start together only when the CronJob
# controller catches up on missed schedules. Steady state is 24 (3 web
# pods and the worker, measured 2026-12-26). The limit was 31 until
# 2026-12-26, sized for 2 web pods of 5.
# The three copy CronJobs at the end (pool 2 each) run only at cutover, one
# at a time, while the worker is at 0 replicas and the scrapes are
# suspended, so they fit inside the worker's share.

variable "wrongmove_worker_replicas" {
  type        = number
  default     = 1
  description = "Replicas of wrongmove-worker: 0 or 1. It was 0 until the cutover copy was placed on 2026-12-02 (realestate-crawler docs/runbooks/cutover.md, step 6), because the worker's hourly enrich.pipeline.resume would place the newest copied listings before the older adverts they follow. Set it to 0 again before a copy runs again."

  validation {
    # Recreate and OTP_CONCURRENCY assume one worker (see the Deployment).
    condition     = contains([0, 1], var.wrongmove_worker_replicas)
    error_message = "wrongmove_worker_replicas must be 0 or 1."
  }
}

variable "wrongmove_openrent_image_tag" {
  type        = string
  default     = "55fb35ef"
  description = "Tag of ghcr.io/immovika/wrongmove-openrent for the OpenRent CronJob. build-openrent.yml builds it from the same web/ commit as the app image; set it with wrongmove_image_tag at cutover."
}

locals {
  wrongmove_worker_labels = { app = "wrongmove-worker" }
  wrongmove_bucket_secret = "wrongmove-bucket"
  # The module's <name>-auth Secret: BETTER_AUTH_SECRET, OIDC client id and
  # secret (modules/kubernetes/tanstack_app/secrets.tf).
  wrongmove_auth_secret = "wrongmove-auth"
  # bucketSettings in realestate-crawler web/src/server/env.server.ts.
  wrongmove_bucket_env    = ["S3_ACCESS_KEY_ID", "S3_BUCKET", "S3_ENDPOINT", "S3_REGION", "S3_SECRET_ACCESS_KEY"]
  wrongmove_scrape_labels = { app = "wrongmove-scrape" }
  wrongmove_app_image     = "ghcr.io/immovika/wrongmove:${var.wrongmove_image_tag}"

  # The schedules, ranges and request budgets live in the app image
  # (web/src/server/ingest/schedules.server.ts, SCRAPE_SCHEDULES); a CronJob
  # names only its site and listing type. The cron here is the same UTC time
  # as there. The scope annotation repeats the range, so a plan shows it.
  wrongmove_scrapes = {
    "rightmove-rent" = {
      site  = "rightmove"
      type  = "rent"
      cron  = "0 2 * * *"
      scope = "London, studio to 3 bed, £1,200-6,000 pcm, budget 3,000 requests"
    }
    "onthemarket-rent" = {
      site  = "onthemarket"
      type  = "rent"
      cron  = "30 2 * * *"
      scope = "London, studio to 3 bed, £1,200-6,000 pcm, budget 3,000 requests"
    }
    "rightmove-buy" = {
      site  = "rightmove"
      type  = "buy"
      cron  = "0 3 * * *"
      scope = "London, studio to 3 bed, £250,000-2,000,000, budget 5,000 requests"
    }
    "onthemarket-buy" = {
      site  = "onthemarket"
      type  = "buy"
      cron  = "30 3 * * *"
      scope = "London, studio to 3 bed, £250,000-2,000,000, budget 5,000 requests"
    }
  }

  # Read by every process that opens a connection. The password file is the
  # module's wrongmove-db-creds, which the app reads on each new connection,
  # so a Vault rotation needs no restart.
  wrongmove_db_env = [
    { name = "DATABASE_URL", value = module.wrongmove.database_url },
    { name = "DATABASE_PASSWORD_FILE", value = "/secrets/db/password" },
  ]
}

# At tier-4-aux the kube-scheduler preempted the worker 7 times from
# 2026-12-03 00:17 to 2026-12-04 10:22 UTC (bead wm-wx33), on 4 nodes.
# Each time infra pipelines were starting their Woodpecker step pods
# (tier-3-edge, 400000), 5 times for Renovate's hourly commit. A step
# pod must run on the node of its local-path workspace. Each stop cost the work in flight,
# as a deploy does: at 04:20 on 2026-12-04 the OnTheMarket buy sweep. At
# 400000 a step pod cannot preempt the worker, because only a strictly
# higher priority preempts. preemption_policy Never: the worker never
# evicts another pod to get scheduled, as at tier-4-aux; it waits for
# room. Same shape as the renovate class (stacks/renovate).
resource "kubernetes_priority_class_v1" "wrongmove_worker" {
  metadata {
    name = "wrongmove-worker"
  }
  value             = 400000
  preemption_policy = "Never"
  global_default    = false
  description       = "wrongmove-worker: tier-3-edge value, never preempts (stacks/real-estate-crawler, bead wm-wx33)."
}

resource "kubernetes_deployment" "wrongmove_worker" {
  # No CI deploys the worker before wm-web-deploy-pipeline, and the first
  # apply may run before the image is pullable; waiting would taint it.
  wait_for_rollout = false

  metadata {
    name      = "wrongmove-worker"
    namespace = module.wrongmove.namespace
    labels    = local.wrongmove_worker_labels
    annotations = {
      # Not wrongmove-db-creds: the password file is read on every new
      # connection.
      "secret.reloader.stakater.com/reload" = "${local.wrongmove_telemetry_secret},${local.wrongmove_app_secret},${local.wrongmove_bucket_secret},${local.wrongmove_auth_secret}"
    }
  }

  spec {
    # At most one worker. OTP_CONCURRENCY (default 4) caps transit plans per
    # process, so a second replica would double the load on OTP. Recreate,
    # so a rollout never runs two workers on the same queues. 0 until the
    # cutover copy is placed (var.wrongmove_worker_replicas).
    replicas = var.wrongmove_worker_replicas
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.wrongmove_worker_labels
    }

    template {
      metadata {
        labels = local.wrongmove_worker_labels
      }
      spec {
        # Set here, so Kyverno's inject-priority-class-from-tier leaves it.
        priority_class_name = kubernetes_priority_class_v1.wrongmove_worker.metadata[0].name
        image_pull_secrets {
          name = "ghcr-credentials"
        }
        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
        }
        # On SIGTERM the worker aborts each running job's signal, stops
        # taking jobs and waits up to 30 s for the handlers. A job that
        # stops with work left hands it on to a new job of the same name.
        # A handler still running after the 30 s is failed by pg-boss and
        # not retried (every queue has retryLimit 0); see "On SIGTERM" in
        # the realestate-crawler AGENTS.md.
        termination_grace_period_seconds = 60

        container {
          name    = "worker"
          image   = local.wrongmove_app_image
          command = ["bun", "entrypoints/worker.js"]

          port {
            name           = "metrics"
            container_port = 9090
          }

          dynamic "env" {
            for_each = concat(local.wrongmove_db_env, [
              { name = "NODE_ENV", value = "production" },
              # 5 is the worker's share of the connection budget above.
              { name = "JOB_POOL_MAX", value = "5" },
              # Travel times: the osm-routing stack's Services, as in wrongmove.tf.
              { name = "OSRM_FOOT_URL", value = "http://osrm-foot.osm-routing.svc.cluster.local:5000" },
              { name = "OSRM_BICYCLE_URL", value = "http://osrm-bicycle.osm-routing.svc.cluster.local:5000" },
              { name = "OTP_URL", value = "http://otp.osm-routing.svc.cluster.local:8080" },
              # Photo and text embeddings (wrongmove-embed.tf).
              { name = "EMBED_URL", value = local.wrongmove_embed_url },
              # Floorplan text for the rapidocr stage and its backfill
              # (wrongmove-floorplan-ocr.tf).
              { name = "RAPIDOCR_URL", value = local.wrongmove_floorplan_ocr_url },
              # alerts.send runs here (wrongmove.tf, local.wrongmove_alert_env),
              # and the AI jobs (local.wrongmove_ai_env).
            ], local.wrongmove_alert_env, local.wrongmove_ai_env)
            content {
              name  = env.value.name
              value = env.value.value
            }
          }
          # The mail account, the VAPID key pair and the AI token, from the
          # module's wrongmove-secrets (Vault secret/wrongmove).
          dynamic "env" {
            for_each = sort(keys(merge(local.wrongmove_alert_secret_env, local.wrongmove_ai_secret_env)))
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = local.wrongmove_app_secret
                  key  = env.value
                }
              }
            }
          }
          # The app's Bucket on Garage (wrongmove_bucket below): images,
          # photo hashes, OCR, LiDAR, crime, noise and flood, and the cached
          # ONSPD and OS Open Roads zips read and write it.
          dynamic "env" {
            for_each = local.wrongmove_bucket_env
            content {
              name = env.value
              value_from {
                secret_key_ref {
                  name = local.wrongmove_bucket_secret
                  key  = env.value
                }
              }
            }
          }
          # Errors and product events (telemetry.tf).
          dynamic "env" {
            for_each = [for e in local.wrongmove_telemetry_secret_env : e if e.name != "SENTRY_BROWSER_DSN"]
            content {
              name = env.value.name
              value_from {
                secret_key_ref {
                  name = env.value.secret
                  key  = env.value.key
                }
              }
            }
          }
          # Alert email (alertLinkSettings in web/src/server/env.server.ts):
          # its links go to the first public origin, and BETTER_AUTH_SECRET
          # signs its unsubscribe links. The app pods check those links, so
          # the key comes from the module's wrongmove-auth Secret that they
          # read. Without both the worker keeps every email delivery
          # scheduled. Last, so a plan shows them as additions.
          env {
            name  = "PUBLIC_ORIGINS"
            value = join(",", module.wrongmove.public_origins)
          }
          env {
            name = "BETTER_AUTH_SECRET"
            value_from {
              secret_key_ref {
                name = local.wrongmove_auth_secret
                key  = "BETTER_AUTH_SECRET"
              }
            }
          }

          volume_mount {
            name       = "db-password"
            mount_path = "/secrets/db"
            read_only  = true
          }

          # enrich.streets peaked at about 770 MB (OS Open Roads load) and
          # enrich.lidar-tiles at 1.15 GB on 500 properties (bead wm-20hw),
          # in the same process as every other job. The floor area check
          # pass adds about 0.24 GB beside them, and the worker idles at up
          # to 0.25 GB, so 1536Mi left about 0.2 GB (bead wm-m2ch).
          resources {
            requests = { cpu = "50m", memory = "512Mi" }
            limits   = { memory = "2Gi" }
          }
        }

        volume {
          name = "db-password"
          secret {
            secret_name  = "wrongmove-db-creds"
            default_mode = "0440"
            items {
              key  = "DB_PASSWORD"
              path = "password"
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: moves with the app image
      metadata[0].labels["tier"],                     # stamped by Kyverno sync-tier-label-from-namespace
    ]
  }

  depends_on = [module.wrongmove, kubernetes_manifest.wrongmove_telemetry, kubernetes_manifest.wrongmove_bucket]
}

# The worker's Bucket: bucket `wrongmove` on Garage, which stacks/garage
# makes (local.app_buckets) with a 50 GiB quota, and whose S3 settings and
# key it writes to Vault secret/garage-apps/wrongmove. stacks/garage applies
# before this stack in CI (app stacks run in name order), so the entry
# exists when this ExternalSecret is first read. A rotated key reaches the
# worker within the refresh interval, and Reloader restarts it.
resource "kubernetes_manifest" "wrongmove_bucket" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.wrongmove_bucket_secret
      namespace = module.wrongmove.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.wrongmove_bucket_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        for name in local.wrongmove_bucket_env : {
          secretKey = name
          remoteRef = { key = "garage-apps/wrongmove", property = name }
        }
      ]
    }
  }
  depends_on = [module.wrongmove]
}

# The worker's /metrics: job counts and durations, scrape and ingest
# counters, circuit breakers. The module's NetworkPolicy selects only the
# app pods, so Prometheus reaches this port.
resource "kubernetes_service" "wrongmove_worker_metrics" {
  metadata {
    name      = "wrongmove-worker-metrics"
    namespace = module.wrongmove.namespace
    labels    = local.wrongmove_worker_labels
    annotations = {
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = "9090"
    }
  }
  spec {
    type     = "ClusterIP"
    selector = local.wrongmove_worker_labels
    port {
      name        = "metrics"
      port        = 9090
      target_port = 9090
    }
  }
}

# One CronJob per Rightmove and OnTheMarket schedule. scrape.js queues the
# schedule's sweep, keyed on the schedule with a window of one UTC day, so a
# second start that day queues nothing and exits 0. The image has no shell,
# so the command is argv only.
resource "kubernetes_cron_job_v1" "wrongmove_scrape" {
  for_each = local.wrongmove_scrapes

  metadata {
    name      = "wrongmove-scrape-${each.key}"
    namespace = module.wrongmove.namespace
    labels    = merge(local.wrongmove_scrape_labels, { "wrongmove/schedule" = each.key })
    annotations = {
      "wrongmove/scope" = each.value.scope
    }
  }

  spec {
    schedule                      = each.value.cron
    timezone                      = "Etc/UTC"
    suspend                       = false # unsuspended by wm-ingest-first-prod-sweeps after the first production sweeps
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = merge(local.wrongmove_scrape_labels, { "wrongmove/schedule" = each.key })
      }
      spec {
        # A retry only queues the same job again, which pg-boss drops.
        backoff_limit           = 2
        active_deadline_seconds = 600
        template {
          metadata {
            labels = merge(local.wrongmove_scrape_labels, { "wrongmove/schedule" = each.key })
          }
          spec {
            restart_policy = "Never"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            security_context {
              run_as_non_root = true
              run_as_user     = 10001
              run_as_group    = 10001
              fs_group        = 10001
            }

            container {
              name    = "scrape"
              image   = local.wrongmove_app_image
              command = ["bun", "entrypoints/scrape.js", "--site", each.value.site, "--schedule", each.value.type]

              dynamic "env" {
                for_each = concat(local.wrongmove_db_env, [
                  { name = "NODE_ENV", value = "production" },
                  # 2, the most a CronJob may use (app-kit docs/stack.md).
                  { name = "JOB_POOL_MAX", value = "2" },
                ])
                content {
                  name  = env.value.name
                  value = env.value.value
                }
              }
              env {
                name = "SENTRY_DSN"
                value_from {
                  secret_key_ref {
                    name = local.wrongmove_telemetry_secret
                    key  = "sentry_dsn"
                  }
                }
              }

              volume_mount {
                name       = "db-password"
                mount_path = "/secrets/db"
                read_only  = true
              }

              resources {
                requests = { cpu = "10m", memory = "64Mi" }
                limits   = { memory = "256Mi" }
              }
            }

            volume {
              name = "db-password"
              secret {
                secret_name  = "wrongmove-db-creds"
                default_mode = "0440"
                items {
                  key  = "DB_PASSWORD"
                  path = "password"
                }
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: moves with the app image
    ]
  }

  depends_on = [module.wrongmove, kubernetes_manifest.wrongmove_telemetry]
}

# OpenRent, from its own image: its AWS WAF challenge needs a browser, and
# the app image has none (realestate-crawler web/openrent.Dockerfile). One
# run loads the London search page once, stores every listing, and fetches
# at most 200 detail pages 2 s apart. The image's entrypoint is
# `bun openrent.js`.
resource "kubernetes_cron_job_v1" "wrongmove_scrape_openrent" {
  metadata {
    name      = "wrongmove-scrape-openrent-rent"
    namespace = module.wrongmove.namespace
    labels    = merge(local.wrongmove_scrape_labels, { "wrongmove/schedule" = "openrent-rent" })
    annotations = {
      "wrongmove/scope" = "London, studio to 3 bed, £1,200-6,000 pcm, at most 200 detail pages"
    }
  }

  spec {
    schedule                      = "0 4 * * *"
    timezone                      = "Etc/UTC"
    suspend                       = true # wm-ingest-first-prod-sweeps unsuspends after cutover
    concurrency_policy            = "Forbid"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 3
    failed_jobs_history_limit     = 3

    job_template {
      metadata {
        labels = merge(local.wrongmove_scrape_labels, { "wrongmove/schedule" = "openrent-rent" })
      }
      spec {
        # 0: a challenged detail page exits 1, and a retry would launch the
        # browser and load OpenRent again the same day.
        backoff_limit = 0
        # A run is a 60 s page load, 200 details at 2 s and about 100 s of
        # writes: under 10 minutes.
        active_deadline_seconds = 1800
        template {
          metadata {
            labels = merge(local.wrongmove_scrape_labels, { "wrongmove/schedule" = "openrent-rent" })
          }
          spec {
            restart_policy = "Never"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            # The image runs as pwuser. fs_group adds group 10001 to it, so it
            # reads the 0440 password file.
            security_context {
              fs_group = 10001
            }

            container {
              name  = "openrent"
              image = "ghcr.io/immovika/wrongmove-openrent:${var.wrongmove_openrent_image_tag}"

              dynamic "env" {
                for_each = concat(local.wrongmove_db_env, [
                  { name = "JOB_POOL_MAX", value = "2" },
                ])
                content {
                  name  = env.value.name
                  value = env.value.value
                }
              }
              env {
                name = "SENTRY_DSN"
                value_from {
                  secret_key_ref {
                    name = local.wrongmove_telemetry_secret
                    key  = "sentry_dsn"
                  }
                }
              }

              volume_mount {
                name       = "db-password"
                mount_path = "/secrets/db"
                read_only  = true
              }

              # Chromium and the whole London search page in one process.
              resources {
                requests = { cpu = "100m", memory = "512Mi" }
                limits   = { memory = "2Gi" }
              }
            }

            volume {
              name = "db-password"
              secret {
                secret_name  = "wrongmove-db-creds"
                default_mode = "0440"
                items {
                  key  = "DB_PASSWORD"
                  path = "password"
                }
              }
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: moves with the OpenRent image
    ]
  }

  depends_on = [module.wrongmove, kubernetes_manifest.wrongmove_telemetry]
}

# --- Cutover copy -----------------------------------------------------------
#
# The final copy of the old app's MySQL into this app's Postgres runs here,
# not on the devvm (realestate-crawler docs/runbooks/cutover.md, steps 4 to
# 6). Each step is a Job that the runbook starts by hand from one of these
# suspended CronJobs (kubectl create job --from=cronjob/<name>), in order:
# copy, verify, place. All three run legacy-import.js from the app image.
#
# MySQL is read only: every statement the copy and the check send to MySQL
# is a SELECT (web/src/server/legacy/mysql.server.ts and verify.server.ts).
# They sign in as the old app's own MySQL user, through the same Vault
# static role, so no new grant is needed. The placement reads no MySQL.
# None of the three starts a scrape: legacy-import.js queues no job.

locals {
  wrongmove_legacy_labels = { app = "wrongmove-legacy" }
  wrongmove_legacy_mysql  = "wrongmove-legacy-mysql"

  # Peaks are the rehearsal of 2026-12-01 on the devvm (runbook, "Timings"):
  # copy 1,569 s at 754 MB resident, verify 1,050 s at 224 MB, placement
  # 4,910 s at 277 MB. Each limit is about twice the peak, and each deadline
  # leaves room for MySQL and Postgres being across the network here.
  wrongmove_legacy_jobs = {
    import = {
      args     = []
      mysql    = true
      deadline = 3600
      request  = "768Mi"
      limit    = "1536Mi"
    }
    verify = {
      args     = ["--verify"]
      mysql    = true
      deadline = 3600
      request  = "256Mi"
      limit    = "512Mi"
    }
    place = {
      args     = ["--place"]
      mysql    = false
      deadline = 21600
      request  = "320Mi"
      limit    = "640Mi"
    }
  }
}

# The old app's MySQL URL, as main.tf's realestate-crawler-db-creds builds
# it. legacy-import.js reads it from a file (LEGACY_MYSQL_URL_FILE), since it
# holds the password.
resource "kubernetes_manifest" "wrongmove_legacy_mysql" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.wrongmove_legacy_mysql
      namespace = module.wrongmove.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.wrongmove_legacy_mysql
        template = {
          data = {
            LEGACY_MYSQL_URL = "mysql://wrongmove:{{ .password }}@${var.mysql_host}:3306/wrongmove"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/mysql-wrongmove"
          property = "password"
        }
      }]
    }
  }
  depends_on = [module.wrongmove]
}

resource "kubernetes_cron_job_v1" "wrongmove_legacy" {
  for_each = local.wrongmove_legacy_jobs

  metadata {
    name      = "wrongmove-legacy-${each.key}"
    namespace = module.wrongmove.namespace
    labels    = merge(local.wrongmove_legacy_labels, { "wrongmove/step" = each.key })
  }

  spec {
    # Never on a timer: 31 February matches no date, so even an unsuspended
    # CronJob starts no copy. The runbook starts each Job by hand.
    schedule                      = "0 0 31 2 *"
    timezone                      = "Etc/UTC"
    suspend                       = true
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 1

    job_template {
      metadata {
        labels = merge(local.wrongmove_legacy_labels, { "wrongmove/step" = each.key })
      }
      spec {
        # 0: a failed step is read from its log and started again by hand,
        # under a new Job name (the copy is idempotent).
        backoff_limit           = 0
        active_deadline_seconds = each.value.deadline
        template {
          metadata {
            labels = merge(local.wrongmove_legacy_labels, { "wrongmove/step" = each.key })
          }
          spec {
            restart_policy = "Never"
            image_pull_secrets {
              name = "ghcr-credentials"
            }
            security_context {
              run_as_non_root = true
              run_as_user     = 10001
              run_as_group    = 10001
              fs_group        = 10001
            }

            container {
              name    = "legacy-${each.key}"
              image   = local.wrongmove_app_image
              command = concat(["bun", "entrypoints/legacy-import.js"], each.value.args)

              dynamic "env" {
                for_each = concat(local.wrongmove_db_env, [
                  { name = "NODE_ENV", value = "production" },
                  ], each.value.mysql ? [
                  { name = "LEGACY_MYSQL_URL_FILE", value = "/secrets/legacy-mysql/url" },
                ] : [])
                content {
                  name  = env.value.name
                  value = env.value.value
                }
              }
              env {
                name = "SENTRY_DSN"
                value_from {
                  secret_key_ref {
                    name = local.wrongmove_telemetry_secret
                    key  = "sentry_dsn"
                  }
                }
              }

              volume_mount {
                name       = "db-password"
                mount_path = "/secrets/db"
                read_only  = true
              }
              dynamic "volume_mount" {
                for_each = each.value.mysql ? [1] : []
                content {
                  name       = "legacy-mysql"
                  mount_path = "/secrets/legacy-mysql"
                  read_only  = true
                }
              }

              resources {
                requests = { cpu = "100m", memory = each.value.request }
                limits   = { memory = each.value.limit }
              }
            }

            volume {
              name = "db-password"
              secret {
                secret_name  = "wrongmove-db-creds"
                default_mode = "0440"
                items {
                  key  = "DB_PASSWORD"
                  path = "password"
                }
              }
            }
            dynamic "volume" {
              for_each = each.value.mysql ? [1] : []
              content {
                name = "legacy-mysql"
                secret {
                  secret_name  = local.wrongmove_legacy_mysql
                  default_mode = "0440"
                  items {
                    key  = "LEGACY_MYSQL_URL"
                    path = "url"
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
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].job_template[0].spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE: moves with the app image
    ]
  }

  depends_on = [module.wrongmove, kubernetes_manifest.wrongmove_telemetry, kubernetes_manifest.wrongmove_legacy_mysql]
}
