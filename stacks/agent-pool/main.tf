# agent-pool: the Pool (specs/003-agent-pool, ADR-0052,
# docs/architecture/agent-pool.md). CLIProxyAPI holds the Agent subscriptions;
# every person and agent reaches Anthropic and OpenAI through it with its own
# Client key. claude-breakglass does not.
#
#   devvm Claude Code / T3 / pi / Codex --HTTPS (LAN, VPN)--> ai.viktorbarzin.me/v1
#   in-cluster agents -------------------HTTP---------------> agent-pool.agent-pool.svc:8317/v1
#   Viktor's browser --HTTPS + Authentik + management key---> ai.viktorbarzin.me (panel)
#   collector sidecar --usage queue--> claude-sessions ClickHouse claude.pool_requests
#   loop sidecar --credentials API--> Vault secret/agent-pool-auths (hourly)
#
# Terraform owns the config (rendered by ESO from Vault secret/agent-pool and
# copied onto the volume at every start, so a panel edit to config does not
# survive a restart). The Agent subscriptions signed in through the panel are
# runtime state on the volume (sub.runtime), backed up to Vault.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  rg        = local.restart_groups.critical
  namespace = "agent-pool"
  image     = "docker.io/eceasy/cli-proxy-api:v8.1.39"
  python    = "docker.io/library/python:3.15.3-alpine"
  # One Client key per OS user and per in-cluster agent (key.per-principal).
  # Each is secret/agent-pool#client_key_<name with _>, value pool-<name>-<40 hex>.
  clients = [
    "wizard", "emo", "ivanpetrov", "ancamilea",
    "claude-agent-service", "t3-afk", "trading-bot", "orchestrator-sandbox",
  ]
  # Simulated subscription limits (spec 003, limits.*): what a client's
  # requests would cost at Anthropic's list price, per rolling 5h and 7d
  # window, before the plan stops them. Community estimates for Opus 5.5,
  # +-50%, not measured: Max is 5x Pro, Ultra 10x Pro on the week and has no
  # 5h window. Calibrate from the ratelimit headers in claude.pool_requests
  # once a real Pro, Max or Ultra seat serves through the Pool. A new plan here
  # shows up in the Grafana plan picker on its own.
  plans = {
    pro   = { "5h" = 35, "7d" = 280 }
    max   = { "5h" = 175, "7d" = 1300 }
    ultra = { "7d" = 2500 }
  }
  # The plan each client is compared against for the AgentPoolPlanLimit
  # alert: Max for everyone, unless the second map names another plan.
  client_plans = merge(
    { for c in local.clients : c => "max" },
    {}, # e.g. { emo = "pro" }
  )
  # The models the config-held Claude key serves. A `models` list REPLACES
  # CLIProxyAPI's built-in Claude catalogue for that key, so it names every
  # model the catalogue had (v8.1.34). A model goes on this list only once the
  # Agent subscription answers it: Claude Code and claude-agent-service
  # resolve a bare "opus" or "sonnet" to the newest model the Pool lists, so a
  # listed model that fails upstream breaks every caller of that alias, and a
  # request for an unlisted model fails at the Pool with "unknown provider".
  claude_models = [for m in [
    "claude-fable-5-2", "claude-fable-5-1", "claude-fable-5",
    "claude-opus-5-5", "claude-opus-5", "claude-opus-4-8", "claude-opus-4-7",
    "claude-opus-4-6", "claude-opus-4-5-20251101", "claude-opus-4-1-20250805",
    "claude-opus-4-20250514",
    "claude-sonnet-5-5", "claude-sonnet-5", "claude-sonnet-4-6",
    "claude-sonnet-4-5-20250929", "claude-sonnet-4-20250514",
    "claude-3-7-sonnet-20250219",
    "claude-haiku-5-5", "claude-haiku-4-5-20251001", "claude-3-5-haiku-20241022",
  ] : { name = m }]
  # Released models the Agent subscription does not answer yet. The daily
  # model-watch CronJob asks Anthropic for each one with the Pool's setup
  # token; AgentPoolModelAvailable fires once one answers. Then move it to
  # claude_models (a model the image's catalogue does not know needs its own
  # entry: name, "display-name" and, for the 5.6 models, thinking =
  # { "dynamic-allowed" = true, levels = ["low", "medium", "high", "xhigh",
  # "max"] }) and drop it here.
  watch_models = ["claude-opus-5-6", "claude-sonnet-5-6"]
  config = yamlencode({
    "config-version" = 8
    server = {
      port = 8317
      # ops.drain: running requests get 60 s on SIGTERM.
      "shutdown-timeout" = 60
    }
    management = {
      # Traefik and the collector reach it over the pod network, never
      # localhost. The management key is the gate; the panel host adds Authentik.
      "allow-remote"              = true
      "secret-key"                = "{{ .management_key }}"
      "disable-auto-update-panel" = true
    }
    access = {
      "api-keys" = [for c in local.clients : "{{ .client_key_${replace(c, "-", "_")} }}"]
    }
    routing = {
      # route.fill-first, route.affinity, route.rebind-on-quota
      strategy                     = "fill-first"
      "session-affinity"           = true
      "session-affinity-ttl"       = "1h"
      "session-affinity-subagents" = true
      "session-affinity-rebind-on" = "quota"
      cooldown = {
        # With one Agent subscription per vendor, the default 60 s cooldown
        # after a single 5xx would refuse every client for a minute. Quota
        # refusals (429 with a reset time) still cool down until the reset.
        "transient-error-cooldown-seconds" = -1
      }
    }
    requests = {
      # Claude Code reads the anthropic-ratelimit-* headers for its own limit
      # warnings; without this they stop at the Pool.
      "passthrough-headers" = true
    }
    upstream = {
      claude = {
        "header-defaults" = {
          # T3 Code's claudeAgent is Claude Code; pass it through uncloaked.
          "native-entrypoints" = ["t3-code"]
        }
      }
    }
    oauth = {
      "auth-dir" = "/data/auths"
    }
    observability = {
      usage = {
        "usage-statistics-enabled"            = true
        "redis-usage-queue-retention-seconds" = 3600
      }
    }
    # sub.phase1-claude: a setup-token minted only for the Pool.
    "api-keys" = {
      claude = [{
        name   = "claude-setup-token-pool"
        keys   = [{ "api-key" = "{{ .claude_setup_token }}" }]
        models = local.claude_models
      }]
    }
  })
}

resource "kubernetes_namespace" "agent_pool" {
  metadata {
    name = local.namespace
    # group.agent-gateway (spec 007): never held by the Cold-start
    # controller, so an agent that watches a Cold start reaches its model
    # through this Pool.
    labels = merge({
      tier = local.tiers.cluster
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# config.yaml with the keys filled in, plus the keys the sidecar and the backup
# job need. Vault secret/agent-pool: claude_setup_token, management_key,
# client_key_<name>. secret/claude-sessions: pool_writer_password.
resource "kubernetes_manifest" "config_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "agent-pool-config"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name = "agent-pool-config"
        template = {
          engineVersion = "v2"
          data = {
            "config.yaml"        = local.config
            "management_key"     = "{{ .management_key }}"
            "ch_writer_password" = "{{ .pool_writer_password }}"
          }
        }
      }
      dataFrom = [{ extract = { key = "agent-pool" } }]
      data = [{
        secretKey = "pool_writer_password"
        remoteRef = { key = "claude-sessions", property = "pool_writer_password" }
      }]
    }
  }
  depends_on = [kubernetes_namespace.agent_pool]
}

# The last backup of the stored sign-ins, for restore onto an empty volume.
resource "kubernetes_manifest" "auths_backup_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "agent-pool-auths"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target          = { name = "agent-pool-auths" }
      dataFrom        = [{ extract = { key = "agent-pool-auths" } }]
    }
  }
  depends_on = [kubernetes_namespace.agent_pool]
}

# Sign-in files and CLIProxyAPI's bbolt store: one writer, encrypted.
resource "kubernetes_persistent_volume_claim" "data" {
  wait_until_bound = false
  metadata {
    name      = "agent-pool-data-encrypted"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
  }
  spec {
    access_modes       = ["ReadWriteOnce"]
    storage_class_name = "proxmox-lvm-encrypted"
    resources {
      requests = {
        storage = "1Gi"
      }
    }
  }
}

resource "kubernetes_config_map" "scripts" {
  metadata {
    name      = "agent-pool-scripts"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
  }
  data = {
    "collector.py"   = file("${path.module}/files/collector.py")
    "pool_auths.py"  = file("${path.module}/files/pool_auths.py")
    "model_watch.py" = file("${path.module}/files/model_watch.py")
  }
}

# sub.backup: hourly, so a Codex sign-in, whose refresh token rotates, is
# never far behind. A Loop (ADR-0069, docs/agents/loops.md) in the Pool's own
# pod; the pod runs as the agent-pool-backup service account, which the Vault
# role agent-pool-backup (stacks/vault/agent_pool.tf) binds.
module "loop" {
  source = "../../modules/kubernetes/loop"
  tasks = {
    auths-backup = {
      schedule = "17 * * * *"
      command  = "python3 /scripts/pool_auths.py backup"
    }
  }
}

resource "kubernetes_deployment" "pool" {
  metadata {
    name      = "agent-pool"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
    labels = {
      app  = "agent-pool"
      tier = local.tiers.cluster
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
        app = "agent-pool"
      }
    }
    template {
      metadata {
        labels = {
          app = "agent-pool"
        }
        # The collector's counters (limits.metrics), scraped by the
        # kubernetes-pods job.
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "9108"
          "prometheus.io/path"   = "/metrics"
        }
      }
      spec {
        priority_class_name  = local.rg.class
        service_account_name = kubernetes_service_account.backup.metadata[0].name
        image_pull_secrets {
          name = module.loop.image_pull_secret
        }
        # ops.drain: 60 s for running requests, then the sidecar.
        termination_grace_period_seconds = 75
        init_container {
          name  = "prepare"
          image = local.python
          command = ["/bin/sh", "-c", <<-EOT
            set -e
            mkdir -p /data/auths
            # pool.client-key-required: CLIProxyAPI lets every request through
            # when access.api-keys is empty, so refuse to start without all keys.
            n=$(grep -c -E '^ +- "pool-[a-z0-9-]+-[0-9a-f]{40}"$' /config/config.yaml || true)
            if [ "$n" != "${length(local.clients)}" ]; then echo "config has $n Client keys, want ${length(local.clients)}" >&2; exit 1; fi
            cp /config/config.yaml /data/config.yaml
            chmod 600 /data/config.yaml
            python3 /scripts/pool_auths.py restore /data/auths
          EOT
          ]
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          volume_mount {
            name       = "config"
            mount_path = "/config"
            read_only  = true
          }
          volume_mount {
            name       = "auths-backup"
            mount_path = "/restore"
            read_only  = true
          }
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "64Mi" }
          }
        }
        init_container {
          name  = module.loop.init.name
          image = module.loop.init.image
          args  = module.loop.init.args
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
          }
        }
        container {
          name    = "cli-proxy-api"
          image   = local.image
          command = ["/CLIProxyAPI/CLIProxyAPI", "-config", "/data/config.yaml"]
          env {
            name  = "TZ"
            value = "UTC"
          }
          port {
            name           = "http"
            container_port = 8317
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8317
            }
            initial_delay_seconds = 10
            period_seconds        = 20
            timeout_seconds       = 5
            failure_threshold     = 6
          }
          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8317
            }
            period_seconds    = 5
            timeout_seconds   = 3
            failure_threshold = 2
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
          resources {
            requests = { cpu = "100m", memory = "256Mi" }
            limits   = { memory = "1Gi" }
          }
        }
        container {
          name    = "usage-collector"
          image   = local.python
          command = ["python3", "-u", "/scripts/collector.py"]
          env {
            name  = "POOL_URL"
            value = "http://127.0.0.1:8317"
          }
          env {
            name  = "CH_URL"
            value = "http://clickhouse.claude-sessions.svc.cluster.local:8123"
          }
          env {
            name  = "CH_USER"
            value = "pool_writer"
          }
          # One insert a minute, the slowest usage.table allows. Every insert
          # is a ClickHouse part that is merged straight into the month's
          # part; at the code's 15 s default that rewrote about 1 MB four
          # times a minute on the R730's SAS disk.
          env {
            name  = "INTERVAL_SECONDS"
            value = "60"
          }
          env {
            name  = "METRICS_PORT"
            value = "9108"
          }
          env {
            name  = "PLANS_JSON"
            value = jsonencode(local.plans)
          }
          env {
            name  = "CLIENT_PLANS_JSON"
            value = jsonencode(local.client_plans)
          }
          port {
            name           = "metrics"
            container_port = 9108
          }
          env {
            name = "CH_PASSWORD"
            value_from {
              secret_key_ref {
                name = "agent-pool-config"
                key  = "ch_writer_password"
              }
            }
          }
          env {
            name = "MANAGEMENT_KEY"
            value_from {
              secret_key_ref {
                name = "agent-pool-config"
                key  = "management_key"
              }
            }
          }
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "256Mi" }
          }
        }
        container {
          name    = module.loop.container_name
          image   = local.python
          command = module.loop.command
          port {
            name           = module.loop.port.name
            container_port = module.loop.port.number
          }
          env {
            name  = "POOL_URL"
            value = "http://127.0.0.1:8317"
          }
          env {
            name  = "VAULT_ADDR"
            value = "http://vault-active.vault.svc.cluster.local:8200"
          }
          env {
            name = "MANAGEMENT_KEY"
            value_from {
              secret_key_ref {
                name = "agent-pool-config"
                key  = "management_key"
              }
            }
          }
          volume_mount {
            name       = module.loop.volume
            mount_path = module.loop.mount_path
            read_only  = true
          }
          volume_mount {
            name       = "scripts"
            mount_path = "/scripts"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "48Mi" }
            limits   = { memory = "144Mi" }
          }
        }
        volume {
          name = module.loop.volume
          empty_dir {}
        }
        volume {
          name = "data"
          persistent_volume_claim {
            claim_name = kubernetes_persistent_volume_claim.data.metadata[0].name
          }
        }
        volume {
          name = "config"
          secret {
            secret_name = "agent-pool-config"
            items {
              key  = "config.yaml"
              path = "config.yaml"
            }
          }
        }
        volume {
          name = "auths-backup"
          secret {
            secret_name = "agent-pool-auths"
            optional    = true
          }
        }
        volume {
          name = "scripts"
          config_map {
            name = kubernetes_config_map.scripts.metadata[0].name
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
  depends_on = [kubernetes_manifest.config_secret, kubernetes_manifest.auths_backup_secret]
}

resource "kubernetes_service" "pool" {
  metadata {
    name      = "agent-pool"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
    labels = {
      app = "agent-pool"
    }
    # ops.health-alert: internal-monitor-sync makes "[Internal] agent-pool".
    annotations = {
      "uptime.viktorbarzin.me/internal-monitor"      = "true"
      "uptime.viktorbarzin.me/internal-monitor-name" = "agent-pool"
      "uptime.viktorbarzin.me/internal-monitor-path" = "/healthz"
    }
  }
  spec {
    selector = {
      app = "agent-pool"
    }
    port {
      name        = "http"
      port        = 8317
      target_port = 8317
    }
  }
}

# ai.viktorbarzin.me (net.one-host) is the Pool's one host: the model API on
# /v1 and /healthz with no SSO, and the admin panel on every other path behind
# Authentik. Traefik picks the longer path, so /v1 never reaches the panel's
# router. The agent-pool and agent-pool-admin hosts below are the old names,
# kept so a client still holding them keeps working.

# The model API for the devvm (net.internal). Only the model routes and
# /healthz: the management API is not on this host. Clients are CLIs, not
# browsers, so no SSO; the Client key is the gate.
module "ingress_ai" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the clients are CLIs and pods with no SSO cookie; the Client
  # key gates every model request and allow_local_access_only keeps it on the LAN and VPN.
  auth                    = "none"
  namespace               = kubernetes_namespace.agent_pool.metadata[0].name
  name                    = "ai"
  service_name            = kubernetes_service.pool.metadata[0].name
  port                    = 8317
  ingress_path            = ["/v1", "/healthz"]
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "internal"
  external_monitor        = false
  skip_default_rate_limit = true
  homepage_enabled        = false
}

# The admin page (admin.sso): Authentik in front, the management key
# inside. "/" opens the panel; CLIProxyAPI serves it at /management.html and
# its API under /v0 and /v8/management. The DNS record comes from ingress_ai.
module "ingress_ai_admin" {
  source                  = "../../modules/kubernetes/ingress_factory"
  auth                    = "required"
  namespace               = kubernetes_namespace.agent_pool.metadata[0].name
  name                    = "ai-admin"
  full_host               = "ai.viktorbarzin.me"
  service_name            = kubernetes_service.pool.metadata[0].name
  port                    = 8317
  ingress_path            = ["/"]
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "none"
  external_monitor        = false
  skip_default_rate_limit = true
  extra_middlewares       = ["${kubernetes_namespace.agent_pool.metadata[0].name}-ai-root-to-panel@kubernetescrd"]
  extra_annotations = {
    "gethomepage.dev/name"        = "Agent pool"
    "gethomepage.dev/description" = "Agent pool: CLIProxyAPI in front of every AI agent, and its admin panel (LAN only)"
  }
  depends_on = [kubernetes_manifest.ai_root_to_panel]
}

resource "kubernetes_manifest" "ai_root_to_panel" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "ai-root-to-panel"
      namespace = kubernetes_namespace.agent_pool.metadata[0].name
    }
    spec = {
      redirectRegex = {
        regex       = "^https://ai\\.viktorbarzin\\.me/?$"
        replacement = "https://ai.viktorbarzin.me/management.html"
      }
    }
  }
}

# Old API host, kept for clients that still hold it.
module "ingress_api" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the clients are CLIs and pods, not browsers, so there is no
  # SSO cookie. The Client key gates every model request (pool.client-key-required),
  # and allow_local_access_only limits it to the LAN and VPN.
  auth                    = "none"
  namespace               = kubernetes_namespace.agent_pool.metadata[0].name
  name                    = "agent-pool"
  service_name            = kubernetes_service.pool.metadata[0].name
  port                    = 8317
  ingress_path            = ["/v1", "/healthz"]
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "internal"
  external_monitor        = false
  # Every agent request goes through here; the default limit is sized for browsers.
  skip_default_rate_limit = true
  homepage_enabled        = false
}

# Old admin host, kept for bookmarks.
module "ingress_admin" {
  source                  = "../../modules/kubernetes/ingress_factory"
  auth                    = "required"
  namespace               = kubernetes_namespace.agent_pool.metadata[0].name
  name                    = "agent-pool-admin"
  service_name            = kubernetes_service.pool.metadata[0].name
  port                    = 8317
  ingress_path            = ["/management.html", "/v8/management", "/v0/management"]
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "internal"
  external_monitor        = false
  skip_default_rate_limit = true
  homepage_enabled        = false
}

# The Pool pod's service account: the Loop's auths-backup logs in to Vault
# with it (role agent-pool-backup, stacks/vault/agent_pool.tf).
resource "kubernetes_service_account" "backup" {
  metadata {
    name      = "agent-pool-backup"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
  }
}

# The setup token alone, for the model-watch job. A secret of its own keeps the
# Pool's config secret, and so the Pool pod, untouched.
resource "kubernetes_manifest" "model_watch_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "agent-pool-model-watch"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target          = { name = "agent-pool-model-watch" }
      data = [{
        secretKey = "claude_setup_token"
        remoteRef = { key = "agent-pool", property = "claude_setup_token" }
      }]
    }
  }
  depends_on = [kubernetes_namespace.agent_pool]
}

# Daily: one 1-token request per local.watch_models model, straight to
# Anthropic with the Pool's setup token (files/model_watch.py). Pushes
# agent_pool_model_available; AgentPoolModelAvailable fires once one answers.
resource "kubernetes_cron_job_v1" "model_watch" {
  metadata {
    name      = "agent-pool-model-watch"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
  }
  spec {
    concurrency_policy            = "Forbid"
    schedule                      = "40 7 * * *"
    starting_deadline_seconds     = 3600
    successful_jobs_history_limit = 1
    failed_jobs_history_limit     = 3
    job_template {
      metadata {}
      spec {
        backoff_limit = 0
        template {
          metadata {}
          spec {
            priority_class_name = local.rg.class
            restart_policy      = "Never"
            container {
              name    = "model-watch"
              image   = local.python
              command = ["python3", "/scripts/model_watch.py"]
              env {
                name  = "WATCH_MODELS"
                value = join(" ", local.watch_models)
              }
              env {
                name  = "PUSHGATEWAY_URL"
                value = "http://prometheus-prometheus-pushgateway.monitoring:9091"
              }
              env {
                name = "CLAUDE_SETUP_TOKEN"
                value_from {
                  secret_key_ref {
                    name = "agent-pool-model-watch"
                    key  = "claude_setup_token"
                  }
                }
              }
              volume_mount {
                name       = "scripts"
                mount_path = "/scripts"
                read_only  = true
              }
              resources {
                requests = { cpu = "10m", memory = "32Mi" }
                limits   = { memory = "64Mi" }
              }
            }
            volume {
              name = "scripts"
              config_map {
                name = kubernetes_config_map.scripts.metadata[0].name
              }
            }
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].job_template[0].spec[0].template[0].spec[0].dns_config, # KYVERNO_LIFECYCLE_V1
    ]
  }
  depends_on = [kubernetes_manifest.model_watch_secret]
}

# The fence around port 8317, which serves the model API, the management API
# and the usage queue alike. Traefik carries the devvm and the admin host;
# the rest are the in-cluster clients and the health monitor. Any other pod, including Cloud projects, is refused before
# the management key is even asked for.
resource "kubernetes_network_policy_v1" "pool_ingress" {
  metadata {
    name      = "agent-pool-ingress"
    namespace = kubernetes_namespace.agent_pool.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = { app = "agent-pool" }
    }
    policy_types = ["Ingress"]
    ingress {
      ports {
        port     = 8317
        protocol = "TCP"
      }
      dynamic "from" {
        for_each = toset(["traefik", "uptime-kuma", "claude-agent", "t3-afk", "trading-bot", "orchestrator-sandbox"])
        content {
          namespace_selector {
            match_labels = { "kubernetes.io/metadata.name" = from.value }
          }
        }
      }
    }
    # The collector's /metrics (counters and plan limits, no keys) and the
    # Loop's supercronic metrics.
    ingress {
      ports {
        port     = 9108
        protocol = "TCP"
      }
      ports {
        port     = module.loop.port.number
        protocol = "TCP"
      }
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "monitoring" }
        }
      }
    }
  }
}
