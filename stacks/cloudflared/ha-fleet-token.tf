# The Cloudflare API token of the ha-fleet stack and of the fleet manager
# (docs/architecture/ha-fleet.md, "Cloudflare connections").
#
# stacks/ha-fleet makes each site's tunnel, its DNS name and the login rate
# limit through a connection record, secret/ha-fleet/_cloudflare/<slot>, and
# each record carries this token. It is a user token of Viktor's Cloudflare
# login and reaches every account that login is a member of, so a client who
# invites that login as an Administrator shows up in the fleet manager's
# domain list with no further step. Who may change the fleet's domain is then
# decided by the HA Fleet Admins group, not by Cloudflare memberships.
#
# Scope, on every account and zone of that login: Cloudflare Tunnel Write
# (tunnels are granted per account, so this also reaches the homelab tunnel),
# DNS Write, Zone WAF Write (the http_ratelimit phase) and Zone Read (the
# domain list and the check that a zone is in its account). No billing,
# membership or account settings.
# The ids come from GET /user/tokens/permission_groups, read on 2026-12-09.
#
# Cloudflare returns the value once, at creation, so the state keeps it (a
# Residual secret, ADR-0046). Rotate by tainting
# cloudflare_api_token.ha_fleet and bumping data_json_wo_version, then copy
# the new value into the connection record (`homelab fleet connection save`).

locals {
  ha_fleet_token_permissions = {
    tunnel_write = "c07321b023e944ff818fec44d8203567" # Cloudflare Tunnel Write, account
    dns_write    = "4755a26eedb94da69e1066d98aa820be" # DNS Write, zone
    waf_write    = "fb6778dc191143babbfaa57993f1d275" # Zone WAF Write, zone
    zone_read    = "c8fed203ed3043cba015a93ad1616f1f" # Zone Read, zone
  }
}

resource "cloudflare_api_token" "ha_fleet" {
  name = "ha-fleet tunnels, DNS and login rate limit, all accounts (managed by infra/stacks/cloudflared)"

  policies = [
    {
      effect            = "allow"
      permission_groups = [{ id = local.ha_fleet_token_permissions.tunnel_write }]
      resources = jsonencode({
        "com.cloudflare.api.account.*" = "*"
      })
    },
    {
      effect = "allow"
      permission_groups = [
        { id = local.ha_fleet_token_permissions.dns_write },
        { id = local.ha_fleet_token_permissions.waf_write },
        { id = local.ha_fleet_token_permissions.zone_read },
      ]
      resources = jsonencode({
        "com.cloudflare.api.account.zone.*" = "*"
      })
    },
  ]
}

resource "vault_kv_secret_v2" "ha_fleet_cf_seed" {
  mount                = "secret"
  name                 = "ha-fleet/_cf_seed"
  data_json_wo         = jsonencode({ api_token = cloudflare_api_token.ha_fleet.value })
  data_json_wo_version = 1
  disable_read         = true
}
