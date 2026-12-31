variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "nfs_server" { type = string }
variable "postgresql_host" { type = string }
variable "redis_host" { type = string }
locals {
  # Image tag for the two Deployments. trading's GHA build tags both images
  # 0.1.N and ends by triggering infra's .woodpecker/first-party-deploy.yml,
  # which sets that tag on every container (CI_SETS_IMAGE below), so this
  # value, the build running on 2026-10-12, is used only on a recreate. The
  # migrations Job keeps :latest: a Job's pod template is immutable, so a new
  # string would replace the Job and re-run it.
  image_tag = "0.1.108"

  common_env = {
    # TRADING_REDIS_URL is not here: each container reads it from the
    # trading-bot-redis Secret (kubernetes_manifest.redis_external_secret).
    TRADING_LOG_LEVEL                        = "INFO"
    TRADING_ALPACA_BASE_URL                  = "https://paper-api.alpaca.markets"
    TRADING_PAPER_TRADING                    = "true"
    TRADING_REDDIT_USER_AGENT                = "trading-bot/0.1"
    TRADING_WATCHLIST                        = "[\"AAPL\",\"TSLA\",\"NVDA\",\"MSFT\",\"GOOGL\"]"
    TRADING_BAR_TIMEFRAME                    = "5Min"
    TRADING_POLL_INTERVAL_SECONDS            = "60"
    TRADING_HISTORICAL_BARS                  = "100"
    TRADING_SNAPSHOT_INTERVAL_SECONDS        = "60"
    TRADING_FUNDAMENTALS_CACHE_TTL_HOURS     = "24"
    TRADING_RP_ID                            = "trading.viktorbarzin.me"
    TRADING_RP_NAME                          = "Trading Bot"
    TRADING_RP_ORIGIN                        = "https://trading.viktorbarzin.me"
    TRADING_CORS_ORIGINS                     = "[\"https://trading.viktorbarzin.me\"]"
    TRADING_MEET_KEVIN_POLL_INTERVAL_SECONDS = "10800"
    TRADING_MEET_KEVIN_DAILY_COST_CAP_USD    = "5"
    # Haiku-4-5 used in v1 because sk-ant-oat01 OAuth quota on Enterprise
    # trips a sticky multi-hour 429 on Sonnet after 5-10 burst calls.
    # Switch to "claude-sonnet-4-5" if/when the Enterprise quota allows.
    TRADING_MEET_KEVIN_LLM_MODEL      = "claude-haiku-4-5-20251001"
    TRADING_MEET_KEVIN_PROMPT_VERSION = "v2"
  }
}

# ADR-0066/0068: the one place this stack picks its restart group.
locals {
  rg = local.restart_groups.nice_to_have
}

resource "kubernetes_namespace" "trading-bot" {
  metadata {
    name = "trading-bot"
    labels = merge({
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
      name      = "trading-bot-secrets"
      namespace = "trading-bot"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "trading-bot-secrets"
        template = {
          data = {
            TRADING_ALPACA_API_KEY        = "{{ .alpaca_api_key }}"
            TRADING_ALPACA_SECRET_KEY     = "{{ .alpaca_secret_key }}"
            TRADING_JWT_SECRET_KEY        = "{{ .jwt_secret }}"
            TRADING_REDDIT_CLIENT_ID      = "{{ .reddit_client_id }}"
            TRADING_REDDIT_CLIENT_SECRET  = "{{ .reddit_client_secret }}"
            TRADING_ALPHA_VANTAGE_API_KEY = "{{ .alpha_vantage_api_key }}"
            TRADING_FMP_API_KEY           = "{{ .fmp_api_key }}"
            DBAAS_ROOT_PASSWORD           = "{{ .dbaas_root_password }}"
            # The agent pool (specs/003-agent-pool): the Anthropic SDK sends this
            # Client key as its bearer token to ANTHROPIC_BASE_URL.
            TRADING_ANTHROPIC_OAUTH_TOKEN = "{{ .agent_pool_key }}"
            ANTHROPIC_BASE_URL            = "http://agent-pool.agent-pool.svc.cluster.local:8317"
            TRADING_MEET_KEVIN_CHANNEL_ID = "{{ .meet_kevin_channel_id }}"
            TRADING_SLACK_WEBHOOK_URL     = "{{ .slack_webhook_url }}"
            TRADING_SLACK_BOT_TOKEN       = "{{ .slack_bot_token }}"
            # IMAP for the newsletter source. Reads spam@viktorbarzin.me, where
            # the catch-all delivers dailywealth-meetkevin@viktorbarzin.me.
            TRADING_KEVIN_IMAP_USER     = "{{ .imap_user }}"
            TRADING_KEVIN_IMAP_PASSWORD = "{{ .imap_password }}"
          }
        }
      }
      data = [
        { secretKey = "alpaca_api_key", remoteRef = { key = "trading-bot", property = "alpaca_api_key" } },
        { secretKey = "alpaca_secret_key", remoteRef = { key = "trading-bot", property = "alpaca_secret_key" } },
        { secretKey = "jwt_secret", remoteRef = { key = "trading-bot", property = "jwt_secret" } },
        { secretKey = "reddit_client_id", remoteRef = { key = "trading-bot", property = "reddit_client_id" } },
        { secretKey = "reddit_client_secret", remoteRef = { key = "trading-bot", property = "reddit_client_secret" } },
        { secretKey = "alpha_vantage_api_key", remoteRef = { key = "trading-bot", property = "alpha_vantage_api_key" } },
        { secretKey = "fmp_api_key", remoteRef = { key = "trading-bot", property = "fmp_api_key" } },
        { secretKey = "dbaas_root_password", remoteRef = { key = "trading-bot", property = "dbaas_root_password" } },
        { secretKey = "agent_pool_key", remoteRef = { key = "agent-pool", property = "client_key_trading_bot" } },
        { secretKey = "meet_kevin_channel_id", remoteRef = { key = "trading-bot", property = "meet_kevin_channel_id" } },
        { secretKey = "slack_webhook_url", remoteRef = { key = "trading-bot", property = "slack_webhook_url" } },
        # slack_bot_token is sourced from secret/viktor (shared bot identity), NOT secret/trading-bot.
        { secretKey = "slack_bot_token", remoteRef = { key = "viktor", property = "slack_bot_token" } },
        { secretKey = "imap_user", remoteRef = { key = "trading-bot", property = "imap_user" } },
        { secretKey = "imap_password", remoteRef = { key = "trading-bot", property = "imap_password" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.trading-bot]
}

# The shared Redis as the ACL user trading-bot, db 4: only this namespace's
# own key of Vault secret/redis/users (docs/runbooks/redis-acl.md). Every
# container reads TRADING_REDIS_URL with a secret_key_ref that is not
# optional, so a pod that starts before ESO has written the key waits for it
# instead of falling back to the app's localhost default. Reloader rolls the
# Deployments when the password changes.
resource "kubernetes_manifest" "redis_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "trading-bot-redis"
      namespace = "trading-bot"
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "trading-bot-redis"
        template = {
          engineVersion = "v2"
          data = {
            TRADING_REDIS_URL = "redis://trading-bot:{{ .password }}@${var.redis_host}:6379/4"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "redis/users"
          property = "trading-bot"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.trading-bot]
}

# DB credentials from Vault database engine (rotated every 24h)
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "trading-bot-db-creds"
      namespace = "trading-bot"
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "trading-bot-db-creds"
        template = {
          data = {
            TRADING_DATABASE_URL = "postgresql+asyncpg://trading:{{ .password }}@${var.postgresql_host}:5432/trading"
            DB_PASSWORD          = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-trading"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.trading-bot]
}

# Database init job - creates the trading database and user in PostgreSQL
resource "kubernetes_job" "db_init" {
  metadata {
    name      = "trading-bot-db-init"
    namespace = kubernetes_namespace.trading-bot.metadata[0].name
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
              # -d postgres: psql defaults database name to username; root user
              # doesn't have a root-named database, so be explicit.
              # Create role if not exists
              PGPASSWORD="$DBAAS_ROOT_PASSWORD" psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_roles WHERE rolname='trading'" | grep -q 1 || \
                PGPASSWORD="$DBAAS_ROOT_PASSWORD" psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE ROLE trading WITH LOGIN PASSWORD '$DB_PASSWORD'"
              # Create database if not exists
              PGPASSWORD="$DBAAS_ROOT_PASSWORD" psql -h ${var.postgresql_host} -U root -d postgres -tc "SELECT 1 FROM pg_database WHERE datname='trading'" | grep -q 1 || \
                PGPASSWORD="$DBAAS_ROOT_PASSWORD" psql -h ${var.postgresql_host} -U root -d postgres -c "CREATE DATABASE trading OWNER trading"
              # Grant privileges
              PGPASSWORD="$DBAAS_ROOT_PASSWORD" psql -h ${var.postgresql_host} -U root -d postgres -c "GRANT ALL PRIVILEGES ON DATABASE trading TO trading"
              # Try to enable timescaledb (allow failure)
              PGPASSWORD="$DBAAS_ROOT_PASSWORD" psql -h ${var.postgresql_host} -U root -d trading -c "CREATE EXTENSION IF NOT EXISTS timescaledb CASCADE" || true
              echo "Database init complete"
            EOT
          ]
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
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
    # admission. A Job's pod template is immutable, so Terraform can't update
    # that in place — it would REPLACE the Job and re-run it on every apply.
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

# Migrations job - runs alembic migrations
resource "kubernetes_job" "migrations" {
  metadata {
    name      = "trading-bot-migrations"
    namespace = kubernetes_namespace.trading-bot.metadata[0].name
  }
  spec {
    template {
      metadata {}
      spec {
        # ADR-0002: images now come from PRIVATE ghcr, so every pod needs the
        # ghcr-credentials Secret that the kyverno stack clones into this
        # namespace (allowlisted in kyverno/modules/kyverno/ghcr-credentials.tf).
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        container {
          name              = "migrations"
          image             = "ghcr.io/viktorbarzin/trading-bot-service:latest"
          image_pull_policy = "Always"
          command           = ["python", "-m", "alembic", "upgrade", "head"]
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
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
    create = "5m"
  }
  depends_on = [kubernetes_job.db_init, kubernetes_manifest.redis_external_secret]
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: Kyverno mutates the pod dns_config (ndots) on
    # admission. A Job's pod template is immutable, so Terraform can't update
    # that in place — it would REPLACE the Job and re-run it on every apply.
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,
    ]
  }
}

# Frontend deployment - dashboard + api-gateway
resource "kubernetes_deployment" "trading-bot-frontend" {
  metadata {
    name      = "trading-bot-frontend"
    namespace = kubernetes_namespace.trading-bot.metadata[0].name
    labels = {
      app  = "trading-bot-frontend"
      tier = local.tiers.edge
    }
    annotations = {
      "reloader.stakater.com/auto" = "true"
    }
  }
  spec {
    replicas = 1
    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = 0
        max_surge       = 1
      }
    }
    selector {
      match_labels = {
        app = "trading-bot-frontend"
      }
    }
    template {
      metadata {
        labels = {
          app = "trading-bot-frontend"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432,redis-master.redis:6379"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # ADR-0002: images now come from PRIVATE ghcr, so every pod needs the
        # ghcr-credentials Secret that the kyverno stack clones into this
        # namespace (allowlisted in kyverno/modules/kyverno/ghcr-credentials.tf).
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        container {
          name  = "dashboard"
          image = "ghcr.io/viktorbarzin/trading-bot-dashboard:${local.image_tag}"
          port {
            container_port = 80
            protocol       = "TCP"
          }
          # /health is proxied by the dashboard nginx to api-gateway's login-free /health, so it checks both containers.
          readiness_probe {
            http_get {
              path = "/health"
              port = 80
            }
            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 3
            failure_threshold     = 3
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "64Mi"
            }
            limits = {
              memory = "64Mi"
            }
          }
        }
        container {
          name    = "api-gateway"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.api_gateway.main"]
          port {
            container_port = 8000
            protocol       = "TCP"
          }
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          resources {
            requests = {
              cpu    = "50m"
              memory = "256Mi"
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
    # CI_SETS_IMAGE: first-party images, deployed by their own CI
    # (scripts/first-party-deploy.sh sets dashboard and api-gateway).
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,
      spec[0].template[0].spec[0].container[1].image,
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ]
  }
  depends_on = [kubernetes_job.migrations, kubernetes_manifest.redis_external_secret]
}

# Workers deployment - all background microservices
resource "kubernetes_deployment" "trading-bot-workers" {
  metadata {
    name      = "trading-bot-workers"
    namespace = kubernetes_namespace.trading-bot.metadata[0].name
    labels = {
      app  = "trading-bot-workers"
      tier = local.tiers.edge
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
        app = "trading-bot-workers"
      }
    }
    template {
      metadata {
        labels = {
          app = "trading-bot-workers"
        }
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432,redis-master.redis:6379"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # ADR-0002: images now come from PRIVATE ghcr, so every pod needs the
        # ghcr-credentials Secret that the kyverno stack clones into this
        # namespace (allowlisted in kyverno/modules/kyverno/ghcr-credentials.tf).
        image_pull_secrets {
          name = "ghcr-credentials"
        }

        container {
          name    = "signal-generator"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.signal_generator.main"]
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env {
            name  = "TRADING_OTEL_METRICS_PORT"
            value = "9093"
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        container {
          name    = "learning-engine"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.learning_engine.main"]
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env {
            name  = "TRADING_OTEL_METRICS_PORT"
            value = "9095"
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        container {
          name    = "market-data"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.market_data.main"]
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env {
            name  = "TRADING_OTEL_METRICS_PORT"
            value = "9096"
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        container {
          name    = "meet-kevin-watcher"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.meet_kevin_watcher.main"]
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env {
            name  = "TRADING_OTEL_METRICS_PORT"
            value = "9097"
          }
          # Newsletter source ("The Daily Wealth") — the watcher's second loop.
          # IMAP creds arrive via trading-bot-secrets (env_from below).
          env {
            name  = "TRADING_KEVIN_NEWSLETTER_ENABLED"
            value = "true"
          }
          env {
            name  = "TRADING_KEVIN_NEWSLETTER_ADDRESS"
            value = "dailywealth-meetkevin@viktorbarzin.me"
          }
          env {
            name  = "TRADING_KEVIN_IMAP_HOST"
            value = "mailserver.mailserver.svc.cluster.local"
          }
          # Interim cadence while the real send time is unknown. Each issue
          # records sent_at + received_at, so once the send time is observed the
          # source row's poll_cron takes over (PATCH the API, no deploy) and this
          # becomes the safety net.
          env {
            name  = "TRADING_KEVIN_NEWSLETTER_POLL_INTERVAL_SECONDS"
            value = "7200"
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          # yt-dlp and ffmpeg run inside this container next to the ~130 MiB
          # watcher. At a 256Mi limit they re-read their own files from the node
          # disk for hours (912 reads/s on 2026-12-23). The request stays low:
          # the extra room is used for a minute or two per new video.
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory = "1Gi"
            }
          }
        }
        container {
          name    = "kevin-signal-bridge"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.kevin_signal_bridge.main"]
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env {
            name  = "TRADING_OTEL_METRICS_PORT"
            value = "9098"
          }
          # Phase 2: kill-switch ON — bridge publishes to signals:generated.
          env {
            name  = "TRADING_KEVIN_ENABLE_TRADING"
            value = "true"
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
        container {
          name    = "trade-executor"
          image   = "ghcr.io/viktorbarzin/trading-bot-service:${local.image_tag}"
          command = ["python", "-m", "services.trade_executor.main"]
          dynamic "env" {
            for_each = local.common_env
            content {
              name  = env.key
              value = env.value
            }
          }
          env {
            name = "TRADING_REDIS_URL"
            value_from {
              secret_key_ref {
                name = "trading-bot-redis"
                key  = "TRADING_REDIS_URL"
              }
            }
          }
          env {
            name  = "TRADING_OTEL_METRICS_PORT"
            value = "9099"
          }
          # TRADING_PAPER_TRADING is deliberately NOT redeclared here: the
          # dynamic block above already emits it from local.common_env (same
          # value, "true"), so a static copy made Terraform render 26 env
          # entries against the 25 that are live. An env list is positional,
          # so that one extra entry shifted the five below it by one and read
          # as four renames plus an "added" TRADING_SLACK_CHANNEL — drift no
          # apply could settle, because the duplicate was in the config.
          # Kevin v2 risk caps (per services/trade_executor/config.py)
          env {
            name  = "TRADING_KEVIN_DAILY_TRADE_CAP"
            value = "10"
          }
          env {
            name  = "TRADING_KEVIN_DAILY_ALLOC_CAP_USD"
            value = "20000"
          }
          env {
            name  = "TRADING_KEVIN_EQUITY_DRAWDOWN_HALT_PCT"
            value = "0.20"
          }
          env {
            name  = "TRADING_KEVIN_DAILY_LOSS_CIRCUIT_PCT"
            value = "0.05"
          }
          # Slack channel for trade alerts. User must create #trading-bot
          # in Slack UI; bot uses chat:write.public so no invite needed.
          env {
            name  = "TRADING_SLACK_CHANNEL"
            value = "trading-bot"
          }
          env_from {
            secret_ref {
              name = "trading-bot-secrets"
            }
          }
          env_from {
            secret_ref {
              name = "trading-bot-db-creds"
            }
          }
          resources {
            requests = {
              cpu    = "10m"
              memory = "128Mi"
            }
            limits = {
              memory = "256Mi"
            }
          }
        }
      }
    }
  }
  lifecycle {
    # CI_SETS_IMAGE: first-party images, deployed by their own CI
    # (scripts/first-party-deploy.sh sets all 6 worker containers).
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,
      spec[0].template[0].spec[0].container[1].image,
      spec[0].template[0].spec[0].container[2].image,
      spec[0].template[0].spec[0].container[3].image,
      spec[0].template[0].spec[0].container[4].image,
      spec[0].template[0].spec[0].container[5].image,
      spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1: Kyverno admission webhook mutates dns_config with ndots=2
    ]
  }
  depends_on = [kubernetes_job.migrations, kubernetes_manifest.redis_external_secret]
}

resource "kubernetes_service" "trading-bot-frontend" {
  metadata {
    name      = "trading-bot-frontend"
    namespace = kubernetes_namespace.trading-bot.metadata[0].name
    labels = {
      app = "trading-bot-frontend"
    }
  }
  spec {
    selector = {
      app = "trading-bot-frontend"
    }
    port {
      port        = 80
      target_port = 80
    }
  }
}

module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.trading-bot.metadata[0].name
  name            = "trading"
  service_name    = "trading-bot-frontend"
  tls_secret_name = var.tls_secret_name
  # auth = "app": app has its own WebAuthn/passkey + JWT auth (RP_ID=trading.viktorbarzin.me); Authentik would 302-break the WebAuthn XHR + /ws WebSocket
  auth = "app"
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Trading Bot"
    "gethomepage.dev/description"  = "Automated trading"
    "gethomepage.dev/icon"         = "mdi-chart-line"
    "gethomepage.dev/group"        = "Finance & Personal"
    "gethomepage.dev/pod-selector" = ""
  }
}

# CI retrigger v6 2026-05-16T23:18:58Z
