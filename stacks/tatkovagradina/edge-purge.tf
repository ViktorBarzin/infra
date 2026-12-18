# The shop purges its storefront pages at Cloudflare after a change
# (viktor/tatkovagradina spec 001 cache.purge-on-change, research R29).
# Shared pages carry Cache-Tag: tatkovagradina-pages, and the app purges
# that tag in each zone below. The token can purge cache in those two zones
# and do nothing else. Rotate by tainting cloudflare_api_token.shop_purge.

locals {
  # viktorbarzin.me, where the demo host lives until launch (as in
  # stacks/tv/cloudflare-cache.tf), and Ivan's tatkovagradina.com.
  purge_zone_ids = ["fd2c5dd4efe8fe38958944e74d0ced6d", local.com_zone_id]
  # "Cache Purge", zone scope.
  cloudflare_cache_purge = "e17beae8b8cb423a99b1730f21238bed"
  edge_purge_secret      = "tatkovagradina-edge-purge"
  edge_purge_secret_env = [
    { name = "CLOUDFLARE_PURGE_TOKEN", secret = local.edge_purge_secret, key = "token" },
  ]
}

resource "cloudflare_api_token" "shop_purge" {
  name = "tatkovagradina cache purge (managed by infra/stacks/tatkovagradina)"

  policies = [{
    effect            = "allow"
    permission_groups = [{ id = local.cloudflare_cache_purge }]
    resources = jsonencode({
      for z in local.purge_zone_ids : "com.cloudflare.api.account.zone.${z}" => "*"
    })
  }]
}

resource "kubernetes_secret_v1" "edge_purge" {
  metadata {
    name      = local.edge_purge_secret
    namespace = module.app.namespace
  }
  data = {
    token = cloudflare_api_token.shop_purge.value
  }
}
