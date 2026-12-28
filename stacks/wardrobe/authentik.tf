# Authentik sign-in for Wardrobe (contracts/oidc-clients.md). Two OAuth2
# providers: `wardrobe` (confidential) for NextAuth in the web app, and
# `wardrobe-mobile` (public, PKCE) for the Wardrowbe iPhone app.
#
# issuer_mode = "global" on both, the first in this repo: the backend checks
# every id token, web and mobile, against the issuer of the one discovery
# document at OIDC_ISSUER_URL and accepts either client id as audience. With
# per-provider issuers the mobile token's `iss` would differ and every iPhone
# sign-in would fail with AUTH_TOKEN_INVALID (research R3). Global mode makes
# both issue `https://authentik.viktorbarzin.me/`; discovery stays at
# /application/o/<slug>/.
#
# Who can sign in: Home Server Admins and Home Users, through the policy
# bindings below. Wardrowbe has no group check of its own (any valid token
# creates an account), so these bindings are the only gate (R4).

ephemeral "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

provider "authentik" {
  url   = "https://authentik.viktorbarzin.me"
  token = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
}

# The web client secret, generated at secret/generated/wardrobe/oidc
# (ADR-0046); the ExternalSecret wardrobe-oidc gives it to the frontend and the
# backend. Bump wo_version to rotate it: the module writes a new value, this
# stack sets it on the provider in the same apply, and Reloader restarts both
# pods.
module "oidc_client_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/wardrobe/oidc"
  keys       = { client_secret = { length = 64 } }
  wo_version = 1
  external_secret = {
    namespace   = kubernetes_namespace.wardrobe.metadata[0].name
    name        = "wardrobe-oidc"
    annotations = { "reloader.stakater.com/match" = "true" }
  }
}

# The Authentik provider takes the secret only in a normal argument, so it is a
# Residual secret (docs/agents/residual-secrets.md): this read and the provider
# keep it in the encrypted state. The path holds this one key. depends_on
# defers the read to the apply when the module writes a new version.
data "vault_kv_secret_v2" "oidc_client_secret" {
  mount      = "secret"
  name       = module.oidc_client_secret.path
  depends_on = [module.oidc_client_secret]
}

data "authentik_flow" "default_authorization_implicit_consent" {
  slug = "default-provider-authorization-implicit-consent"
}

# Without a signing key Authentik signs HS256 and publishes an empty JWKS.
# Both providers use this key, so one JWKS verifies web and mobile tokens.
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

data "authentik_group" "home_server_admins" {
  name          = "Home Server Admins"
  include_users = false
}

data "authentik_group" "home_users" {
  name          = "Home Users"
  include_users = false
}

locals {
  # What differs between the two providers; the rest is shared below (contracts/oidc-clients.md).
  oidc_providers = {
    wardrobe = {
      client_id   = local.oidc_client_id
      client_type = "confidential"
      redirect    = "https://${local.host}/api/auth/callback/oidc"
      app_name    = "Wardrobe"
    }
    # Public: the app holds no secret and proves the code with PKCE (S256).
    # The backend's /api/v1/auth/mobile-callback forwards the code to
    # wardrowbe://auth/callback.
    wardrobe-mobile = {
      client_id   = local.oidc_mobile_client_id
      client_type = "public"
      redirect    = "https://${local.host}/api/v1/auth/mobile-callback"
      app_name    = "Wardrobe (iPhone app)"
    }
  }

  # Each application x each household group.
  oidc_bindings = merge([
    for slug, _ in local.oidc_providers : {
      "${slug}/home_server_admins" = { app = slug, group = data.authentik_group.home_server_admins.id, order = 0 }
      "${slug}/home_users"         = { app = slug, group = data.authentik_group.home_users.id, order = 1 }
    }
  ]...)
}

resource "authentik_provider_oauth2" "wardrobe" {
  for_each = local.oidc_providers

  name        = each.key
  client_id   = each.value.client_id
  client_type = each.value.client_type
  # Kept out of local.oidc_providers: a sensitive value cannot feed for_each.
  client_secret = each.value.client_type == "confidential" ? data.vault_kv_secret_v2.oidc_client_secret.data["client_secret"] : null

  authorization_flow = data.authentik_flow.default_authorization_implicit_consent.id
  # default-provider-invalidation-flow, pinned as in stacks/bambuddy and
  # stacks/glitchtip (the flow data source has resolved null in CI).
  invalidation_flow = "b0a43377-0fa6-45d1-89fc-ed298bb1bb53"

  allowed_redirect_uris = [
    {
      matching_mode     = "strict"
      url               = each.value.redirect
      redirect_uri_type = "authorization"
    },
  ]

  issuer_mode = "global"
  signing_key = data.authentik_certificate_key_pair.signing.id

  access_token_validity      = "hours=1"
  include_claims_in_id_token = true

  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    data.authentik_property_mapping_provider_scope.email.id,
  ]

  # Authentik 2026.x creates a provider with an empty list, which refuses every
  # authorize request.
  grant_types = ["authorization_code"]
}

resource "authentik_application" "wardrobe" {
  for_each = local.oidc_providers

  name               = each.value.app_name
  slug               = each.key
  protocol_provider  = authentik_provider_oauth2.wardrobe[each.key].id
  meta_launch_url    = each.key == "wardrobe" ? "https://${local.host}" : "blank://blank"
  policy_engine_mode = "any"
}

# Group membership checks, as app-access-guard.tf in the authentik stack
# requires under policy_engine_mode "any". An account outside both groups is
# refused at the authorize step, so it never gets a token or a Wardrowbe
# account.
resource "authentik_policy_binding" "wardrobe" {
  for_each = local.oidc_bindings

  target = authentik_application.wardrobe[each.value.app].uuid
  group  = each.value.group
  order  = each.value.order
}
