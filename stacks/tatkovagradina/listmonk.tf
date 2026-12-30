# Listmonk (AGPL, Go) for the shop's newsletter, in the shop's namespace
# (app repo specs/005-newsletter/contracts/infra-listmonk.md). The shop keeps
# the signups and their consent; Listmonk holds the list, sends the campaigns
# through the mailserver and handles unsubscribes. The app reaches its API at
# http://listmonk.tatkovagradina.svc.cluster.local:9000 as API user `shop`.
#
#   newsletter-tatkovagradina.viktorbarzin.me
#     /                  admin UI, /api, /auth/oidc   forward auth (Home Server
#                                                     Admins), then Listmonk's
#                                                     own login: OIDC below or
#                                                     the admin password
#     /subscription/ /link/ /campaign/ /public/ /uploads/ /health
#                        public: what campaign recipients open from email
#
# Database listmonk_tatkovagradina (stacks/dbaas app_databases), password from
# the Vault static role pg-listmonk-tatkovagradina (stacks/vault pg_app_roles,
# Tuesday 10:03, the shop's slot). Listmonk reads it only at start, so
# Reloader restarts the pod after a rotation.
#
# One time, after the first start (done 2026-12-15, docs in
# .claude/reference/service-catalog.md row tatkovagradina): user role
# `shop-sync`, API user `shop` (token in secret/ivanpetrov/tatkovagradina/app
# listmonk_api_token) and a Listmonk user for Viktor's Authentik email, which
# OIDC sign-in needs because auto_create_users is off.

locals {
  listmonk_host           = "newsletter-tatkovagradina.viktorbarzin.me"
  listmonk_image          = "docker.io/listmonk/listmonk:v6.2.0"
  listmonk_oidc_client_id = "listmonk-tatkovagradina"
  listmonk_db             = "listmonk_tatkovagradina"
  listmonk_labels         = { app = "listmonk" }

  listmonk_settings_sql = templatefile("${path.module}/files/listmonk-settings.sql.tpl", {
    root_url          = "https://${local.listmonk_host}"
    from_email        = "Таткова Градина <info@tatkovagradina.com>"
    notify_email      = "vbarzin@gmail.com"
    daily_limit       = 80 # NEWSLETTER_DAILY_LIMIT: 160 shop mail + 80 = Brevo's 300 with room
    smtp_host         = "smtp-relay.brevo.com"
    hello_hostname    = module.app.host
    oidc_provider_url = "https://authentik.viktorbarzin.me/application/o/${local.listmonk_oidc_client_id}/"
    oidc_client_id    = local.listmonk_oidc_client_id
  })
}

# --- Secrets -------------------------------------------------------------------

resource "kubernetes_manifest" "listmonk_db" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "listmonk-db"
      namespace = module.app.namespace
    }
    spec = {
      refreshInterval = "15m"
      secretStoreRef = {
        name = "vault-database"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "listmonk-db"
      }
      data = [
        { secretKey = "username", remoteRef = { key = "static-creds/pg-listmonk-tatkovagradina", property = "username" } },
        { secretKey = "password", remoteRef = { key = "static-creds/pg-listmonk-tatkovagradina", property = "password" } },
      ]
    }
  }
}

# LISTMONK_ADMIN_* make the Super Admin on the first install only. The OIDC
# client secret is the one Authentik generated, copied to Vault below.
resource "kubernetes_manifest" "listmonk_secrets" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "listmonk-secrets"
      namespace = module.app.namespace
      annotations = {
        "force-sync" = tostring(vault_kv_secret_v2.listmonk_oidc.data_json_wo_version)
      }
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "listmonk-secrets"
      }
      data = [
        { secretKey = "admin_user", remoteRef = { key = "ivanpetrov/tatkovagradina/app", property = "listmonk_admin_user" } },
        { secretKey = "admin_password", remoteRef = { key = "ivanpetrov/tatkovagradina/app", property = "listmonk_admin_password" } },
        { secretKey = "oidc_client_secret", remoteRef = { key = vault_kv_secret_v2.listmonk_oidc.name, property = "client_secret" } },
      ]
    }
  }
}

# --- Authentik: Listmonk's own OIDC sign-in ---------------------------------------

data "authentik_flow" "default_authorization_implicit_consent" {
  slug = "default-provider-authorization-implicit-consent"
}

# Without a signing key Authentik signs HS256 and publishes an empty JWKS.
data "authentik_certificate_key_pair" "signing" {
  name = "authentik Self-signed Certificate"
}

data "authentik_property_mapping_provider_scope" "openid" {
  managed = "goauthentik.io/providers/oauth2/scope-openid"
}

data "authentik_property_mapping_provider_scope" "profile" {
  managed = "goauthentik.io/providers/oauth2/scope-profile"
}

data "authentik_property_mapping_provider_scope" "email" {
  managed = "goauthentik.io/providers/oauth2/scope-email"
}

resource "authentik_provider_oauth2" "listmonk" {
  name        = local.listmonk_oidc_client_id
  client_id   = local.listmonk_oidc_client_id
  client_type = "confidential"
  # client_secret is not set: Authentik generates it and it is copied to Vault
  # below, as modules/kubernetes/tanstack_app does (ADR-0046).

  authorization_flow = data.authentik_flow.default_authorization_implicit_consent.id
  # default-provider-invalidation-flow, pinned as in the tanstack_app module.
  invalidation_flow = "b0a43377-0fa6-45d1-89fc-ed298bb1bb53"

  allowed_redirect_uris = [
    {
      matching_mode     = "strict"
      url               = "https://${local.listmonk_host}/auth/oidc"
      redirect_uri_type = "authorization"
    },
  ]

  # Listmonk matches the signed-in person to a Listmonk user by email.
  issuer_mode = "per_provider"
  signing_key = data.authentik_certificate_key_pair.signing.id

  access_token_validity      = "minutes=15"
  include_claims_in_id_token = true

  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    data.authentik_property_mapping_provider_scope.email.id,
  ]

  # Authentik 2026.x creates a provider with an empty list, which refuses every
  # authorize request.
  grant_types = ["authorization_code"]

  lifecycle {
    ignore_changes = [client_secret]
  }
}

# Written once; after a rotation in Authentik, bump data_json_wo_version.
resource "vault_kv_secret_v2" "listmonk_oidc" {
  mount                = "secret"
  name                 = "generated/tatkovagradina/listmonk-oidc"
  data_json_wo         = jsonencode({ client_secret = authentik_provider_oauth2.listmonk.client_secret })
  data_json_wo_version = 1
  disable_read         = true
}

resource "authentik_application" "listmonk" {
  name               = "Tatkova Gradina Newsletter"
  slug               = local.listmonk_oidc_client_id
  protocol_provider  = authentik_provider_oauth2.listmonk.id
  meta_launch_url    = "https://${local.listmonk_host}/admin"
  policy_engine_mode = "any"
}

# The shop's admins (module.app, "Tatkova Gradina Admins") run the newsletter.
# A group membership check, as app-access-guard.tf in the authentik stack
# requires under policy_engine_mode "any".
resource "authentik_policy_binding" "listmonk_admins" {
  target = authentik_application.listmonk.uuid
  group  = module.app.admins_group_id
  order  = 0
}

# --- Settings, storage, workload ---------------------------------------------------

resource "kubernetes_config_map" "listmonk_settings" {
  metadata {
    name      = "listmonk-settings"
    namespace = module.app.namespace
  }
  data = {
    "settings.sql" = local.listmonk_settings_sql
  }
}

# Campaign images and other media uploaded in Listmonk. NFS, so no block
# volume slot; /srv/nfs/listmonk-tatkovagradina was created on the PVE host
# (root, 755; Listmonk runs as root) before the first apply
# (docs/runbooks/nfs-prerequisites.md). The NFS backup chain carries it offsite.
module "listmonk_uploads" {
  source             = "../../modules/kubernetes/nfs_volume"
  name               = "listmonk-uploads"
  namespace          = module.app.namespace
  nfs_server         = var.nfs_server
  nfs_path           = "/srv/nfs/listmonk-tatkovagradina"
  storage            = "1Gi"
  storage_class_name = "nfs-pve"
}

resource "kubernetes_deployment" "listmonk" {
  metadata {
    name      = "listmonk"
    namespace = module.app.namespace
    labels    = merge(local.listmonk_labels, { tier = local.tiers.edge })
    annotations = {
      # Listmonk reads the database password and settings only at start.
      "secret.reloader.stakater.com/reload"    = "listmonk-db,listmonk-secrets,${local.mail_secret}"
      "configmap.reloader.stakater.com/reload" = kubernetes_config_map.listmonk_settings.metadata[0].name
    }
  }
  spec {
    replicas = 1
    strategy {
      # One process: the sliding-window send counter is per process, and two
      # versions must not migrate side by side.
      type = "Recreate"
    }
    selector {
      match_labels = local.listmonk_labels
    }
    template {
      metadata {
        labels = local.listmonk_labels
        annotations = {
          "dependency.kyverno.io/wait-for" = "postgresql.dbaas:5432"
        }
      }
      spec {
        priority_class_name = local.rg.class
        # Creates the schema on an empty database (and the Super Admin from
        # LISTMONK_ADMIN_*), then runs any migrations of a newer image.
        init_container {
          name    = "install"
          image   = local.listmonk_image
          command = ["sh", "-c", "./listmonk --install --idempotent --yes --config '' && ./listmonk --upgrade --yes --config ''"]
          dynamic "env" {
            for_each = local.listmonk_env
            content {
              name  = env.key
              value = env.value
            }
          }
          dynamic "env" {
            for_each = merge(local.listmonk_secret_env, {
              LISTMONK_ADMIN_USER     = { secret = "listmonk-secrets", key = "admin_user" }
              LISTMONK_ADMIN_PASSWORD = { secret = "listmonk-secrets", key = "admin_password" }
            })
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value.secret
                  key  = env.value.key
                }
              }
            }
          }
          resources {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }
        }

        # Applies files/listmonk-settings.sql.tpl, so the settings are code.
        init_container {
          name    = "settings"
          image   = "docker.io/library/postgres:19.0-alpine"
          command = ["psql", "--no-psqlrc", "-f", "/sql/settings.sql"]
          env {
            name  = "PGHOST"
            value = var.postgresql_host
          }
          env {
            name  = "PGDATABASE"
            value = local.listmonk_db
          }
          dynamic "env" {
            for_each = {
              PGUSER             = { secret = "listmonk-db", key = "username" }
              PGPASSWORD         = { secret = "listmonk-db", key = "password" }
              SMTP_USER          = { secret = local.mail_secret, key = "user" }
              SMTP_PASSWORD      = { secret = local.mail_secret, key = "password" }
              OIDC_CLIENT_SECRET = { secret = "listmonk-secrets", key = "oidc_client_secret" }
            }
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value.secret
                  key  = env.value.key
                }
              }
            }
          }
          volume_mount {
            name       = "settings"
            mount_path = "/sql"
            read_only  = true
          }
          resources {
            requests = { cpu = "10m", memory = "16Mi" }
            limits   = { memory = "64Mi" }
          }
        }

        container {
          name    = "listmonk"
          image   = local.listmonk_image
          command = ["./listmonk", "--config", ""]
          port {
            name           = "http"
            container_port = 9000
          }
          dynamic "env" {
            for_each = local.listmonk_env
            content {
              name  = env.key
              value = env.value
            }
          }
          dynamic "env" {
            for_each = local.listmonk_secret_env
            content {
              name = env.key
              value_from {
                secret_key_ref {
                  name = env.value.secret
                  key  = env.value.key
                }
              }
            }
          }
          volume_mount {
            name       = "uploads"
            mount_path = "/listmonk/uploads"
          }
          readiness_probe {
            http_get {
              path = "/health"
              port = 9000
            }
            period_seconds  = 10
            timeout_seconds = 5
          }
          liveness_probe {
            http_get {
              path = "/health"
              port = 9000
            }
            initial_delay_seconds = 30
            period_seconds        = 30
            timeout_seconds       = 10
            failure_threshold     = 3
          }
          resources {
            requests = { cpu = "50m", memory = "64Mi" }
            limits   = { memory = "256Mi" }
          }
        }

        volume {
          name = "settings"
          config_map {
            name = kubernetes_config_map.listmonk_settings.metadata[0].name
          }
        }
        volume {
          name = "uploads"
          persistent_volume_claim {
            claim_name = module.listmonk_uploads.claim_name
          }
        }
      }
    }
  }
  lifecycle {
    ignore_changes = [
      spec[0].template[0].metadata[0].annotations["kubectl.kubernetes.io/restartedAt"],        # ROLLOUT_RESTART_LIFECYCLE_V1
      spec[0].template[0].spec[0].dns_config,                                                  # KYVERNO_LIFECYCLE_V1
      spec[0].template[0].metadata[0].annotations["reloader.stakater.com/last-reloaded-from"], # RELOADER_LIFECYCLE_V1
    ]
  }
  depends_on = [
    kubernetes_manifest.listmonk_db,
    kubernetes_manifest.listmonk_secrets,
    kubernetes_manifest.mail,
  ]
}

locals {
  listmonk_env = {
    TZ                        = "Europe/Sofia"
    LISTMONK_app__address     = "0.0.0.0:9000"
    LISTMONK_db__host         = var.postgresql_host
    LISTMONK_db__port         = "5432"
    LISTMONK_db__database     = local.listmonk_db
    LISTMONK_db__ssl_mode     = "disable"
    LISTMONK_db__max_open     = "4"
    LISTMONK_db__max_idle     = "2"
    LISTMONK_db__max_lifetime = "300s"
  }
  listmonk_secret_env = {
    LISTMONK_db__user     = { secret = "listmonk-db", key = "username" }
    LISTMONK_db__password = { secret = "listmonk-db", key = "password" }
  }
}

resource "kubernetes_service" "listmonk" {
  metadata {
    name      = "listmonk"
    namespace = module.app.namespace
    labels    = local.listmonk_labels
  }
  spec {
    selector = local.listmonk_labels
    port {
      name        = "http"
      port        = 9000
      target_port = 9000
    }
  }
}

# Traefik for both ingresses, and the shop's pods for the API.
resource "kubernetes_network_policy_v1" "listmonk" {
  metadata {
    name      = "listmonk-ingress"
    namespace = module.app.namespace
  }
  spec {
    pod_selector {
      match_labels = local.listmonk_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "traefik" }
        }
      }
      from {
        pod_selector {
          match_labels = { app = "tatkovagradina" }
        }
      }
      ports {
        port     = "9000"
        protocol = "TCP"
      }
    }
  }
}

module "listmonk_ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  name            = "listmonk"
  full_host       = local.listmonk_host
  namespace       = module.app.namespace
  port            = 9000
  tls_secret_name = var.tls_secret_name
  # Forward auth for Home Server Admins (the domain catch-all), then
  # Listmonk's own login. The shop reaches the API inside the cluster.
  auth     = "required"
  dns_type = "proxied"
  # The public ingress below carries the /health monitor.
  external_monitor = false
  extra_annotations = {
    "gethomepage.dev/enabled"     = "true"
    "gethomepage.dev/name"        = "Tatkova Gradina Newsletter"
    "gethomepage.dev/description" = "Listmonk for the Tatkova Gradina shop demo's newsletter"
    "gethomepage.dev/icon"        = "listmonk.png"
    "gethomepage.dev/group"       = "Productivity"
  }
}

module "listmonk_public_ingress" {
  source          = "../../modules/kubernetes/ingress_factory"
  name            = "listmonk-public"
  service_name    = "listmonk"
  full_host       = local.listmonk_host
  namespace       = module.app.namespace
  port            = 9000
  tls_secret_name = var.tls_secret_name
  ingress_path    = ["/subscription/", "/link/", "/campaign/", "/public/", "/uploads/", "/health"]
  # auth = "none": unsubscribe pages, tracked links, view-in-browser, static assets and campaign images that recipients open from email.
  auth     = "none"
  dns_type = "proxied"
  # Mail clients and image proxies fetch these paths and solve no challenge.
  anti_ai_scraping      = false
  turnstile             = false
  external_monitor_name = "newsletter-tatkovagradina"
  extra_middlewares     = ["traefik-strip-auth-headers@kubernetescrd"]
  extra_annotations = {
    "uptime.viktorbarzin.me/external-monitor-path" = "/health"
    "gethomepage.dev/enabled"                      = "false"
  }
}
