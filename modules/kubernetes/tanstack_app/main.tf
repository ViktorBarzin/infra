# One first-party TanStack Start app on the ADR-0001 stack (app-stack
# docs/adr/0001-default-app-stack.md): namespace, Deployment with a `migrate` init
# container, Service, ingress (auth = "app"), NetworkPolicy. The secrets are in
# secrets.tf and the Authentik application in authentik.tf. README.md has the
# env contract and the per-app checklist.
#
# The app signs people in itself, through the OAuth2 application in
# authentik.tf. It never reads X-authentik-* headers in production, and the
# ingress strips them anyway.

locals {
  namespace     = coalesce(var.namespace, var.name)
  host          = coalesce(var.host, "${var.name}.${var.root_domain}")
  vault_kv_name = coalesce(var.vault_kv_name, var.name)
  request_mode  = var.signup_mode == "request"

  db_name    = coalesce(var.database.name, replace(var.name, "-", "_"))
  db_user    = coalesce(var.database.user, local.db_name)
  vault_role = coalesce(var.database.vault_role, "pg-${var.name}")
  # No password in the URL: the app reads DATABASE_PASSWORD_FILE each time a
  # connection opens, so a Vault rotation does not break new connections.
  database_url = "postgres://${local.db_user}@${var.postgresql_host}:5432/${local.db_name}"

  # The first entry is Better Auth's baseURL and the OAuth redirect host.
  # Every entry is a trusted origin for CSRF.
  public_origins = concat(["https://${local.host}"], var.extra_public_origins)

  users_group  = coalesce(var.users_group, "${var.display_name} Users")
  admins_group = coalesce(var.admins_group, "${var.display_name} Admins")

  image  = "${var.image}:${var.image_tag}"
  labels = { app = var.name }

  app_secrets_name  = "${var.name}-secrets"
  auth_secrets_name = "${var.name}-auth"
  db_secret_name    = "${var.name}-db-creds"

  # The two Authentik token Secrets, written by ExternalSecrets (secrets.tf).
  approver_secret_name = "${var.name}-authentik-approver"
  reader_secret_name   = "${var.name}-authentik-reader"

  # Secrets read through env_from, in this order.
  env_from_secrets = concat(
    length(var.app_secret_env) > 0 ? [local.app_secrets_name] : [],
    [local.auth_secrets_name],
    local.request_mode ? [local.approver_secret_name] : [],
    [local.reader_secret_name],
  )

  group_env = var.emit_group_env ? concat(
    [
      { name = "AUTH_USERS_GROUP", value = local.users_group },
      { name = "AUTH_ADMINS_GROUP", value = local.admins_group },
    ],
    var.agents_group != null ? [{ name = "AUTH_AGENTS_GROUP", value = var.agents_group }] : [],
  ) : []

  # Emitted only when they differ from the image defaults (PORT=3000,
  # METRICS_PORT=9090, signup "request"), so an app on the defaults renders
  # exactly as tasks always has.
  setting_env = concat(
    var.http_port != 3000 ? [{ name = "PORT", value = tostring(var.http_port) }] : [],
    var.metrics_port != 9090 ? [{ name = "METRICS_PORT", value = tostring(var.metrics_port) }] : [],
    local.request_mode ? [] : [{ name = "SIGNUP_MODE", value = var.signup_mode }],
  )

  container_env = concat(
    [
      { name = "DATABASE_URL", value = local.database_url },
      { name = "DATABASE_PASSWORD_FILE", value = "/secrets/db/password" },
      { name = "NODE_ENV", value = "production" },
      { name = "PUBLIC_ORIGINS", value = join(",", local.public_origins) },
      { name = "OIDC_DISCOVERY_URL", value = "${var.authentik_url}/application/o/${authentik_application.this.slug}/.well-known/openid-configuration" },
      { name = "AUTHENTIK_API_URL", value = var.authentik_url },
    ],
    local.setting_env,
    local.group_env,
    var.extra_env,
  )
  # DEV_USER must never be set on a production pod. The app template honours
  # it only under NODE_ENV development or test, and @viktorbarzin/auth ignores
  # it whenever OIDC is configured.
}

resource "kubernetes_namespace" "this" {
  metadata {
    name = local.namespace
    labels = merge(var.namespace_labels, {
      tier              = var.tier
      "istio-injection" = "disabled"
    }, var.restart_group.ns_labels)
    annotations = var.restart_group.ns_annotations
  }
  lifecycle {
    # KYVERNO_LIFECYCLE_V1: goldilocks-vpa-auto-mode ClusterPolicy stamps this label.
    ignore_changes = [metadata[0].labels["goldilocks.fairwinds.com/vpa-update-mode"]]
  }
}

# Only when var.service_account is set. The stack binds any RBAC to it.
resource "kubernetes_service_account" "this" {
  count = var.service_account != null ? 1 : 0

  metadata {
    name      = var.service_account.name
    namespace = kubernetes_namespace.this.metadata[0].name
  }
  automount_service_account_token = var.service_account.automount_token
}

resource "kubernetes_deployment" "this" {
  # CI owns rollouts (CI_SETS_IMAGE). Waiting here would fail the first apply,
  # which runs before the first image exists, and leave the Deployment tainted;
  # the next apply would then replace it and roll back CI's image.
  wait_for_rollout = false

  metadata {
    name      = var.name
    namespace = kubernetes_namespace.this.metadata[0].name
    labels = merge(local.labels, {
      tier = var.tier
    })
    annotations = {
      # Restart on a change to any Secret read through env. <name>-db-creds is
      # left out on purpose: the app reads the password file on every new
      # connection, so the Vault rotation needs no restart.
      "secret.reloader.stakater.com/reload" = join(",", distinct(concat(local.env_from_secrets, [for e in var.secret_env : e.secret], var.error_reports ? [local.errors_secret_name] : [])))
    }
  }

  spec {
    # The realtime LISTEN connection is per pod; more replicas spend more of
    # the shared Postgres connection budget (ADR-0001).
    replicas = var.replicas
    strategy {
      type = var.strategy
      # Surge first, remove after: the pod count never drops below replicas.
      dynamic "rolling_update" {
        for_each = var.strategy == "RollingUpdate" ? [1] : []
        content {
          max_surge       = "1"
          max_unavailable = "0"
        }
      }
    }

    selector {
      match_labels = local.labels
    }

    template {
      metadata {
        labels = local.labels
      }

      spec {
        # Named here, not only by Kyverno, so a pod created while Kyverno is
        # down (every cold start) still gets its class (ADR-0066).
        priority_class_name = var.restart_group.class

        # null without var.service_account, so the pod keeps the default
        # service account and the provider default, as before.
        service_account_name            = one(kubernetes_service_account.this[*].metadata[0].name)
        automount_service_account_token = var.service_account != null ? var.service_account.automount_token : null

        # Needed only for a private ghcr image (a package pushed from a private
        # GitHub repo is private); see README "Private repositories".
        dynamic "image_pull_secrets" {
          for_each = var.image_pull_secrets
          content {
            name = image_pull_secrets.value
          }
        }

        # With more than one pod, prefer to put them on different nodes, so
        # one node going away leaves a pod serving.
        dynamic "affinity" {
          for_each = var.replicas > 1 ? [1] : []
          content {
            pod_anti_affinity {
              preferred_during_scheduling_ignored_during_execution {
                weight = 100
                pod_affinity_term {
                  topology_key = "kubernetes.io/hostname"
                  label_selector {
                    match_labels = local.labels
                  }
                }
              }
            }
          }
        }

        security_context {
          run_as_non_root = true
          run_as_user     = 10001
          run_as_group    = 10001
          fs_group        = 10001
          # With fs_group set and no policy, the kubelet re-owns every file on
          # a mounted volume at each pod start (an NFS volume with ~23k files
          # took Forgejo about an hour). Only when the app mounts volumes, so
          # apps without them render as before.
          fs_group_change_policy = length(var.volumes) > 0 ? "OnRootMismatch" : null
        }

        # Drizzle migrations from the same image. Idempotent and serialised by
        # a pg_advisory_lock, so it is safe on every pod start; an init
        # container keeps the migration tied to the image that needs it,
        # where a Job would need re-creating for every image change.
        init_container {
          name  = "migrate"
          image = local.image
          args  = ["entrypoints/migrate.js"]

          env {
            name  = "DATABASE_URL"
            value = local.database_url
          }
          env {
            name  = "DATABASE_PASSWORD_FILE"
            value = "/secrets/db/password"
          }

          volume_mount {
            name       = "db-password"
            mount_path = "/secrets/db"
            read_only  = true
          }

          resources {
            requests = var.migrate_resources.requests
            limits   = var.migrate_resources.limits
          }
        }

        container {
          name  = var.name
          image = local.image

          port {
            name           = "http"
            container_port = var.http_port
          }
          port {
            name           = "metrics"
            container_port = var.metrics_port
          }

          # <name>-secrets (app_secret_env), <name>-auth (BETTER_AUTH_SECRET,
          # OIDC_CLIENT_ID, OIDC_CLIENT_SECRET), the approver Secret
          # (AUTHENTIK_APPROVER_TOKEN, AUTHENTIK_USERS_GROUP_ID; request mode)
          # and the reader Secret (AUTHENTIK_READER_TOKEN).
          dynamic "env_from" {
            for_each = local.env_from_secrets
            content {
              secret_ref {
                name = env_from.value
              }
            }
          }

          dynamic "env" {
            for_each = local.container_env
            content {
              name  = env.value.name
              value = env.value.value
            }
          }

          # var.secret_env: single keys from Secrets the stack owns.
          dynamic "env" {
            for_each = var.secret_env
            content {
              name = env.value.name
              value_from {
                secret_key_ref {
                  name     = env.value.secret
                  key      = env.value.key
                  optional = env.value.optional
                }
              }
            }
          }

          # var.error_reports: the GlitchTip DSNs (errors.tf), optional so a
          # missing DSN never stops the pod.
          dynamic "env" {
            for_each = local.error_env
            content {
              name = env.value.name
              value_from {
                secret_key_ref {
                  name     = local.errors_secret_name
                  key      = env.value.key
                  optional = true
                }
              }
            }
          }

          volume_mount {
            name       = "db-password"
            mount_path = "/secrets/db"
            read_only  = true
          }

          dynamic "volume_mount" {
            for_each = var.volumes
            content {
              name       = volume_mount.value.name
              mount_path = volume_mount.value.mount_path
              read_only  = volume_mount.value.read_only
            }
          }
          dynamic "volume_mount" {
            for_each = var.config_map_volumes
            content {
              name       = volume_mount.value.name
              mount_path = volume_mount.value.mount_path
              read_only  = true
            }
          }

          readiness_probe {
            http_get {
              path = "/healthz"
              port = var.http_port
            }
            initial_delay_seconds = 3
            period_seconds        = 10
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = var.http_port
            }
            initial_delay_seconds = 15
            period_seconds        = 30
          }

          # A stopping pod is removed from the Service's endpoints at once, but
          # Traefik learns of it a moment later. The sleep keeps the pod
          # serving until then; SIGTERM, and the app's drain, come after it.
          dynamic "lifecycle" {
            for_each = var.pre_stop_sleep_seconds > 0 ? [1] : []
            content {
              pre_stop {
                exec {
                  command = ["/usr/local/bin/bun", "-e", "await Bun.sleep(${var.pre_stop_sleep_seconds * 1000})"]
                }
              }
            }
          }

          resources {
            requests = var.resources.requests
            limits   = var.resources.limits
          }
        }

        # Mounted as a directory (no subPath) so the kubelet refreshes the
        # file when ESO writes a rotated password.
        volume {
          name = "db-password"
          secret {
            secret_name  = local.db_secret_name
            default_mode = "0440"
            items {
              key  = "DB_PASSWORD"
              path = "password"
            }
          }
        }

        dynamic "volume" {
          for_each = var.volumes
          content {
            name = volume.value.name
            persistent_volume_claim {
              claim_name = volume.value.claim_name
            }
          }
        }
        # A directory, not subPath, so an updated ConfigMap reaches the pod.
        dynamic "volume" {
          for_each = var.config_map_volumes
          content {
            name = volume.value.name
            config_map {
              name         = volume.value.config_map
              default_mode = "0444"
              optional     = volume.value.optional
            }
          }
        }
      }
    }
  }

  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # set by `kubectl rollout restart` and the Cloud drain handoff
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].spec[0].container[0].image,                                          # CI_SETS_IMAGE: first-party image, deployed by its own CI
      spec[0].template[0].spec[0].init_container[0].image,                                     # CI_SETS_IMAGE: the migrate init container moves with the app image
    ]
  }

  depends_on = [
    kubernetes_manifest.app_secrets,
    kubernetes_manifest.db_creds,
    kubernetes_manifest.auth_secrets,
    kubernetes_manifest.error_reports,
  ]
}

# Only with var.min_available: a node drain evicts a pod only while enough
# others are ready.
resource "kubernetes_pod_disruption_budget_v1" "this" {
  count = var.min_available == null ? 0 : 1

  metadata {
    name      = var.name
    namespace = kubernetes_namespace.this.metadata[0].name
    labels    = local.labels
  }
  spec {
    min_available = tostring(var.min_available)
    selector {
      match_labels = local.labels
    }
  }
}

resource "kubernetes_service" "this" {
  metadata {
    name      = var.name
    namespace = kubernetes_namespace.this.metadata[0].name
    labels    = local.labels
    annotations = {
      # /metrics is served only on the metrics port, which the ingress never
      # routes.
      "prometheus.io/scrape" = "true"
      "prometheus.io/path"   = "/metrics"
      "prometheus.io/port"   = tostring(var.metrics_port)
    }
  }

  spec {
    type     = "ClusterIP"
    selector = local.labels

    port {
      name        = "http"
      port        = var.http_port
      target_port = var.http_port
    }
    port {
      name        = "metrics"
      port        = var.metrics_port
      target_port = var.metrics_port
    }
  }
}

# Kyverno ClusterPolicy `sync-tls-secret` clones the wildcard TLS secret into
# every namespace, so there is no setup_tls_secret module here.

locals {
  # An own limiter replaces the default one. real-ip comes first, because the
  # limiter keys on its X-Client-Prefix and Better Auth on its X-Real-Ip.
  ingress_middlewares = concat(
    var.ingress.rate_limit == null ? [] : [
      "traefik-real-ip@kubernetescrd",
      "${kubernetes_namespace.this.metadata[0].name}-${var.name}-rate-limit@kubernetescrd",
    ],
    var.ingress.extra_middlewares,
  )
}

# The per-client limiter for var.ingress.rate_limit, the same shape as the
# default one in stacks/traefik but with this app's numbers.
resource "kubernetes_manifest" "rate_limit" {
  count = var.ingress.rate_limit == null ? 0 : 1
  manifest = {
    apiVersion = "traefik.io/v1alpha1"
    kind       = "Middleware"
    metadata = {
      name      = "${var.name}-rate-limit"
      namespace = kubernetes_namespace.this.metadata[0].name
    }
    spec = {
      rateLimit = {
        average = var.ingress.rate_limit.average
        burst   = var.ingress.rate_limit.burst
        sourceCriterion = {
          # Set by real-ip: the client's IPv4 address, or its IPv6 /64.
          requestHeaderName = "X-Client-Prefix"
        }
      }
    }
  }
}

module "ingress" {
  source = "../ingress_factory"
  # auth = "app": the app runs its own OIDC sign-in against the Authentik
  # application in authentik.tf and answers /api with 401 without a session
  # or bearer token. Forward-auth would break the bearer-token API and the
  # OAuth callback.
  auth            = "app"
  dns_type        = var.ingress.dns_type
  namespace       = kubernetes_namespace.this.metadata[0].name
  name            = var.name
  service_name    = kubernetes_service.this.metadata[0].name
  port            = var.http_port
  tls_secret_name = var.tls_secret_name
  root_domain     = var.root_domain
  full_host       = var.host
  # The default rate-limit middleware runs the real-ip plugin, and Better
  # Auth's rate limiter keys on the X-Real-Ip that sets. An own limiter
  # (var.ingress.rate_limit) replaces it and lists real-ip itself. Reasons for
  # the CSP, middleware, anti-AI and Turnstile defaults: var.ingress.
  skip_default_rate_limit        = var.ingress.rate_limit != null
  custom_content_security_policy = var.ingress.custom_content_security_policy
  extra_middlewares              = local.ingress_middlewares
  anti_ai_scraping               = var.ingress.anti_ai_scraping
  turnstile                      = var.ingress.turnstile
  turnstile_strict               = var.ingress.turnstile_strict
  homepage_group                 = var.ingress.homepage_group
  extra_annotations = {
    for k, v in {
      "gethomepage.dev/description" = var.ingress.homepage_description
      "gethomepage.dev/icon"        = var.ingress.homepage_icon
    } : k => v if v != null
  }
}

# One more ingress per var.extra_hosts name, with the same settings as the
# main one. No DNS record and no monitor or homepage tile: the name's DNS is
# not in our zone, and the main ingress owns the tile.
module "ingress_extra" {
  for_each = toset(var.extra_hosts)
  source   = "../ingress_factory"

  auth                           = "app"
  dns_type                       = "none"
  external_monitor               = false
  homepage_enabled               = false
  namespace                      = kubernetes_namespace.this.metadata[0].name
  name                           = "${var.name}-${replace(each.value, ".", "-")}"
  service_name                   = kubernetes_service.this.metadata[0].name
  port                           = var.http_port
  tls_secret_name                = var.tls_secret_name
  root_domain                    = var.root_domain
  full_host                      = each.value
  skip_default_rate_limit        = var.ingress.rate_limit != null
  custom_content_security_policy = var.ingress.custom_content_security_policy
  extra_middlewares              = local.ingress_middlewares
  anti_ai_scraping               = var.ingress.anti_ai_scraping
  turnstile                      = var.ingress.turnstile
  turnstile_strict               = var.ingress.turnstile_strict
}

# User traffic only from Traefik, /metrics only from Prometheus.
resource "kubernetes_network_policy_v1" "ingress" {
  metadata {
    name      = "${var.name}-ingress"
    namespace = kubernetes_namespace.this.metadata[0].name
  }
  spec {
    pod_selector {
      match_labels = local.labels
    }
    policy_types = ["Ingress"]
    ingress {
      dynamic "from" {
        for_each = var.ingress_from_namespaces
        content {
          namespace_selector {
            match_labels = {
              "kubernetes.io/metadata.name" = from.value
            }
          }
        }
      }
      ports {
        port     = tostring(var.http_port)
        protocol = "TCP"
      }
    }
    ingress {
      dynamic "from" {
        for_each = var.metrics_from_namespaces
        content {
          namespace_selector {
            match_labels = {
              "kubernetes.io/metadata.name" = from.value
            }
          }
        }
      }
      ports {
        port     = tostring(var.metrics_port)
        protocol = "TCP"
      }
    }
  }
}
