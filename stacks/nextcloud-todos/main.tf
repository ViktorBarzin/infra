variable "image_tag" {
  type        = string
  default     = "latest"
  description = "nextcloud-todos image tag. Use 8-char git SHA in CI."
}

variable "postgresql_host" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

locals {
  namespace = "nextcloud-todos"
  # ADR-0002 (infra#18): built on GHA from the public GitHub mirror, pushed to
  # ghcr (public package — anonymous pulls). Running tag is managed by the
  # Woodpecker deploy (kubectl set image); both image refs below are
  # ignore_changes'd, so this base only matters on (re)create.
  image = "ghcr.io/viktorbarzin/nextcloud-todos:${var.image_tag}"
  labels = {
    app = "nextcloud-todos"
  }
}

locals { rg = local.restart_groups.nice_to_have } # the one place this stack chooses its restart group

resource "kubernetes_namespace" "nextcloud_todos" {
  metadata {
    name = local.namespace
    labels = merge({
      tier              = local.tiers.aux
      "istio-injection" = "disabled"
    }, local.rg.ns_labels)
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label.
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# App secrets — seed these in Vault before applying:
#   secret/nextcloud-todos
#     webhook_bearer_token          — bearer for Nextcloud -> /nextcloud/hook and
#                                      /api/*
#     hmac_secret                   — signs the /cb approval links (sig + exp)
#     caldav_app_password           — Nextcloud `admin` app-password for CalDAV
#                                      (PROPFIND list resolution + note append)
#     nextcloud_admin_app_password  — admin app-password used by the
#                                      webhook-register null_resource below (may
#                                      reuse the CalDAV one)
#     claude_agent_token            — Bearer for claude-agent-service (Tier-2)
#     telegram_bot_token            — read by nothing since OpenClaw (its
#     viktor_chat_id                  Telegram plugin) was retired on 2026-12-28
#
# Schema in CNPG: `nextcloud_todos` (alembic creates tables on first migrate).
# DB user: created in dbaas (null_resource.pg_nextcloud_todos_db); password
# managed via the Vault database engine — see static-creds/pg-nextcloud-todos.
resource "kubernetes_manifest" "external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "nextcloud-todos-secrets"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "nextcloud-todos-secrets"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
        }
      }
      data = [
        { secretKey = "WEBHOOK_BEARER_TOKEN", remoteRef = { key = "nextcloud-todos", property = "webhook_bearer_token" } },
        { secretKey = "HMAC_SECRET", remoteRef = { key = "nextcloud-todos", property = "hmac_secret" } },
        { secretKey = "CALDAV_APP_PASSWORD", remoteRef = { key = "nextcloud-todos", property = "caldav_app_password" } },
        { secretKey = "CLAUDE_AGENT_TOKEN", remoteRef = { key = "nextcloud-todos", property = "claude_agent_token" } },
      ]
    }
  }
  depends_on = [kubernetes_namespace.nextcloud_todos]
}

# DB credentials from Vault database engine (7-day rotation).
# Builds the asyncpg DSN consumed by the FastAPI app as DB_CONNECTION_STRING.
# Pre-req in dbaas: CNPG cluster has DB `nextcloud_todos`, role
# `nextcloud_todos`, and Vault role `static-creds/pg-nextcloud-todos`.
resource "kubernetes_manifest" "db_external_secret" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "nextcloud-todos-db-creds"
      namespace = local.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "nextcloud-todos-db-creds"
        template = {
          metadata = {
            annotations = {
              "reloader.stakater.com/match" = "true"
            }
          }
          data = {
            DB_CONNECTION_STRING = "postgresql+asyncpg://nextcloud_todos:{{ .password }}@${var.postgresql_host}:5432/nextcloud_todos"
            DB_PASSWORD          = "{{ .password }}"
          }
        }
      }
      data = [{
        secretKey = "password"
        remoteRef = {
          key      = "static-creds/pg-nextcloud-todos"
          property = "password"
        }
      }]
    }
  }
  depends_on = [kubernetes_namespace.nextcloud_todos]
}

resource "kubernetes_deployment" "nextcloud_todos" {
  metadata {
    name      = "nextcloud-todos"
    namespace = kubernetes_namespace.nextcloud_todos.metadata[0].name
    labels = merge(local.labels, {
      tier = local.tiers.aux
    })
    annotations = {
      "reloader.stakater.com/search" = "true"
    }
  }

  spec {
    # CalDAV sweep + single webhook leader; concurrency hurts both.
    replicas = 1
    strategy {
      type = "Recreate"
    }

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
      }

      spec {
        priority_class_name = local.rg.class
        image_pull_secrets {
          name = "registry-credentials"
        }

        init_container {
          name    = "alembic-migrate"
          image   = local.image
          command = ["python", "-m", "nextcloud_todos", "migrate"]

          env_from {
            secret_ref { name = "nextcloud-todos-secrets" }
          }
          env_from {
            secret_ref { name = "nextcloud-todos-db-creds" }
          }

          resources {
            requests = { cpu = "50m", memory = "256Mi" }
            limits   = { memory = "512Mi" }
          }
        }

        container {
          name  = "nextcloud-todos"
          image = local.image

          port {
            container_port = 8080
          }

          env_from {
            secret_ref { name = "nextcloud-todos-secrets" }
          }
          env_from {
            secret_ref { name = "nextcloud-todos-db-creds" }
          }

          # Nextcloud / CalDAV
          env {
            name  = "NEXTCLOUD_BASE_URL"
            value = "https://nextcloud.viktorbarzin.me"
          }
          env {
            name  = "NEXTCLOUD_USER"
            value = "admin"
          }
          env {
            name  = "LIST_ALLOWLIST"
            value = "Personal"
          }
          # Noticing lists: skipped by the classifier, routed to the ideation
          # runner (ideas appended onto the todo; learn/romance course).
          env {
            name  = "IDEATION_ALLOWLIST"
            value = "Noticing File"
          }
          # Tier-1 triage (no-tools mode), research auto-run and two-pass exec
          # all go to claude-agent-service; llama-swap is kept for paperless-ai
          # only since 2026-10-11. Sonnet, not Haiku: on a 5-todo check Haiku
          # called "find the best-reviewed headphones under 300 GBP" noise, so
          # it would have been dropped; Sonnet and the old qwen3-8b both said
          # research.
          env {
            name  = "TRIAGE_MODEL"
            value = "sonnet"
          }
          env {
            name  = "CLAUDE_AGENT_URL"
            value = "http://claude-agent-service.claude-agent.svc.cluster.local:8080"
          }
          # Public callback base URL for the Telegram inline-keyboard URL
          # buttons. Must match the ingress host below (proxied via Cloudflare).
          env {
            name  = "CALLBACK_BASE_URL"
            value = "https://nextcloud-todos.viktorbarzin.me"
          }
          # Product events and errors (telemetry.tf, infra ADR-0041). Without
          # TELEMETRY_WRITE_KEY the app sends nothing; optional=true so an image
          # without telemetry, or the Secret not yet written, changes nothing.
          env {
            name  = "TELEMETRY_HOST"
            value = "http://event-pipeline.rybbit.svc.cluster.local"
          }
          env {
            name  = "TELEMETRY_ENVIRONMENT"
            value = "production"
          }
          env {
            name  = "TELEMETRY_PERSON_ID"
            value = local.telemetry_person_id
          }
          env {
            name = "TELEMETRY_WRITE_KEY"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "write_key"
                optional = true
              }
            }
          }
          env {
            name = "SENTRY_DSN"
            value_from {
              secret_key_ref {
                name     = local.telemetry_secret
                key      = "sentry_dsn"
                optional = true
              }
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 5
            period_seconds        = 10
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = 8080
            }
            initial_delay_seconds = 30
            period_seconds        = 30
          }

          resources {
            requests = { cpu = "100m", memory = "384Mi" }
            limits   = { memory = "768Mi" }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"], # ROLLOUT_RESTART_LIFECYCLE_V1
      # Stakater Reloader stamps this on every secret-triggered restart. The
      # 2026-08-14 switch to reloadStrategy = annotations (stacks/reloader) moved
      # the marker onto this pod-template annotation on the expectation that
      # Terraform does not manage it, but it does wherever the pod template
      # declares annotations, so it planned as a removal on every run.
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].spec[0].init_container[0].image,                                     # CI_SETS_IMAGE: first-party image, deployed by its own CI
      metadata[0].annotations["kubernetes.io/change-cause"],
      metadata[0].annotations["deployment.kubernetes.io/revision"],
    ]
  }

  depends_on = [
    kubernetes_manifest.external_secret,
    kubernetes_manifest.db_external_secret,
  ]
}

resource "kubernetes_service" "nextcloud_todos" {
  metadata {
    name      = "nextcloud-todos"
    namespace = kubernetes_namespace.nextcloud_todos.metadata[0].name
    labels    = local.labels
  }

  spec {
    type     = "ClusterIP"
    selector = local.labels

    port {
      name        = "http"
      port        = 8080
      target_port = 8080
    }
  }
}

# Kyverno ClusterPolicy `sync-tls-secret` auto-clones the wildcard TLS
# secret into every namespace, so we don't need a setup_tls_secret module.

# Public ingress for the /cb/* callback endpoints driven by Telegram URL
# buttons. /nextcloud/hook, /api/* and /healthz stay internal — they're
# reached via cluster DNS by Nextcloud's webhook, API clients, and kubelet
# probes respectively.
#
# auth = "none": the /cb endpoints are gated by HMAC-signed query params
# (sig + exp) generated from HMAC_SECRET. Authentik would force a login flow
# before the GET could fire and break the one-tap approval flow.
module "ingress" {
  source = "../../modules/kubernetes/ingress_factory"
  # auth = "none": HMAC + expiry gate the /cb endpoints — Authentik would
  # force a login dance and break Telegram's one-tap UX. See hmac_links.py.
  auth             = "none"
  anti_ai_scraping = false
  dns_type         = "proxied"
  external_monitor = false
  namespace        = kubernetes_namespace.nextcloud_todos.metadata[0].name
  name             = "nextcloud-todos"
  homepage_group   = "Automation"
  port             = 8080
  ingress_path     = ["/cb"]
  tls_secret_name  = var.tls_secret_name
  extra_annotations = {
    "gethomepage.dev/description" = "Nextcloud task automation"
    "gethomepage.dev/icon"        = "nextcloud.png"
  }
}

# =============================================================================
# Nextcloud webhook registration (Task 4.5)
# =============================================================================
# Registers the two Calendar VTODO events (create + update) against the
# Nextcloud `webhook_listeners` OCS API so Nextcloud POSTs to this service
# whenever a task on the Personal list changes. Points at the INTERNAL svc
# URL (Nextcloud calls it from inside the cluster). Idempotent: GETs the
# existing webhooks first and skips registration of any event already
# targeting the svc URL (the OCS API has no upsert — a blind re-POST creates
# duplicates). Re-runs when the hook URL or webhook_version changes.
#
# Auth: admin app-password (Nextcloud admin) for the OCS call itself; the
# registered webhook then carries `Authorization: Bearer <webhook token>`
# (authMethod=header) so Nextcloud authenticates to THIS service on delivery.
# Both values come from Vault through an ephemeral read, which a provisioner
# may use and no state or plan holds (ADR-0046). So the trigger cannot hash
# the bearer token: after a token rotation, bump webhook_version to register
# again (the script skips an event that already targets the svc URL, so delete
# the old webhook in Nextcloud first).
ephemeral "vault_kv_secret_v2" "nextcloud_todos" {
  mount = "secret"
  name  = "nextcloud-todos"
}

resource "null_resource" "register_webhooks" {
  depends_on = [module.ingress]

  triggers = {
    hook_url        = "http://nextcloud-todos.nextcloud-todos.svc.cluster.local:8080/nextcloud/hook"
    webhook_version = 1
  }

  provisioner "local-exec" {
    environment = {
      NC_ADMIN_APP_PW      = ephemeral.vault_kv_secret_v2.nextcloud_todos.data["nextcloud_admin_app_password"]
      WEBHOOK_BEARER_TOKEN = ephemeral.vault_kv_secret_v2.nextcloud_todos.data["webhook_bearer_token"]
    }
    command = <<-EOT
      set -eu
      NC="https://nextcloud.viktorbarzin.me/ocs/v2.php/apps/webhook_listeners/api/v1/webhooks"
      HOOK_URL="http://nextcloud-todos.nextcloud-todos.svc.cluster.local:8080/nextcloud/hook"

      # Idempotency: list existing webhooks and skip any event already
      # pointing at our svc URL. The OCS API has no upsert; re-POSTing the
      # same listener silently creates a duplicate, so we gate on a match.
      EXISTING=$(curl -fsS -H "OCS-APIRequest: true" -H "Accept: application/json" \
        -u "admin:$${NC_ADMIN_APP_PW}" "$${NC}")

      # ONLY the Created event — the agent is purely reactive to newly-created
      # todos. Registering Updated re-fired the pipeline on every edit (incl.
      # the agent's own note-append) and re-processed completed/edited todos.
      for EV in CalendarObjectCreatedEvent; do
        # The event class is a PHP namespace: OCP\Calendar\Events\<EV>. In the
        # JSON body each backslash must be doubled (valid JSON escape), so the
        # shell var holds "\\" per separator -> the heredoc source needs four
        # backslashes per separator (TF heredoc passes them through literally,
        # bash double-quotes then halve them to "\\").
        FULL_EVENT="OCP\\\\Calendar\\\\Events\\\\$${EV}"
        # Match on both the uri and the event short-name within the JSON blob
        # — grep with fixed strings to avoid regex pitfalls. Nextcloud's JSON
        # writes each / in the uri as \/, so match that form too.
        HOOK_URL_JSON=$(printf %s "$${HOOK_URL}" | sed 's#/#\\/#g')
        if echo "$${EXISTING}" | grep -F -e "$${HOOK_URL}" -e "$${HOOK_URL_JSON}" | grep -qF "$${EV}"; then
          echo "webhook for $${EV} already registered -> skipping"
          continue
        fi
        echo "registering webhook for $${EV} ..."
        curl -fsS -X POST -H "OCS-APIRequest: true" -H "Content-Type: application/json" \
          -u "admin:$${NC_ADMIN_APP_PW}" "$${NC}" \
          -d "{\"httpMethod\":\"POST\",
               \"uri\":\"$${HOOK_URL}\",
               \"event\":\"$${FULL_EVENT}\",
               \"authMethod\":\"header\",
               \"authData\":{\"Authorization\":\"Bearer $${WEBHOOK_BEARER_TOKEN}\"}}"
        echo
      done
      echo "webhook registration complete"
    EOT
  }
}
