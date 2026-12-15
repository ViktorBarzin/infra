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
# module's OIDC application; Viktor is the only admin.
#
# Vault KV secret/tatkovagradina, seeded by hand on 2026-12-15:
#   better_auth_secret, oidc_client_id   the module's auth ExternalSecret
#   link_token_secret, client_key_secret, brevo_webhook_token
#                                        random, signing keys of the shop
#   smtp_host, smtp_port, smtp_user, mail_from, mail_allowlist,
#   shop_owner_email                     mail settings (spam@, demo allowlist)
#   econt_*, speedy_*                    courier logins: Econt's public demo
#                                        account, Speedy empty until its test
#                                        account arrives (empty = hidden)
#   listmonk_admin_user, listmonk_admin_password
#                                        Listmonk's first install and
#                                        break-glass login (also Vaultwarden)
#   listmonk_api_user, listmonk_api_token
#                                        Listmonk API user `shop` (listmonk.tf)
#   rybbit_site_id                       the shop's own Analytics site
# SMTP_PASSWORD is spam@'s password from secret/platform mailserver_accounts
# (mail.tf), and the bucket's S3_* come from secret/garage-apps/tatkovagradina
# (bucket.tf).
module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name         = "tatkovagradina"
  display_name = "Tatkova Gradina"
  tier         = local.tiers.aux

  # PRIVATE ghcr package from the private repo: Kyverno copies
  # ghcr-credentials into the namespace (stacks/kyverno ghcr_private_namespaces).
  image              = "ghcr.io/viktorbarzin/tatkovagradina"
  image_tag          = var.image_tag
  image_pull_secrets = ["ghcr-credentials"]

  # 0 until the app's first build pushes ghcr.io/viktorbarzin/tatkovagradina.
  # The stack landed 2026-12-15 while the app was still at the spec stage, and
  # its pod sat in Init:ImagePullBackOff (`:latest` not found), which fires
  # PodStuckPending after 20m. Set it back to 1 in the commit that goes with
  # the first green build (docs/agents/new-app.md, step 5).
  replicas = 0

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  app_secret_env = {
    SMTP_HOST           = "smtp_host"
    SMTP_PORT           = "smtp_port"
    SMTP_USER           = "smtp_user"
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
  }

  extra_env = [
    # Demo mode: noindex, the mail allowlist, courier test accounts and the
    # admin banner. True only when the shop replaces tatkovagradina.com.
    { name = "SHOP_LAUNCHED", value = "false" },
    { name = "CATALOG_SOURCE_URL", value = "https://tatkovagradina.com" },
    { name = "LISTMONK_URL", value = "http://listmonk.tatkovagradina.svc.cluster.local:9000" },
    { name = "LISTMONK_LIST_NAME", value = "Бюлетин" },
    { name = "LISTMONK_ADMIN_URL", value = "https://${local.listmonk_host}/admin" },
  ]
  # TELEMETRY_WRITE_KEY (telemetry.tf), SMTP_PASSWORD (mail.tf) and S3_*
  # (bucket.tf); SENTRY_DSN and SENTRY_BROWSER_DSN come from the module
  # (error_reports).
  secret_env = concat(local.telemetry_secret_env, local.mail_secret_env, local.bucket_secret_env)

  initial_user_pks  = [data.authentik_user.viktor.id]
  admin_user_pks    = [data.authentik_user.viktor.id]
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
