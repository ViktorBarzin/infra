# Forgejo's Authentik OAuth2 provider: the "Sign in with Authentik" button on
# forgejo.viktorbarzin.me (Forgejo login source 1, "Authentik"). Made by hand
# in the Authentik UI in 2026-06 and adopted here on 2026-12-16, so its claims
# can change in code. Every value below mirrors the live provider at adoption.
#
# The Forgejo side (the login source, its client secret, is_active) lives in
# Forgejo's own database, not here: docs/runbooks/forgejo-open-signups.md.

import {
  to = authentik_provider_oauth2.forgejo
  id = "20"
}

resource "authentik_provider_oauth2" "forgejo" {
  name        = "Forgejo"
  client_id   = "8Fu01jjUSN0bmr3HDseSTh9z6jAzlf41WB1XMTpJ"
  client_type = "confidential"

  authorization_flow = "6e345b83-0b5d-44f5-9bda-bcd970932f39"
  invalidation_flow  = "3cb29d31-864f-4c5d-ae25-9eafa2d02b53"

  allowed_redirect_uris = [
    {
      matching_mode     = "strict"
      url               = "https://forgejo.viktorbarzin.me/user/oauth2/Authentik/callback"
      redirect_uri_type = "authorization"
    },
  ]

  # hashed_user_id is the sub Forgejo stores as login_name for every account
  # it links to this source. Changing it unlinks them all.
  sub_mode    = "hashed_user_id"
  issuer_mode = "per_provider"

  access_code_validity       = "minutes=1"
  access_token_validity      = "minutes=5"
  refresh_token_validity     = "days=30"
  include_claims_in_id_token = true

  property_mappings = [
    "60e33a8c-66a2-414f-840c-b13012b4d4bd", # OpenID 'openid'
    "1f51c659-f13b-4ad4-ba89-70458ef88e9c", # OpenID 'email'
    "4c0bf430-7f74-4216-b9d7-23703ab544ba", # OpenID 'profile'
  ]

  lifecycle {
    # The secret is set in Forgejo's login source too; Terraform never rotates it.
    ignore_changes = [client_secret]
  }
}
