# Langfuse: the Session viewer, a web page for reading agent sessions turn by
# turn (spec 006, ADR-0057, docs/architecture/session-viewer.md).
#
#   browser --> langfuse.viktorbarzin.me --Authentik forward auth--> langfuse-web
#               (/api/public refused there by the deny route below)
#   devvm recorders --> langfuse-ingest.viktorbarzin.me/api/public (LAN only)
#   in-cluster agents --> http://langfuse-web.langfuse.svc.cluster.local:3000
#
#   langfuse-web / langfuse-worker (Helm chart, values.yaml)
#     --> Postgres  langfuse on the shared CNPG cluster (role pg-langfuse)
#     --> ClickHouse langfuse on the Session store's server (stacks/claude-sessions)
#     --> Valkey    langfuse-valkey, below
#     --> Garage    bucket langfuse (stacks/garage), the event queue
#
# Langfuse's ClickHouse data is in the claude-sessions backup chain since
# 2026-12-26 (store.backed-up, ADR-0063); the backfill rebuilds only the
# sessions the Session store holds. Its Postgres database (users, organisations,
# project keys, settings) is in the nightly per-database dump.

variable "tls_secret_name" {
  type      = string
  sensitive = true
}
variable "postgresql_host" { type = string }

locals {
  namespace = "langfuse"
  # The namespace's restart group, chosen once: its label and the pods'
  # PriorityClass (ADR-0066).
  rg   = local.restart_groups.nice_to_have
  host = "langfuse.viktorbarzin.me"

  # One version for the web and the worker image; they ship together.
  # Its ClickHouse migrations only go forward: after a reverted bump, undo the
  # newer ones by hand (docs/runbooks/session-viewer.md, "Upgrade").
  # renovate: datasource=docker depName=langfuse/langfuse
  langfuse_tag = "4.107.0"
  valkey_image = "docker.io/valkey/valkey:8.1.13-alpine"

  # The chart names its web Service <release>-web.
  web_service = "langfuse-web"
  web_port    = 3000

  oidc_client_id = "langfuse"
  oidc_secret    = "langfuse-oidc"

  app_secret        = "langfuse-secrets"
  init_keys_secret  = "langfuse-init-keys"
  db_secret         = "langfuse-db-creds"
  clickhouse_secret = "langfuse-clickhouse"
  bucket_secret     = "langfuse-bucket"

  valkey_labels = { app = "langfuse-valkey" }
}

resource "kubernetes_namespace" "langfuse" {
  metadata {
    name = local.namespace
    labels = merge({
      tier = local.tiers.aux
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label on every namespace
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Kyverno ClusterPolicy `sync-tls-secret` clones the wildcard TLS secret into
# every namespace, so there is no setup_tls_secret module here.

# Salt, encryption key, NextAuth secret and the init user's password, generated
# into Vault secret/generated/langfuse/app (ADR-0046). Never bump wo_version:
# it rotates every key of the path, and a new salt or encryption key breaks
# every API key and every encrypted column.
module "app_secrets" {
  source = "../../modules/vault/generated_secret"
  path   = "generated/langfuse/app"
  keys = {
    salt            = { length = 48 }
    nextauth_secret = { length = 48 }
    # 64 hex characters (256 bits), the format Langfuse requires: digits plus
    # a-f as the "special" set.
    encryption_key     = { length = 64, upper = false, lower = false, numeric = true, special = true, override_special = "abcdef" }
    init_user_password = { length = 48 }
  }
  wo_version = 1
  external_secret = {
    namespace   = kubernetes_namespace.langfuse.metadata[0].name
    name        = local.app_secret
    annotations = { "reloader.stakater.com/match" = "true" }
  }
}

# wizard's headless-init project keys (LANGFUSE_INIT_PROJECT_*), written to
# Vault secret/generated/langfuse/init-keys with their pk-lf- and sk-lf-
# prefixes, so the value in Vault is the key a recorder sends. Not
# modules/vault/generated_secret: the module cannot add a prefix. The devvm
# provisioner reads every organisation's keys from secret/langfuse
# (public_key_<org>, secret_key_<org>), which Viktor writes; for wizard he
# copies these two values there once (docs/architecture/session-viewer.md).
# Leave init_keys_version at 1: Langfuse creates the keys on its first start,
# and a new pair would leave the copies in secret/langfuse stale.
locals {
  init_keys_version = 1
}

ephemeral "random_bytes" "init_public_key" {
  length = 16
}

ephemeral "random_bytes" "init_secret_key" {
  length = 32
}

resource "vault_kv_secret_v2" "init_keys" {
  mount = "secret"
  name  = "generated/langfuse/init-keys"
  data_json_wo = jsonencode({
    public_key = "pk-lf-${ephemeral.random_bytes.init_public_key.hex}"
    secret_key = "sk-lf-${ephemeral.random_bytes.init_secret_key.hex}"
  })
  data_json_wo_version = local.init_keys_version
  disable_read         = true
}

resource "kubernetes_manifest" "init_keys" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.init_keys_secret
      namespace = kubernetes_namespace.langfuse.metadata[0].name
      annotations = {
        "force-sync" = tostring(local.init_keys_version)
      }
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name           = local.init_keys_secret
        creationPolicy = "Owner"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          mergePolicy   = "Merge"
        }
      }
      dataFrom = [
        { extract = { key = vault_kv_secret_v2.init_keys.name } },
      ]
    }
  }
}

# Database credentials from the Vault static role pg-langfuse
# (stacks/vault app_db_roles.tf), rotated weekly in its Tuesday slot. The chart
# reads `password` as DATABASE_PASSWORD at start, so the Secret carries the
# Reloader match annotation and the db-rotation-watcher force-syncs it.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.db_secret
      namespace = kubernetes_namespace.langfuse.metadata[0].name
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = local.db_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-langfuse"
          property = "password"
        }
      }]
    }
  }
}

# The langfuse ClickHouse user's password. stacks/claude-sessions owns the
# path (module langfuse_clickhouse there, secret/generated/langfuse/clickhouse);
# this copies it for CLICKHOUSE_PASSWORD. A rotation there restarts Langfuse
# here through Reloader.
resource "kubernetes_manifest" "clickhouse_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.clickhouse_secret
      namespace = kubernetes_namespace.langfuse.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name = local.clickhouse_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "generated/langfuse/clickhouse"
          property = "password"
        }
      }]
    }
  }
}

# Garage bucket `langfuse` (stacks/garage local.app_buckets): the event queue
# Langfuse writes each ingested batch to before the worker processes it.
# stacks/garage writes the S3 settings to Vault secret/garage-apps/langfuse
# and admits this namespace to S3 on 3900 (its NetworkPolicy lists every
# app_buckets namespace).
resource "kubernetes_manifest" "bucket_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = local.bucket_secret
      namespace = kubernetes_namespace.langfuse.metadata[0].name
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef  = { name = "vault-kv", kind = "ClusterSecretStore" }
      target = {
        name = local.bucket_secret
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        for name in ["S3_ACCESS_KEY_ID", "S3_SECRET_ACCESS_KEY"] : {
          secretKey = name
          remoteRef = { key = "garage-apps/langfuse", property = name }
        }
      ]
    }
  }
}

# Valkey for Langfuse's queues and cache. Not the shared Redis: that one runs
# volatile-lru, and Langfuse needs noeviction, or queued jobs are dropped under
# memory pressure. No persistence: a restart loses the jobs in flight, whose
# events are still in the bucket; the Session store keeps every devvm session,
# and the backfill can send them again.
resource "kubernetes_deployment" "valkey" {
  metadata {
    name      = "langfuse-valkey"
    namespace = kubernetes_namespace.langfuse.metadata[0].name
    labels = merge(local.valkey_labels, {
      tier = local.tiers.aux
    })
  }
  spec {
    replicas = 1
    strategy {
      type = "Recreate"
    }
    selector {
      match_labels = local.valkey_labels
    }
    template {
      metadata {
        labels = local.valkey_labels
      }
      spec {
        priority_class_name = local.rg.class
        security_context {
          run_as_user     = 999
          run_as_group    = 999
          run_as_non_root = true
        }
        container {
          name  = "valkey"
          image = local.valkey_image
          args = [
            "valkey-server",
            "--maxmemory", "256mb",
            "--maxmemory-policy", "noeviction",
            "--save", "",
            "--appendonly", "no",
          ]
          port {
            name           = "redis"
            container_port = 6379
          }
          readiness_probe {
            exec {
              command = ["valkey-cli", "ping"]
            }
            period_seconds  = 10
            timeout_seconds = 2
          }
          liveness_probe {
            tcp_socket {
              port = 6379
            }
            initial_delay_seconds = 10
            period_seconds        = 30
          }
          # maxmemory 256mb plus the server's own overhead.
          resources {
            requests = {
              cpu    = "20m"
              memory = "64Mi"
            }
            limits = {
              memory = "384Mi"
            }
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }
        volume {
          name = "data"
          empty_dir {}
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].spec[0].dns_config,                                           # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
    ]
  }
}

resource "kubernetes_service" "valkey" {
  metadata {
    name      = "langfuse-valkey"
    namespace = kubernetes_namespace.langfuse.metadata[0].name
    labels    = local.valkey_labels
  }
  spec {
    selector = local.valkey_labels
    port {
      name        = "redis"
      port        = 6379
      target_port = 6379
    }
  }
}

# Valkey has no password, so only this namespace's pods may reach it.
resource "kubernetes_network_policy_v1" "valkey" {
  metadata {
    name      = "langfuse-valkey"
    namespace = kubernetes_namespace.langfuse.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = local.valkey_labels
    }
    policy_types = ["Ingress"]
    ingress {
      ports {
        port     = 6379
        protocol = "TCP"
      }
      from {
        pod_selector {}
      }
    }
  }
}

resource "helm_release" "langfuse" {
  name       = "langfuse"
  namespace  = kubernetes_namespace.langfuse.metadata[0].name
  repository = "https://langfuse.github.io/langfuse-k8s"
  chart      = "langfuse"
  version    = "2.4.3"

  values = [
    templatefile("${path.module}/values.yaml", {
      host              = local.host
      langfuse_tag      = local.langfuse_tag
      oidc_client_id    = local.oidc_client_id
      oidc_secret       = module.oidc_client_secret.secret_name
      app_secret        = module.app_secrets.secret_name
      init_keys_secret  = local.init_keys_secret
      db_secret         = local.db_secret
      clickhouse_secret = local.clickhouse_secret
      bucket_secret     = local.bucket_secret
      postgresql_host   = var.postgresql_host
      valkey_host       = "${kubernetes_service.valkey.metadata[0].name}.${local.namespace}.svc.cluster.local"
      priority_class    = local.rg.class
    })
  ]

  # Longer than the web startupProbe budget (60 x 10 s), so the first start's
  # migrations are not cut short by an atomic rollback.
  timeout         = 900
  atomic          = true
  cleanup_on_fail = true

  depends_on = [
    module.app_secrets,
    module.oidc_client_secret,
    kubernetes_manifest.init_keys,
    kubernetes_manifest.db_external_secret,
    kubernetes_manifest.clickhouse_external_secret,
    kubernetes_manifest.bucket_external_secret,
    kubernetes_deployment.valkey,
  ]
}

# The UI loads many JavaScript chunks at once; the default 10/50 per-client
# limiter answers 429 to the tail on first load (as GlitchTip did, 2026-11-09).
resource "kubernetes_manifest" "rate_limit" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "langfuse-rate-limit"
      namespace = kubernetes_namespace.langfuse.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = 50
        burst   = 300
        sourceCriterion = {
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }
}

# The UI (access.ui-public, access.home-login-only). Authentik forward auth in
# front, then Langfuse's own Authentik sign-in (authentik.tf); the NextAuth
# callback /api/auth/callback/authentik passes forward auth on the session
# cookie the first login set. T3 Users also needs this host in
# stacks/authentik/forward-auth-apps.json (ADR-0031).
module "ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  auth            = "required"
  allowed_groups  = ["Home Server Admins", "T3 Users"]
  dns_type        = "proxied"
  namespace       = kubernetes_namespace.langfuse.metadata[0].name
  name            = "langfuse"
  service_name    = local.web_service
  port            = local.web_port
  tls_secret_name = var.tls_secret_name
  # real-ip first so X-Client-Prefix is set for the per-client limiter.
  skip_default_rate_limit = true
  extra_middlewares = [
    "traefik-real-ip@kubernetescrd",
    "${kubernetes_namespace.langfuse.metadata[0].name}-langfuse-rate-limit@kubernetescrd",
  ]
  extra_annotations = {
    "gethomepage.dev/enabled"      = "true"
    "gethomepage.dev/name"         = "Langfuse"
    "gethomepage.dev/description"  = "Session viewer: past Claude Code, Codex and pi sessions turn by turn"
    "gethomepage.dev/icon"         = "mdi-timeline-text"
    "gethomepage.dev/group"        = "Development & CI"
    "gethomepage.dev/pod-selector" = ""
  }
  depends_on = [kubernetes_manifest.rate_limit]
}

# The intake for the recorders (access.intake-inside-only): only the public
# API, on a host whose DNS record is the internal Traefik address, behind the
# local-only allowlist. The devvm sends here; in-cluster agents use the Service.
module "ingress_ingest" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": the recorders are CLI hooks with no SSO cookie; Langfuse's project API keys (Basic auth) gate every request, and allow_local_access_only keeps the host on the LAN and VPN.
  auth                    = "none"
  namespace               = kubernetes_namespace.langfuse.metadata[0].name
  name                    = "langfuse-ingest"
  service_name            = local.web_service
  port                    = local.web_port
  ingress_path            = ["/api/public"]
  root_domain             = "viktorbarzin.me"
  tls_secret_name         = var.tls_secret_name
  allow_local_access_only = true
  dns_type                = "internal"
  external_monitor        = false
  # Machine clients only: no AI-crawler filter, no browser-sized rate limit.
  anti_ai_scraping        = false
  skip_default_rate_limit = true
  homepage_enabled        = false
}

# The public host must not serve /api/public: Cloudflare tunnel traffic comes
# from 10/8, so an allowlist there would let the internet in. This route takes
# the path before the UI's router and refuses everyone (127.0.0.1 never reaches
# Traefik as a client). Same pattern as stacks/frigate kitchen_live_block.
resource "kubernetes_manifest" "deny_all" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "deny-all"
      namespace = kubernetes_namespace.langfuse.metadata[0].name
    }
    spec = {
      ipAllowList = {
        sourceRange = ["127.0.0.1/32"]
      }
    }
  }
}

resource "kubernetes_manifest" "public_api_block" {
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "IngressRoute"
    metadata = {
      name      = "public-api-block"
      namespace = kubernetes_namespace.langfuse.metadata[0].name
    }
    spec = {
      entryPoints = ["websecure"]
      routes = [{
        match       = "Host(`${local.host}`) && PathPrefix(`/api/public`)"
        kind        = "Rule"
        priority    = 100000
        middlewares = [{ name = "deny-all", namespace = kubernetes_namespace.langfuse.metadata[0].name }]
        services = [{
          name = local.web_service
          port = local.web_port
        }]
      }]
      tls = { secretName = var.tls_secret_name }
    }
  }
  depends_on = [kubernetes_manifest.deny_all]
}
