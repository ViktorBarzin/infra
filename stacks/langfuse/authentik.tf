# Authentik OIDC application for Langfuse (spec 006 access.home-login-only).
# Langfuse signs people in through NextAuth's Authentik provider
# (AUTH_AUTHENTIK_* in values.yaml); its email and password form is off
# (AUTH_DISABLE_USERNAME_PASSWORD).
#
# Who can sign in: Home Server Admins and T3 Users (wizard, emo and ivanpetrov
# on 2026-12-23), through the policy bindings below. Langfuse's own sign-up
# stays open, because AUTH_DISABLE_SIGNUP would also refuse a first-time SSO
# user; Authentik is the gate, and a new account belongs to no organisation
# until Viktor invites it (docs/architecture/session-viewer.md).

ephemeral "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

provider "authentik" {
  url   = "https://authentik.viktorbarzin.me"
  token = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
}

# The OIDC client secret. Vault secret/generated/langfuse/oidc holds it
# (ADR-0046); the ExternalSecret langfuse-oidc gives it to Langfuse as
# AUTH_AUTHENTIK_CLIENT_SECRET. Bump wo_version to rotate it: the module writes
# a new value, then this stack sets it on the Authentik provider in the same
# apply, and Reloader restarts Langfuse.
module "oidc_client_secret" {
  source     = "../../modules/vault/generated_secret"
  path       = "generated/langfuse/oidc"
  keys       = { client_secret = { length = 64, upper = false } }
  wo_version = 1
  external_secret = {
    namespace   = kubernetes_namespace.langfuse.metadata[0].name
    name        = local.oidc_secret
    annotations = { "reloader.stakater.com/match" = "true" }
  }
}

# The Authentik provider takes the secret only in a normal argument, so it is a
# Residual secret: this read and the provider keep it in the encrypted state.
# The path holds this one key. depends_on defers the read to the apply when
# the module writes a new version.
data "vault_kv_secret_v2" "oidc" {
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

# Langfuse keys accounts on email, and account linking
# (AUTH_AUTHENTIK_ALLOW_ACCOUNT_LINKING) joins wizard's first sign-in to the
# headless-init user vbarzin@gmail.com by it.
data "authentik_property_mapping_provider_scope" "email" {
  managed = "goauthentik.io/providers/oauth2/scope-email"
}

data "authentik_group" "home_server_admins" {
  name          = "Home Server Admins"
  include_users = false
}

# The devvm users (stacks/authentik/t3-users.tf); membership is managed in
# Authentik and mirrored to the roster.
data "authentik_group" "t3_users" {
  name          = "T3 Users"
  include_users = false
}

resource "authentik_provider_oauth2" "langfuse" {
  name          = "langfuse"
  client_id     = local.oidc_client_id
  client_type   = "confidential"
  client_secret = data.vault_kv_secret_v2.oidc.data["client_secret"]

  authorization_flow = data.authentik_flow.default_authorization_implicit_consent.id
  # default-provider-invalidation-flow, pinned as in stacks/glitchtip and
  # modules/kubernetes/tanstack_app (the flow data source has resolved null in CI).
  invalidation_flow = "b0a43377-0fa6-45d1-89fc-ed298bb1bb53"

  # NextAuth's callback for the provider id "authentik".
  allowed_redirect_uris = [
    {
      matching_mode     = "strict"
      url               = "https://${local.host}/api/auth/callback/authentik"
      redirect_uri_type = "authorization"
    },
  ]

  # AUTH_AUTHENTIK_ISSUER is https://authentik.viktorbarzin.me/application/o/langfuse,
  # which per_provider issuer mode serves for the application slug below.
  issuer_mode = "per_provider"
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

resource "authentik_application" "langfuse" {
  name               = "Langfuse"
  slug               = local.oidc_client_id
  protocol_provider  = authentik_provider_oauth2.langfuse.id
  meta_launch_url    = "https://${local.host}"
  policy_engine_mode = "any"
}

# Group membership checks only, as app-access-guard.tf in the authentik stack
# requires under policy_engine_mode "any".
resource "authentik_policy_binding" "home_server_admins" {
  target = authentik_application.langfuse.uuid
  group  = data.authentik_group.home_server_admins.id
  order  = 0
}

resource "authentik_policy_binding" "t3_users" {
  target = authentik_application.langfuse.uuid
  group  = data.authentik_group.t3_users.id
  order  = 1
}
