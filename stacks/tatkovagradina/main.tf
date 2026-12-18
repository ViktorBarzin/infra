variable "image_tag" {
  type        = string
  default     = "latest" # used only when the Deployment is created; CI sets the running tag
  description = "Image tag used when the Deployment is (re)created. The running tag is set by the Woodpecker deploy (kubectl set image)."
}

variable "postgresql_host" { type = string }
variable "nfs_server" { type = string }

variable "tls_secret_name" {
  type      = string
  sensitive = true
}

# Tatkova Gradina, a demo of a Bulgarian web shop (Forgejo
# viktor/tatkovagradina, private; docs/architecture.md there). Storefront
# pages are public: shoppers browse and order without signing in. Everything
# under /admin calls the app's own requireAdmin, which signs in through the
# module's OIDC application; the admins are Viktor and Ivan Petrov.
#
# Vault KV secret/ivanpetrov/tatkovagradina/app, seeded by hand on 2026-12-15
# as secret/tatkovagradina and moved on 2026-12-16 under Ivan Petrov's own
# Vault path, which his namespace-owner policy covers (scripts/workstation/
# roster.yaml). His live account logins sit beside it at
# secret/ivanpetrov/tatkovagradina/owner. The store reads it through vault-kv
# as before; the tatkovagradina namespace is not a tenant namespace.
#   better_auth_secret, oidc_client_id   the module's auth ExternalSecret
#   link_token_secret, client_key_secret, brevo_webhook_token
#                                        random, signing keys of the shop
#   smtp_host, smtp_port, mail_from, mail_allowlist,
#   shop_owner_email                     mail settings (demo allowlist)
#   econt_*, speedy_*                    courier logins: Econt's public demo
#                                        account, Speedy empty until its test
#                                        account arrives (empty = hidden)
#   listmonk_admin_user, listmonk_admin_password
#                                        Listmonk's first install and
#                                        break-glass login (also Vaultwarden)
#   listmonk_api_user, listmonk_api_token
#                                        Listmonk API user `shop` (listmonk.tf)
#   rybbit_site_id                       the shop's own Analytics site
# SMTP_PASSWORD is tatkovagradina@'s password from secret/platform mailserver_accounts
# (mail.tf), and the bucket's S3_* come from secret/garage-apps/tatkovagradina
# (bucket.tf).
module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "tatkovagradina"
  vault_kv_name = "ivanpetrov/tatkovagradina/app"
  display_name  = "Tatkova Gradina"
  tier          = local.tiers.aux

  # PRIVATE ghcr package from the private repo: Kyverno copies
  # ghcr-credentials into the namespace (stacks/kyverno ghcr_private_namespaces).
  image              = "ghcr.io/viktorbarzin/tatkovagradina"
  image_tag          = var.image_tag
  image_pull_secrets = ["ghcr-credentials"]

  replicas = 1
  # Rolling, not Recreate: Recreate gave ~25 s of 503s on every deploy (91 in
  # one day, 2026-12-17). Two pods overlap for about a minute; the jobs worker
  # claims with SKIP LOCKED and plans schedules under an advisory lock, and the
  # surge holds 10 database connections while it lasts.
  strategy = "RollingUpdate"

  # The pod resizes product photos with sharp (libvips) for /img/<id>/<width>,
  # two decodes at a time, and caches them in the bucket. The module default
  # (256Mi, sized for tasks at ~50 MiB) is too small. Measured 2026-12-15:
  # idle ~80 MiB, and ~211 MiB after a cold-cache burst of ~150 resizes,
  # which libvips/glibc keeps resident. One burst at 22:24 UTC went past
  # 256Mi and the kernel OOM-killed bun (KernelOOMKiller). The largest stored
  # photo is 7.3 MP JPEG.
  resources = {
    requests = { cpu = "50m", memory = "192Mi" }
    limits   = { memory = "512Mi" }
  }

  # tatkovagradina.com and its names reach this app through the tunnel in
  # Ivan's Cloudflare account (domain.tf). They are trusted origins for CSRF
  # and sign-in callbacks now; the module host moves to tatkovagradina.com on
  # launch day, so sign-in and mail links use it.
  extra_hosts          = local.com_hosts
  extra_public_origins = [for h in local.com_hosts : "https://${h}"]

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  app_secret_env = {
    SMTP_HOST           = "smtp_host"
    SMTP_PORT           = "smtp_port"
    MAIL_FROM           = "mail_from"
    MAIL_ALLOWLIST      = "mail_allowlist"
    SHOP_OWNER_EMAIL    = "shop_owner_email"
    LINK_TOKEN_SECRET   = "link_token_secret"
    CLIENT_KEY_SECRET   = "client_key_secret"
    BREVO_WEBHOOK_TOKEN = "brevo_webhook_token"
    ECONT_USERNAME      = "econt_username"
    ECONT_PASSWORD      = "econt_password" # gitleaks:allow (a Vault property name, not a value)
    SPEEDY_USERNAME     = "speedy_username"
    SPEEDY_PASSWORD     = "speedy_password" # gitleaks:allow (a Vault property name, not a value)
    LISTMONK_API_USER   = "listmonk_api_user"
    LISTMONK_API_TOKEN  = "listmonk_api_token"
    TELEMETRY_SITE_ID   = "rybbit_site_id"
    # 006 admin: an organisation key limited to analytics:read, for visit counts.
    RYBBIT_API_KEY = "rybbit_api_key"
  }

  extra_env = [
    # Demo mode: noindex, the mail allowlist, courier test accounts and the
    # admin banner. True only when the shop replaces tatkovagradina.com.
    { name = "SHOP_LAUNCHED", value = "false" },
    # The shop's own sending mailbox; its password is SMTP_PASSWORD (mail.tf).
    { name = "SMTP_USER", value = "tatkovagradina@viktorbarzin.me" },
    { name = "CATALOG_SOURCE_URL", value = "https://tatkovagradina.com" },
    { name = "LISTMONK_URL", value = "http://listmonk.tatkovagradina.svc.cluster.local:9000" },
    { name = "LISTMONK_LIST_NAME", value = "Бюлетин" },
    { name = "LISTMONK_ADMIN_URL", value = "https://${local.listmonk_host}/admin" },
    { name = "RYBBIT_API_URL", value = "http://rybbit.rybbit.svc.cluster.local/api" },
    # Zones whose shop pages the app purges after a change (edge-purge.tf).
    { name = "CLOUDFLARE_PURGE_ZONES", value = join(",", local.purge_zone_ids) },
  ]
  # TELEMETRY_WRITE_KEY (telemetry.tf), SMTP_PASSWORD (mail.tf), S3_*
  # (bucket.tf) and CLOUDFLARE_PURGE_TOKEN (edge-purge.tf); SENTRY_DSN and
  # SENTRY_BROWSER_DSN come from the module
  # (error_reports).
  secret_env = concat(local.telemetry_secret_env, local.mail_secret_env, local.bucket_secret_env, local.edge_purge_secret_env)

  initial_user_pks  = [data.authentik_user.viktor.id]
  admin_user_pks    = [data.authentik_user.viktor.id, data.authentik_user.ivan.id, data.authentik_user.shop.id]
  reader_managed_by = "infra/stacks/tatkovagradina/authentik.tf"

  ingress = {
    homepage_description = "Demo of the Tatkova Gradina web shop"
    homepage_icon        = "mdi-storefront-outline"
    homepage_group       = "Productivity"
    # A product list loads its scripts plus a resized photo per product, past
    # the default 50-request burst.
    rate_limit = { average = 100, burst = 500 }
  }
}
