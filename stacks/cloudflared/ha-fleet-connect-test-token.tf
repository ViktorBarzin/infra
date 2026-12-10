# TEMPORARY: the live test of the fleet manager's Connect (Sign in with
# Cloudflare) on our own account, 2026-12-10. The test registers a private
# OAuth client in this account, checks whether a token minted through it
# outlives the client, and deletes the client and the minted tokens after.
# This token does those API calls; the Global API key cannot be used from
# the agent's shell. Delete this file once the test is done, which destroys
# the token and its Vault copy.

data "cloudflare_account_api_token_permission_groups_list" "oauth_client_write" {
  account_id = var.cloudflare_account_id
  name       = "OAuth%20Client%20Write"
}

data "cloudflare_account_api_token_permission_groups_list" "account_tokens_write" {
  account_id = var.cloudflare_account_id
  name       = "Account%20API%20Tokens%20Write"
}

resource "cloudflare_api_token" "ha_fleet_connect_test" {
  name = "ha-fleet Connect test: OAuth clients and account tokens (temporary, infra/stacks/cloudflared)"

  policies = [
    {
      effect = "allow"
      permission_groups = [
        { id = data.cloudflare_account_api_token_permission_groups_list.oauth_client_write.result[0].id },
        { id = data.cloudflare_account_api_token_permission_groups_list.account_tokens_write.result[0].id },
      ]
      resources = jsonencode({
        "com.cloudflare.api.account.${var.cloudflare_account_id}" = "*"
      })
    },
  ]
}

resource "vault_kv_secret_v2" "ha_fleet_connect_test" {
  mount                = "secret"
  name                 = "ha-fleet/_cf_connect_test"
  data_json_wo         = jsonencode({ api_token = cloudflare_api_token.ha_fleet_connect_test.value })
  data_json_wo_version = 1
  disable_read         = true
}
