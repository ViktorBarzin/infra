# The fleet manager's "Sign in with Cloudflare" app (docs/architecture/
# ha-fleet.md, "Connect: a client's own account").
#
# One OAuth client in our own account serves every client. It stays private,
# so only members of this account can sign in with it. A client invites the
# Fleet admin's own Cloudflare login as an Administrator member of the client's
# account; the admin then signs in as themselves and picks the client's account
# on Cloudflare's consent page. The sign-in mints a permanent account API token
# in that account (`homelab fleet connection connect`), and that token keeps
# working if this client is deleted.
#
# Do not set visibility: Cloudflare accepts only "public", and a public client
# can never be made private again.
#
# Scopes are the ids from GET /client/v4/oauth/scopes, read on 2026-12-10:
# Account API Tokens Write mints the token, and the other four match the token
# it mints (Tunnel Write, DNS Write, Zone WAF Write, Zone Read).
#
# Cloudflare returns the client secret once, at creation, so the state keeps it
# (a Residual secret, ADR-0046). The worker reads both values from Vault.

resource "cloudflare_oauth_client" "ha_fleet" {
  account_id                 = var.cloudflare_account_id
  client_name                = "HA Fleet"
  grant_types                = ["authorization_code"]
  response_types             = ["code"]
  redirect_uris              = ["https://ha-fleet.viktorbarzin.me/connections/callback"]
  token_endpoint_auth_method = "client_secret_basic"
  scopes = [
    "account-api-tokens.write",
    "argotunnel.write",
    "dns.write",
    "zone-waf.write",
    "zone.read",
  ]

  # 5.30.0 plans visibility and oauth_client_id as null on create, Cloudflare
  # fills both in, and the first apply failed with "Provider produced
  # inconsistent result after apply" and tainted the client. It was untainted
  # by hand: the secret exists only in this state, and a replace (which a
  # changed oauth_client_id forces) would make a new one.
  lifecycle {
    ignore_changes = [visibility, oauth_client_id]
  }
}

resource "vault_kv_secret_v2" "ha_fleet_cloudflare_app" {
  mount = "secret"
  name  = "ha-fleet/_cloudflare_app"
  data_json_wo = jsonencode({
    client_id     = cloudflare_oauth_client.ha_fleet.client_id
    client_secret = cloudflare_oauth_client.ha_fleet.client_secret
  })
  data_json_wo_version = 1
  disable_read         = true
}
