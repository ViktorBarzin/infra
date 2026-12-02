variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "redis_host" { type = string }
variable "mysql_host" { type = string }

resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "real-estate-crawler-secrets"
      namespace = "realestate-crawler"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "real-estate-crawler-secrets"
      }
      dataFrom = [{
        extract = {
          key = "real-estate-crawler"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.realestate-crawler]
}

# The shared Redis as the ACL user realestate-crawler: only this namespace's
# own key of Vault secret/redis/users (docs/runbooks/redis-acl.md). Celery's
# broker (db 0) and result backend (db 1); the API derives its rate-limit
# client (db 3) and its WebSocket pub/sub client from CELERY_BROKER_URL. The
# Deployments read both keys with a secret_key_ref that is not optional, so a
# pod started before ESO has written them waits instead of falling back to
# the localhost default. Reloader rolls them when the password changes.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "realestate-crawler-redis"
      namespace = "realestate-crawler"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "realestate-crawler-redis"
        template = {
          engineVersion = "v2"
          data = {
            CELERY_BROKER_URL     = "redis://realestate-crawler:{{ .password }}@${var.redis_host}:6379/0"
            CELERY_RESULT_BACKEND = "redis://realestate-crawler:{{ .password }}@${var.redis_host}:6379/1"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "realestate-crawler"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.realestate-crawler]
}

# DB credentials from Vault database engine (rotated automatically)
# Provides DB_CONNECTION_STRING that auto-updates when password rotates
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "realestate-crawler-db-creds"
      namespace = "realestate-crawler"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "realestate-crawler-db-creds"
        template = {
          data = {
            DB_CONNECTION_STRING = "mysql://wrongmove:{{ .password }}@${var.mysql_host}:3306/wrongmove"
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
  depends_on = [kubernetes_namespace.realestate-crawler]
}

# Slack webhook for new-signup alerts. Projects the shared incoming webhook at
# Vault secret/viktor -> alertmanager_slack_api_url, the same one the monitoring
# alert digest posts with, so #alerts keeps one source for its URL. The app's own
# notification_settings entry has an empty webhook_url, which is why nothing it
# sent was ever delivered. Same approach as stacks/goldmane-edge-aggregator.
resource "kubernetes_manifest" "slack_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "realestate-crawler-slack"
      namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "realestate-crawler-slack"
      }
      data = [{
        secretKey = "SLACK_WEBHOOK_URL"
        remoteRef = {
          key      = "viktor"
          property = "alertmanager_slack_api_url"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.realestate-crawler]
}

# DockerHub pull-secret — image is private on DockerHub
# (viktorbarzin/realestatecrawler and viktorbarzin/immoweb). Without auth a
# node that does not already have the image cached cannot pull it. ESO
# renders the dockerconfigjson server-side (Sprig `b64enc`) so the PAT never
# sits in K8s in cleartext.
resource "kubernetes_manifest" "dockerhub_pull_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "dockerhub-pull-secret"
      namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "dockerhub-pull-secret"
        template = {
          type = "kubernetes.io/dockerconfigjson"
          data = {
            ".dockerconfigjson" = "{\"auths\":{\"https://index.docker.io/v1/\":{\"username\":\"viktorbarzin\",\"password\":\"{{ .pat }}\",\"auth\":\"{{ printf \"viktorbarzin:%s\" .pat | b64enc }}\"}}}"
          }
        }
      }
      data = [{
        secretKey = "pat"
        remoteRef = {
          key      = "viktor"
          property = "dockerhub_registry_password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.realestate-crawler]
}

locals {
  # Periodic scrape schedules consumed by celery-beat via SCRAPE_SCHEDULES env var.
  # Schema: config/schedule_config.py:ScheduleConfig. Cron fields are UTC.
  # Daily RENT London studio-3 bed £1,200-6,000 at 03:00 UTC.
  # Daily BUY London studio-3 bed £250k-2M at 15:00 UTC.
  # Until the cutover, MySQL is the only Rightmove source, so these ranges
  # match the new app's (realestate-crawler docs/plans/2026-11-29-market-launch.md).
  # min_bedrooms 0 is a studio: the query splitter makes one subquery per
  # bedroom count, 0 included. BUY runs 12 h after RENT because both take one
  # scrape lock: on 29 Nov 2026 the 03:00 rent run still held it at 04:00 and
  # the buy run was skipped.
  scrape_schedules = jsonencode([
    {
      name           = "london-rent-daily"
      listing_type   = "RENT"
      minute         = "0"
      hour           = "3"
      day_of_week    = "*"
      min_bedrooms   = 0
      max_bedrooms   = 3
      min_price      = 1200
      max_price      = 6000
      district_names = ["London"]
    },
    {
      name           = "london-buy-daily"
      listing_type   = "BUY"
      minute         = "0"
      hour           = "15"
      day_of_week    = "*"
      min_bedrooms   = 0
      max_bedrooms   = 3
      min_price      = 250000
      max_price      = 2000000
      district_names = ["London"]
    },
  ])

  # The images running live when the cutover to the TypeScript app was
  # prepared. CI still sets the running tag (image stays in ignore_changes),
  # so these do not change a live Deployment. They matter after a revert of
  # the cutover commit: the recreated Deployments start these exact builds,
  # not whatever :latest is on DockerHub by then.
  # Re-pin to the live tags just before the cutover commit:
  #   kubectl -n realestate-crawler get deploy -o jsonpath='{range .items[*]}{.metadata.name}={.spec.template.spec.containers[0].image}{"\n"}{end}'
  # Runbook: realestate-crawler docs/runbooks/cutover.md, "Revert".
  pinned_api_image = "viktorbarzin/realestatecrawler:27ce5a11"
  pinned_ui_image  = "viktorbarzin/immoweb:a22ff4cf"
}


resource "kubernetes_namespace" "realestate-crawler" {
  metadata {
    name = "realestate-crawler"
    labels = {
      "istio-injection" : "disabled"
      tier = local.tiers.aux
    }
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

module "tls_secret" {
  source          = "../../modules/kubernetes/setup_tls_secret"
  namespace       = kubernetes_namespace.realestate-crawler.metadata[0].name
  tls_secret_name = var.tls_secret_name
}

module "nfs_data_host" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "real-estate-crawler-data-host"
  namespace          = kubernetes_namespace.realestate-crawler.metadata[0].name
  nfs_server         = "192.168.1.127"
  nfs_path           = "/srv/nfs/real-estate-crawler"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "realestate-crawler-ui" {
  metadata {
    name      = "realestate-crawler-ui"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      app  = "realestate-crawler-ui"
      tier = local.tiers.aux
    }
  }
  spec {
    replicas = 2
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 0
        max_surge       = 1
      }
    }
    selector {
      match_labels = {
        app = "realestate-crawler-ui"
      }
    }
    template {
      metadata {
        labels = {
          app = "realestate-crawler-ui"
        }
      }
      spec {
        image_pull_secrets {
          name = "dockerhub-pull-secret"
        }
        container {
          name  = "realestate-crawler-ui"
          image = local.pinned_ui_image
          port {
            name           = "http"
            container_port = 8080
            protocol       = "TCP"
          }
          env {
            name  = "ENV"
            value = "prod"
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE — .woodpecker/deploy.yml sets an immutable :<sha> tag
    ]
  }
}

resource "kubernetes_service" "realestate-crawler-ui" {
  metadata {
    name      = "realestate-crawler-ui"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      "app" = "realestate-crawler-ui"
    }
  }

  spec {
    selector = {
      app = "realestate-crawler-ui"
    }
    port {
      port        = 80
      target_port = 8080
    }
  }
}

resource "kubernetes_deployment" "realestate-crawler-api" {
  # SLACK_WEBHOOK_URL is env-injected from the secret below, so it has to exist
  # before the pod starts or the container fails to schedule.
  depends_on = [kubernetes_manifest.slack_external_secret, kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "realestate-crawler-api"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      app  = "realestate-crawler-api"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    # Two replicas so losing one pod (rollout, eviction, node drain) is not a
    # full outage. Safe here because the only mount is the RWX NFS PVC.
    replicas = 2
    # Roll in place rather than surging. The namespace tier-quota caps
    # requests.memory at 3Gi and the namespace already requests 2688Mi, so a
    # third 512Mi api pod cannot be admitted — with max_surge=1 the rollout
    # wedges on "exceeded quota: tier-quota" and the Deployment never updates.
    # Replacing one pod at a time needs no headroom, and with two replicas plus
    # the readiness probe below one pod keeps serving throughout, so this is
    # still a zero-downtime roll.
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 1
        max_surge       = 0
      }
    }
    selector {
      match_labels = {
        app = "realestate-crawler-api"
      }
    }
    template {
      metadata {
        labels = {
          app                             = "realestate-crawler-api"
          "kubernetes.io/cluster-service" = "true"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "mysql.dbaas:3306,redis-master.redis:6379"
        }
      }
      spec {
        image_pull_secrets {
          name = "dockerhub-pull-secret"
        }
        container {
          name  = "realestate-crawler-api"
          image = local.pinned_api_image
          env {
            name  = "ENV"
            value = "prod"
          }
          env {
            name = "DB_CONNECTION_STRING"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-db-creds"
                key  = "DB_CONNECTION_STRING"
              }
            }
          }
          env {
            name = "CELERY_BROKER_URL"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-redis"
                key  = "CELERY_BROKER_URL"
              }
            }
          }
          env {
            name = "CELERY_RESULT_BACKEND"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-redis"
                key  = "CELERY_RESULT_BACKEND"
              }
            }
          }

          env {
            name  = "UVICORN_LOG_LEVEL"
            value = "debug"
          }
          env {
            name  = "OSRM_FOOT_URL"
            value = "http://osrm-foot.osm-routing.svc.cluster.local:5000"
          }
          env {
            name  = "OSRM_BICYCLE_URL"
            value = "http://osrm-bicycle.osm-routing.svc.cluster.local:5000"
          }
          env {
            name  = "OTP_URL"
            value = "http://otp.osm-routing.svc.cluster.local:8080"
          }
          # New-signup alerts. The app's own notification_settings entry carries
          # an empty webhook_url, so nothing it sent was ever delivered; this
          # projects the shared homelab webhook instead (same one the monitoring
          # alert digest uses) rather than minting a second one.
          env {
            name = "SLACK_WEBHOOK_URL"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-slack"
                key  = "SLACK_WEBHOOK_URL"
              }
            }
          }
          # That webhook posts to its own default channel unless a message names
          # one, which is how alert_digest.py targets #alerts.
          env {
            name  = "SLACK_CHANNEL"
            value = "#alerts"
          }
          env {
            name  = "WEBAUTHN_RP_ID"
            value = "wrongmove.viktorbarzin.me"
          }
          env {
            name  = "WEBAUTHN_ORIGIN"
            value = "https://wrongmove.viktorbarzin.me"
          }
          # Passkey registration is open to anyone (2026-08-10). The
          # PASSKEY_ALLOWED_EMAILS allowlist that used to live here is gone: it
          # was added because app users can call /api/poi/*, believed at the
          # time to spend Google Maps routing credits, which was corrected the
          # next day — POI distances run on self-hosted OSRM/OTP.
          #
          # What replaced it lives in the app: registration refuses any address
          # that already has a user row. The Authentik "Wrongmove Users" who
          # sign in via SSO hold reserved rows so a self-asserted signup cannot
          # claim their identity — ADDING SOMEONE TO THAT GROUP MEANS INSERTING
          # THEIR ROW TOO. See docs/runbooks/wrongmove-user-onboarding.md and
          # realestate-crawler docs/plans/2026-08-10-open-signup-and-signup-alerts.md.
          # api/config.py gates its production guards on APP_ENV, but this
          # deployment only ever set ENV, so every guard was inert: the API ran
          # on the default JWT secret and served /docs publicly. Setting APP_ENV
          # arms them, which in turn REQUIRES both JWT_SECRET and OIDC_CLIENT_ID
          # below — config.py raises at import time if either is missing. Keep
          # all three together.
          env {
            name  = "APP_ENV"
            value = "production"
          }
          # Audience for verifying Authentik-issued tokens (api/auth.py passes it
          # to jwt.decode). Empty until now, so every SSO login failed audience
          # validation while passkey login kept working. The Authentik app and
          # provider are in authentik.tf; keep this value equal to the
          # provider's client_id there. Not a secret: the provider is a
          # public/PKCE client and the same id ships in the frontend bundle.
          env {
            name  = "OIDC_CLIENT_ID"
            value = "5AJKRgcdgVm1OyApBzFkadDFfStW9a555zwv2MOe"
          }
          # Signing key for passkey-issued JWTs. Without it api/config.py falls
          # back to the literal "change-me-in-production" that ships in the repo,
          # so anyone could mint a token the API accepts (verified against prod
          # 2026-08-09 — /api/status returned 200 for a locally forged token).
          env {
            name = "JWT_SECRET"
            value_from {
              secret_key_ref {
                name = "real-estate-crawler-secrets"
                key  = "jwt_secret"
              }
            }
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). optional
          # so the Secret not yet written, or an image without telemetry,
          # changes nothing.
          env {
            name  = "TELEMETRY_HOST"
            value = "http://event-pipeline.rybbit.svc.cluster.local"
          }
          env {
            name  = "TELEMETRY_ENVIRONMENT"
            value = "production"
          }
          env {
            name = "TELEMETRY_WRITE_KEY"
            value_from {
              secret_key_ref {
                name     = kubernetes_secret.wrongmove_telemetry.metadata[0].name
                key      = "write_key"
                optional = true
              }
            }
          }
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = kubernetes_secret.wrongmove_telemetry.metadata[0].name
                key      = "sentry_dsn"
                optional = true
              }
            }
          }
          port {
            name           = "http"
            container_port = 5001
            protocol       = "TCP"
          }
          # The deployment had NO probes, so with maxUnavailable=0 the rollout
          # still cut traffic: with nothing to gate on, kubelet marks a new pod
          # Ready the moment the container starts, and the Service sends traffic
          # before uvicorn has bound the port — the container runs alembic
          # migrations first, so that window is seconds, not milliseconds. Every
          # deploy therefore produced a burst of 502/504 and flipped the UI's
          # health indicator to "Disconnected".
          #
          # Both probes target /api/version: unauthenticated by design and it
          # touches no database, so a DB blip cannot pull every pod out of the
          # Service at once. Deliberately NO livenessProbe — these handlers do
          # blocking DB work on the event loop, so a slow query looks identical
          # to a hung process and liveness would restart a pod that is merely
          # busy.
          startup_probe {
            http_get {
              path = "/api/version"
              port = 5001
            }
            period_seconds    = 5
            failure_threshold = 30 # ~150s budget to cover alembic migrations
          }
          readiness_probe {
            http_get {
              path = "/api/version"
              port = 5001
            }
            period_seconds    = 10
            timeout_seconds   = 5
            failure_threshold = 3
          }
          # 256Mi OOMKilled the pod on a default-filter /api/listing_geojson
          # request (rentlisting is ~108k rows; the endpoint caps at 5k features
          # but still builds them all in memory). Idle RSS measured 173Mi on
          # 2026-08-09, leaving ~83Mi for any request. Bumped to 512Mi.
          # The LIMIT is what that OOM needed and it stays 512Mi. The request
          # went 512Mi -> 384Mi on 2026-11-02, after the k8s upgrade drain could not place evicted pods: 30-day peak working set 309Mi.
          resources {
            requests = {
              cpu    = "15m"
              memory = "384Mi"
            }
            limits = {
              memory = "512Mi"
            }
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE — .woodpecker/deploy.yml sets an immutable :<sha> tag
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}
resource "kubernetes_service" "realestate-crawler-api" {
  metadata {
    name      = "realestate-crawler-api"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      "app" = "realestate-crawler-api"
    }
  }

  spec {
    selector = {
      app = "realestate-crawler-api"
    }
    port {
      port        = 80
      target_port = 5001
    }
  }
}

# The per-site Anubis instance was folded into the shared one in
# stacks/turnstile-gate on 2026-10-16; see docs/plans/2026-10-16-turnstile-sitewide-design.md.

module "ingress" {
  source    = "../../modules/kubernetes/ingress_factory"
  auth      = "none" # Anubis-fronted; PoW challenge gates bots, no Authentik
  dns_type  = "proxied"
  namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
  name      = "wrongmove"
  # Straight to the backend since the 2026-10-16 fold: the strict Turnstile gate
  # and the shared Anubis (stacks/turnstile-gate) do the bot check.
  service_name     = "realestate-crawler-ui"
  port             = 80
  turnstile_strict = true
  # real-ip (sets X-Real-Ip for Anubis's cookie) is auto-attached by
  # ingress_factory for anubis-* backends — no per-site wiring needed.
  extra_middlewares = ["traefik-x402@kubernetescrd"]
  anti_ai_scraping  = false
  tls_secret_name   = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Wrongmove"
    "gethomepage.dev/description"  = "Property search"
    "gethomepage.dev/icon"         = "home-assistant.png"
    "gethomepage.dev/group"        = "Finance & Personal"
    "gethomepage.dev/pod-selector" = ""
  }
}

module "ingress-api" {
  source = "../../modules/kubernetes/ingress_factory"
  # Wrongmove's public UI is Anubis-fronted (auth = "none" on the / path); this
  # /api ingress serves XHRs from that public UI. Forward-auth here would
  # break the UI.
  # auth = "none": XHR endpoint for the Anubis-fronted public UI; forward-auth would break CORS.
  auth            = "none"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.realestate-crawler.metadata[0].name
  name            = "wrongmove-api"
  homepage_group  = "Finance & Personal"
  host            = "wrongmove"
  service_name    = "realestate-crawler-api"
  ingress_path    = ["/api"]
  tls_secret_name = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/enabled" = "false"
  }
}


# Celery worker for background task processing
resource "kubernetes_deployment" "realestate-crawler-celery" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "realestate-crawler-celery"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      app  = "realestate-crawler-celery"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    # Recreate, because surging needs a second 1Gi pod and the namespace
    # tier-quota (3Gi requests.memory) has no room for one — the roll would sit
    # on "exceeded quota: tier-quota" and the worker would silently stay on its
    # old image. This is the documented house answer for a quota-tight rollout.
    # A background Celery worker tolerates the brief gap: Redis holds the queue,
    # and one worker at a time also avoids two workers overlapping on a task.
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = {
        app = "realestate-crawler-celery"
      }
    }
    template {
      metadata {
        labels = {
          app = "realestate-crawler-celery"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "mysql.dbaas:3306,redis-master.redis:6379"
        }
      }
      spec {
        image_pull_secrets {
          name = "dockerhub-pull-secret"
        }
        container {
          name    = "celery-worker"
          image   = local.pinned_api_image
          command = ["python", "-m", "celery", "-A", "celery_app", "worker", "--loglevel=info", "--pool=threads"]
          # 512Mi OOMed during full London RENT 1-2 bed scrape (~76k existing IDs
          # + 10k fetched into memory at concurrency=8 threads). Bumped to 1Gi.
          # The 1-2 bed rent scrape still reached 1023Mi and the pod restarted
          # during the 25 and 27 Nov 2026 runs (OOMKilled), and the studio-3
          # bed ranges fetch about twice the IDs, so the limit is 2Gi. The request stays 1Gi: the namespace
          # quota allows 3Gi of requests and 2Gi here would pass it.
          resources {
            requests = {
              cpu    = "15m"
              memory = "1Gi"
            }
            limits = {
              memory = "2Gi"
            }
          }
          port {
            name           = "metrics"
            container_port = 9090
            protocol       = "TCP"
          }
          env {
            name  = "ENV"
            value = "prod"
          }
          env {
            name = "DB_CONNECTION_STRING"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-db-creds"
                key  = "DB_CONNECTION_STRING"
              }
            }
          }
          env {
            name = "CELERY_BROKER_URL"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-redis"
                key  = "CELERY_BROKER_URL"
              }
            }
          }
          env {
            name = "CELERY_RESULT_BACKEND"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-redis"
                key  = "CELERY_RESULT_BACKEND"
              }
            }
          }
          # No SLACK_WEBHOOK_URL here: no Celery task sends notifications, and
          # the only caller left is the signup alert on the api deployment.
          env {
            name  = "OSRM_FOOT_URL"
            value = "http://osrm-foot.osm-routing.svc.cluster.local:5000"
          }
          env {
            name  = "OSRM_BICYCLE_URL"
            value = "http://osrm-bicycle.osm-routing.svc.cluster.local:5000"
          }
          env {
            name  = "OTP_URL"
            value = "http://otp.osm-routing.svc.cluster.local:8080"
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). optional
          # so the Secret not yet written, or an image without telemetry,
          # changes nothing.
          env {
            name  = "TELEMETRY_ENVIRONMENT"
            value = "production"
          }
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = kubernetes_secret.wrongmove_telemetry.metadata[0].name
                key      = "sentry_dsn"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE — .woodpecker/deploy.yml sets :<sha>
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "realestate-crawler-celery-metrics" {
  metadata {
    name      = "realestate-crawler-celery-metrics"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      "app" = "realestate-crawler-celery"
    }
  }

  spec {
    selector = {
      app = "realestate-crawler-celery"
    }
    port {
      port        = 9090
      target_port = 9090
    }
  }
}

# Celery beat for scheduled task management
resource "kubernetes_deployment" "realestate-crawler-celery-beat" {
  depends_on = [kubernetes_manifest.redis_external_secret]
  metadata {
    name      = "realestate-crawler-celery-beat"
    namespace = kubernetes_namespace.realestate-crawler.metadata[0].name
    labels = {
      app  = "realestate-crawler-celery-beat"
      tier = local.tiers.aux
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate" # Only one beat instance should run at a time
    }
    selector {
      match_labels = {
        app = "realestate-crawler-celery-beat"
      }
    }
    template {
      metadata {
        labels = {
          app = "realestate-crawler-celery-beat"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "mysql.dbaas:3306,redis-master.redis:6379"
        }
      }
      spec {
        image_pull_secrets {
          name = "dockerhub-pull-secret"
        }
        container {
          name  = "celery-beat"
          image = local.pinned_api_image
          # In-memory scheduler. The schedules come from SCRAPE_SCHEDULES, so
          # the default PersistentScheduler's shelf at /app/celerybeat-schedule
          # holds nothing we need. It raised "invalid operation on closed
          # shelf" on 2026-11-24 and 2026-11-29 and left beat running without
          # scheduling anything until someone restarted it.
          command = ["python", "-m", "celery", "-A", "celery_app", "beat", "-S", "celery.beat:Scheduler", "--loglevel=info"]
          resources {
            requests = {
              cpu    = "10m"
              memory = "256Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
          env {
            name  = "ENV"
            value = "prod"
          }
          env {
            name = "DB_CONNECTION_STRING"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-db-creds"
                key  = "DB_CONNECTION_STRING"
              }
            }
          }
          env {
            name = "CELERY_BROKER_URL"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-redis"
                key  = "CELERY_BROKER_URL"
              }
            }
          }
          env {
            name = "CELERY_RESULT_BACKEND"
            value_from {
              secret_key_ref {
                name = "realestate-crawler-redis"
                key  = "CELERY_RESULT_BACKEND"
              }
            }
          }
          env {
            name  = "SCRAPE_SCHEDULES"
            value = local.scrape_schedules
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). optional
          # so the Secret not yet written, or an image without telemetry,
          # changes nothing.
          env {
            name  = "SERVICE_NAME"
            value = "celery-beat"
          }
          env {
            name  = "TELEMETRY_ENVIRONMENT"
            value = "production"
          }
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = kubernetes_secret.wrongmove_telemetry.metadata[0].name
                key      = "sentry_dsn"
                optional = true
              }
            }
          }
          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = module.nfs_data_host.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,         # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image, # CI_SETS_IMAGE — .woodpecker/deploy.yml sets :<sha>
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
}

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z
