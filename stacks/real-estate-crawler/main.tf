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
  pinned_api_image = "viktorbarzin/realestatecrawler:aac074ba"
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

# CI retrigger 2026-05-16T13:42:57+00:00 — bulk enrollment apply (pipeline #689 killed)
# CI retrigger v2 2026-05-16T13:46:35+00:00

# CI retrigger v3 2026-05-16T14:06:39Z

# CI retrigger v4 2026-05-16T14:13:59Z

# CI retrigger v5 2026-05-16T23:10:38Z

# CI retrigger v6 2026-05-16T23:18:58Z
