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

# The namespace's restart group, chosen once: its label and the pods' PriorityClass (ADR-0066).
locals {
  rg = local.restart_groups.user_facing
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
#   link_token_secret, client_key_secret, brevo_webhook_token,
#   payout_email_token                   random, signing keys of the shop
#   shop_owner_email                     where new-order mail goes
#   brevo_smtp_login, brevo_smtp_key     the shop's Brevo SMTP login (mail.tf)
#   speedy_*                             the shop's Speedy API login (offices,
#                                        prices, tracking); econt_* unused
#   listmonk_admin_user, listmonk_admin_password
#                                        Listmonk's first install and
#                                        break-glass login (also Vaultwarden)
#   listmonk_api_user, listmonk_api_token
#                                        Listmonk API user `shop` (listmonk.tf)
#   rybbit_site_id                       the shop's own Analytics site
# SMTP_USER and SMTP_PASSWORD are the Brevo SMTP login and key (mail.tf),
# and the bucket's S3_* come from secret/garage-apps/tatkovagradina
# (bucket.tf).
module "app" {
  source = "../../modules/kubernetes/tanstack_app"

  name          = "tatkovagradina"
  vault_kv_name = "ivanpetrov/tatkovagradina/app"
  display_name  = "Tatkova Gradina"
  # 3-edge, the user-facing tier: the live shop takes real orders. At 4-aux
  # (preemptionPolicy Never) its pod was preempted by tier-3 pods and its
  # replacement could not preempt anything back, so on 2026-12-27, with one
  # worker cordoned and the rest ~95% requested, the shop was down twice
  # (15:34-15:40 and 17:06-17:12 UTC, infra#353, #354). The namespace label
  # also covers the tunnel (domain.tf) and Listmonk (listmonk.tf).
  tier          = local.tiers.edge
  restart_group = local.rg

  # PRIVATE ghcr package from the private repo: Kyverno copies
  # ghcr-credentials into the namespace (stacks/kyverno ghcr_private_namespaces).
  image              = "ghcr.io/viktorbarzin/tatkovagradina"
  image_tag          = var.image_tag
  image_pull_secrets = ["ghcr-credentials"]

  # Two pods on different nodes (the module's anti-affinity) and a
  # PodDisruptionBudget, so a drain or a preemption leaves one serving. The
  # app holds nothing in memory (docs/architecture.md there: sessions, rate
  # limits and the jobs outbox are in Postgres, realtime is LISTEN/NOTIFY,
  # migrations and the deploy purge take advisory locks). Each pod holds 5
  # connections, so 10, and 16 while a rollout surges a third pod and its
  # migrate init container.
  replicas      = 2
  min_available = 1
  # Rolling, not Recreate: Recreate gave ~25 s of 503s on every deploy (91 in
  # one day, 2026-12-17). A third pod surges in and an old one leaves only
  # once it is Ready.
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

  # The shop's own domain, through the tunnel in Ivan's Cloudflare account
  # (domain.tf). The module host is what sign-in and mail links use. No DNS
  # record is made in our zone for it (proxied names ride the wildcard), and
  # the uptime probe follows the host. The demo address redirects here
  # (demo-redirect.tf).
  host                 = "tatkovagradina.com"
  extra_hosts          = ["www.tatkovagradina.com"]
  extra_public_origins = ["https://www.tatkovagradina.com"]

  postgresql_host  = var.postgresql_host
  tls_secret_name  = var.tls_secret_name
  kube_config_path = var.kube_config_path

  app_secret_env = {
    SHOP_OWNER_EMAIL    = "shop_owner_email"
    LINK_TOKEN_SECRET   = "link_token_secret"
    CLIENT_KEY_SECRET   = "client_key_secret"
    BREVO_WEBHOOK_TOKEN = "brevo_webhook_token"
    SPEEDY_USERNAME     = "speedy_username"
    SPEEDY_PASSWORD     = "speedy_password" # gitleaks:allow (a Vault property name, not a value)
    LISTMONK_API_USER   = "listmonk_api_user"
    LISTMONK_API_TOKEN  = "listmonk_api_token"
    TELEMETRY_SITE_ID   = "rybbit_site_id"
    # 006 admin: an organisation key limited to analytics:read, for visit counts.
    RYBBIT_API_KEY = "rybbit_api_key"
    # 006 payouts.email-auth: the payout Email Worker's secret (payout-email.tf).
    PAYOUT_EMAIL_TOKEN = "payout_email_token"
  }

  extra_env = concat([
    # Launched (infra#307): the shop is tatkovagradina.com, indexed, mailing
    # every customer. Econt is off (no ECONT_USERNAME, launch plan 4500) and
    # Speedy waybills stay off (no SPEEDY_WAYBILLS): a Speedy office makes
    # the waybill when the parcel is handed in.
    { name = "SHOP_LAUNCHED", value = "true" },
    { name = "CANONICAL_ORIGIN", value = "https://tatkovagradina.com" },
    # Mail goes out through the shop's own Brevo account, From: info@ on its
    # own domain (records in Ivan's zone, infra#307). SMTP_USER and
    # SMTP_PASSWORD are the Brevo SMTP login and key (mail.tf). No
    # MAIL_ALLOWLIST: launched, the shop mails every customer.
    { name = "SMTP_HOST", value = "smtp-relay.brevo.com" },
    { name = "SMTP_PORT", value = "587" },
    { name = "MAIL_FROM", value = "Таткова Градина <info@tatkovagradina.com>" },
    # Required once SHOP_LAUNCHED is true (courier settings): the sender on
    # Speedy waybills, the company and its contact-page phone.
    { name = "SHIPPING_SENDER_NAME", value = "Таткова Био Градина ЕООД" },
    { name = "SHIPPING_SENDER_PHONE", value = "+359899933172" },
    # The old Shopify store by its own address: tatkovagradina.com is this
    # shop after the switch, so an import from it would copy from itself.
    { name = "CATALOG_SOURCE_URL", value = "https://nnjg0i-du.myshopify.com" },
    { name = "LISTMONK_URL", value = "http://listmonk.tatkovagradina.svc.cluster.local:9000" },
    { name = "LISTMONK_LIST_NAME", value = "Бюлетин" },
    { name = "LISTMONK_ADMIN_URL", value = "https://${local.listmonk_host}/admin" },
    { name = "RYBBIT_API_URL", value = "http://rybbit.rybbit.svc.cluster.local/api" },
    # Zones whose shop pages the app purges after a change (edge-purge.tf).
    { name = "CLOUDFLARE_PURGE_ZONES", value = join(",", local.purge_zone_ids) },
  ], local.analytics_env)
  # TELEMETRY_WRITE_KEY (telemetry.tf), SMTP_PASSWORD (mail.tf), S3_*
  # (bucket.tf), CLOUDFLARE_PURGE_TOKEN (edge-purge.tf) and
  # CLOUDFLARE_ANALYTICS_TOKEN (analytics.tf); SENTRY_DSN and
  # SENTRY_BROWSER_DSN come from the module
  # (error_reports).
  secret_env = concat(local.telemetry_secret_env, local.mail_secret_env, local.bucket_secret_env, local.edge_purge_secret_env, local.analytics_secret_env)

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
