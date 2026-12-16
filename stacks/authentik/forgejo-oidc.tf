# Forgejo's Authentik OAuth2 provider: the "Sign in with Authentik" button on
# forgejo.viktorbarzin.me (Forgejo login source 1, "Authentik"). Made by hand
# in the Authentik UI in 2026-06 and adopted here on 2026-12-16, so its claims
# can change in code. Every value below mirrors the live provider at adoption.
#
# The Forgejo side (the login source, its client secret, is_active) lives in
# Forgejo's own database, not here: docs/runbooks/forgejo-open-signups.md.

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
    authentik_property_mapping_provider_scope.forgejo_profile.id,
  ]

  lifecycle {
    # The secret is set in Forgejo's login source too; Terraform never rotates it.
    ignore_changes = [client_secret]
  }
}

# Authentik's stock 'profile' mapping sends the username as preferred_username
# and nickname, and Authentik usernames are emails. Forgejo builds the name of
# an account it creates on first sign-in from nickname ([oauth2_client]
# USERNAME, default "nickname"), and "@" is not valid in a Forgejo username, so
# every first sign-in through this source failed with a 500 (2026-06-19, when
# the source was switched off). This copy of the stock mapping sends the part
# before the "@" instead: vanka7aflamee@gmail.com signs up as vanka7aflamee.
# Forgejo also replaces spaces, "~" and "+" with "-" in that name. Only this
# provider uses it; GitHub sign-ups keep their GitHub login as the username.
resource "authentik_property_mapping_provider_scope" "forgejo_profile" {
  name        = "forgejo: profile (username without the email domain)"
  scope_name  = "profile"
  description = "General Profile Information, with a username Forgejo accepts"
  expression  = <<-EOT
    avatar = request.user.avatar
    username = request.user.username.split("@")[0]
    return delete_none_values({
        "name": request.user.name,
        "given_name": ak_obj_attr(request.user, "given_name", "name"),
        "family_name": ak_obj_attr(request.user, "family_name"),
        "preferred_username": username,
        "nickname": username,
        "groups": [group.name for group in request.user.groups.all()],
        "picture": avatar if avatar and not avatar.startswith("data:") else None,
    })
  EOT
}
