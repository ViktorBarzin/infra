# The shop's admin analytics read Cloudflare's figures for tatkovagradina.com
# (viktor/tatkovagradina spec 006, User Story 22, traffic.source-order):
# Web Analytics counts every Shopper's page views and Visits, also while the
# cluster is down, and the zone's request log fills the hours Web Analytics
# and Rybbit have nothing for. Both are on Cloudflare's Free plan.
#
# The Web Analytics site is in manual mode (auto_install = false): the app
# loads the beacon itself, for every Shopper without consent but never in a
# browser signed in as an Admin (cf-analytics.everyone). Viktor decided on
# 2026-12-18 that it runs without consent, as it sets no cookie; the shop's
# privacy policy says so. The site token is public: it goes into every page.
#
# The token reads analytics and nothing else: zone Analytics Read for the
# request log, account Analytics Read for Web Analytics. Rotate it by
# tainting cloudflare_api_token.shop_analytics.

locals {
  # "Analytics Read" (zone scope) and "Account Analytics Read" (account scope).
  cloudflare_zone_analytics_read    = "9c88f9c5bce24ce7af9a958ba9c504db"
  cloudflare_account_analytics_read = "b89a480218d04ceb98b4fe57ca29dc1f"
  analytics_secret                  = "tatkovagradina-cloudflare-analytics"
  analytics_secret_env = [
    { name = "CLOUDFLARE_ANALYTICS_TOKEN", secret = local.analytics_secret, key = "token" },
  ]
  analytics_env = [
    { name = "CLOUDFLARE_ZONE_ID", value = local.com_zone_id },
    { name = "CLOUDFLARE_ACCOUNT_ID", value = local.com_account_id },
    { name = "CLOUDFLARE_WEB_ANALYTICS_SITE_TAG", value = cloudflare_web_analytics_site.com.site_tag },
    { name = "CLOUDFLARE_WEB_ANALYTICS_TOKEN", value = cloudflare_web_analytics_site.com.site_token },
  ]
}

resource "cloudflare_web_analytics_site" "com" {
  account_id   = local.com_account_id
  host         = "tatkovagradina.com"
  auto_install = false
}

resource "cloudflare_api_token" "shop_analytics" {
  name = "tatkovagradina analytics read (managed by infra/stacks/tatkovagradina)"

  policies = [
    {
      effect            = "allow"
      permission_groups = [{ id = local.cloudflare_zone_analytics_read }]
      resources         = jsonencode({ "com.cloudflare.api.account.zone.${local.com_zone_id}" = "*" })
    },
    {
      effect            = "allow"
      permission_groups = [{ id = local.cloudflare_account_analytics_read }]
      resources         = jsonencode({ "com.cloudflare.api.account.${local.com_account_id}" = "*" })
    },
  ]
}

resource "kubernetes_secret_v1" "analytics" {
  metadata {
    name      = local.analytics_secret
    namespace = module.app.namespace
  }
  data = {
    token = cloudflare_api_token.shop_analytics.value
  }
}
