# Authentik OIDC application for Nextcloud: the "Log in with Authentik" button
# on the login page of nextcloud., docs. and sheets.viktorbarzin.me
# (specs/012-office-hosts). The Nextcloud side is the user_oidc provider
# "Authentik", which office-hooks.sh sets at every start.
#
# Who can sign in: members of the group Nextcloud Users below, which holds the
# Authentik users of local.linked_accounts (Vault secret/nextcloud). The scope
# mapping gives each of them a nextcloud_uid claim naming their existing
# Nextcloud account; user_oidc runs with auto_provision off, so a group member
# without a link is refused and no account is ever created. Password sign-in
# and app passwords stay as they were.

ephemeral "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

provider "authentik" {
  url   = "https://authentik.viktorbarzin.me"
  token = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
}

# Authentik's provider has no write-only client_secret, so the provider takes
# the value from this one-key path and both keep it in state: a Residual
# secret (docs/agents/residual-secrets.md).
data "vault_kv_secret_v2" "oidc_client_secret" {
  mount      = "secret"
  name       = module.oidc_client_secret.path
  depends_on = [module.oidc_client_secret]
}

data "authentik_flow" "default_authorization_implicit_consent" {
  slug = "default-provider-authorization-implicit-consent"
}

# Without a signing key Authentik signs HS256 and publishes an empty JWKS.
data "authentik_certificate_key_pair" "signing" {
  name = "authentik Self-signed Certificate"
}

data "authentik_property_mapping_provider_scope" "openid" {
  managed = "goauthentik.io/providers/oauth2/scope-openid"
}

data "authentik_property_mapping_provider_scope" "profile" {
  managed = "goauthentik.io/providers/oauth2/scope-profile"
}

data "authentik_property_mapping_provider_scope" "email" {
  managed = "goauthentik.io/providers/oauth2/scope-email"
}

# Keyed by Nextcloud uid, so plans name the accounts and not the Authentik
# usernames, which are email addresses.
data "authentik_user" "linked" {
  for_each = toset(local.office_linked_uids)
  username = one([for username, uid in local.linked_accounts : username if uid == each.key])

  lifecycle {
    precondition {
      condition     = length(distinct(values(local.linked_accounts))) == length(local.linked_accounts)
      error_message = "Vault secret/nextcloud#linked_accounts links two Authentik users to one Nextcloud account; each account takes one Authentik user."
    }
  }
}

# Scope "nextcloud": the nextcloud_uid claim for a linked user, nothing for
# anyone else. user_oidc maps it to the account (--mapping-uid).
resource "authentik_property_mapping_provider_scope" "nextcloud" {
  name        = "nextcloud: linked account (nextcloud_uid)"
  scope_name  = "nextcloud"
  description = "Your Nextcloud account"
  expression  = <<-EOT
    linked = ${jsonencode(local.linked_accounts)}
    uid = linked.get(request.user.username)
    return {"nextcloud_uid": uid} if uid else {}
  EOT
}

resource "authentik_provider_oauth2" "nextcloud" {
  name          = "nextcloud"
  client_id     = local.oidc_client_id
  client_type   = "confidential"
  client_secret = data.vault_kv_secret_v2.oidc_client_secret.data["client_secret"]

  authorization_flow = data.authentik_flow.default_authorization_implicit_consent.id
  # default-provider-invalidation-flow, pinned as in stacks/glitchtip (the flow
  # data source has resolved null in CI).
  invalidation_flow = "b0a43377-0fa6-45d1-89fc-ed298bb1bb53"

  allowed_redirect_uris = [
    for host in concat(["nextcloud"], keys(local.office_hosts)) : {
      matching_mode     = "strict"
      url               = "https://${host}.viktorbarzin.me/apps/user_oidc/code"
      redirect_uri_type = "authorization"
    }
  ]

  issuer_mode = "per_provider"
  signing_key = data.authentik_certificate_key_pair.signing.id

  access_token_validity      = "hours=1"
  include_claims_in_id_token = true

  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    data.authentik_property_mapping_provider_scope.email.id,
    authentik_property_mapping_provider_scope.nextcloud.id,
  ]

  # Authentik 2026.x creates a provider with an empty list, which refuses every
  # authorize request.
  grant_types = ["authorization_code"]
}

# To link a person: add "<authentik username>": "<nextcloud uid>" to
# linked_accounts in Vault secret/nextcloud and apply. That adds them here,
# to the claim mapping, and gives them a Documents folder at the next start.
resource "authentik_group" "nextcloud_users" {
  name  = "Nextcloud Users"
  users = [for uid in local.office_linked_uids : data.authentik_user.linked[uid].id]
}

resource "authentik_application" "nextcloud" {
  name               = "Nextcloud"
  slug               = local.oidc_client_id
  protocol_provider  = authentik_provider_oauth2.nextcloud.id
  meta_launch_url    = "https://nextcloud.viktorbarzin.me"
  policy_engine_mode = "any"
}

# A group membership check, as app-access-guard.tf in the authentik stack
# requires under policy_engine_mode "any".
resource "authentik_policy_binding" "nextcloud_users" {
  target = authentik_application.nextcloud.uuid
  group  = authentik_group.nextcloud_users.id
  order  = 0
}
