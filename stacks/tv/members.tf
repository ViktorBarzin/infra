# Signed-in Members of tv.viktorbarzin.me, formerly f1.viktorbarzin.me
# (tv ADR-0025, ADR-0021, ADR-0042, ADR-0053).
#
# Anyone in "Home Users" or "TV Users", or in "TV Trial" during a trial, may sign in to the site, keep their own
# channel order (My channels) and pair a TV that shows it. Home Server Admins
# pass as well. Home Users is the household (stacks/authentik/home-users.tf,
# infra ADR-0031). TV Users (F1 Users before the tv rename) is for other households, who ask from an unpaired
# TV and are let in by an admin in the app (ADR-0042, "Access requests"
# below), whether they sign up there or already had an Authentik account;
# Terraform declares that group but not its members. The app reads
# both names from MEMBER_GROUPS (main.tf).
# Design: tv repo docs/design/2026-10-10-my-channels.md; wire format:
# docs/design/2026-10-10-my-channels-build-contract.md.
#
# WHY OIDC AND NOT A FORWARD-AUTH PATH. The /admin/login and /pair carve-outs in
# main.tf and tv-pairing.tf sit behind the domain-wide forward-auth
# application, which admits Home Server Admins only (infra ADR-0031 has the
# reasoning). A member of any other group is refused there before the request
# reaches the app. A per-host forward_single application cannot help here
# either, because its login callback would land on the public "/" route. An
# OAuth2 application of its own is how TripIt solved the same problem for its
# website (stacks/tripit/authentik.tf): Authentik enforces the group bindings
# below at the authorize step, the app checks the groups claim again and mints
# its own session cookie.
#
# Membership is declared in stacks/authentik/home-users.tf, which also owns the
# group; this stack only reads it. stacks/authentik is a platform stack and
# applies before this one in the same pipeline, so the group exists by the
# time this plan reads it.
#
# No state holds the app's copies of the secrets (ADR-0046). Authentik
# generated the OIDC client secret (it came from a random_password until
# 2026-12-07); vault_kv_secret_v2.tv_oidc copies it to Vault. The API tokens
# reach Vault through modules/authentik/api_token. The tv-members
# ExternalSecret copies all three into the tv namespace.

ephemeral "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

provider "authentik" {
  url   = "https://authentik.viktorbarzin.me"
  token = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
}

data "authentik_group" "home_users" {
  name          = "Home Users"
  include_users = false
}

data "authentik_group" "home_server_admins" {
  name          = "Home Server Admins"
  include_users = false
}

# --- Sign-in: the tv OAuth2 application ----------------------------------------

data "authentik_flow" "default_authorization_implicit_consent" {
  slug = "default-provider-authorization-implicit-consent"
}

data "authentik_certificate_key_pair" "signing" {
  name = "authentik Self-signed Certificate"
}

data "authentik_property_mapping_provider_scope" "openid" {
  managed = "goauthentik.io/providers/oauth2/scope-openid"
}

# The profile scope is what carries `groups` (names) and `preferred_username`,
# the two claims the app reads.
data "authentik_property_mapping_provider_scope" "profile" {
  managed = "goauthentik.io/providers/oauth2/scope-profile"
}

data "authentik_property_mapping_provider_scope" "email" {
  managed = "goauthentik.io/providers/oauth2/scope-email"
}

removed {
  from = random_password.oidc_client_secret
  lifecycle {
    destroy = false
  }
}

resource "authentik_provider_oauth2" "tv" {
  name        = "tv"
  client_id   = "tv"
  client_type = "confidential"
  # Not set: the live value stays (ignore_changes below), and the provider
  # reads it back, so the state keeps it as a Residual secret.

  authorization_flow = data.authentik_flow.default_authorization_implicit_consent.id
  # Pinned literal, as in stacks/tripit/authentik.tf: the flow data source for
  # the invalidation flow intermittently resolved null in CI under the
  # provider/server version skew. This is default-provider-invalidation-flow.
  invalidation_flow = "b0a43377-0fa6-45d1-89fc-ed298bb1bb53"

  # The app builds redirect_uri from the host the browser used. tv is the
  # only app host since 2026-10-29 (tv ADR-0053); f1 redirects there
  # (f1-redirect.tf), so a sign-in started on f1 finishes on tv.
  allowed_redirect_uris = [
    {
      matching_mode     = "strict"
      url               = "https://tv.viktorbarzin.me/auth/callback"
      redirect_uri_type = "authorization"
    },
  ]

  # The app reads the ID token once at sign-in and then lives on its own
  # cookie, so nothing here needs to outlast the redirect.
  access_token_validity      = "minutes=5"
  include_claims_in_id_token = true
  signing_key                = data.authentik_certificate_key_pair.signing.id

  property_mappings = [
    data.authentik_property_mapping_provider_scope.openid.id,
    data.authentik_property_mapping_provider_scope.profile.id,
    data.authentik_property_mapping_provider_scope.email.id,
  ]

  # Authentik 2026.x keeps a per-provider list of allowed grant types and
  # creates a new provider with that list empty, which refuses every authorize
  # request ("Invalid grant_type for provider: authorization_code", measured
  # 2026-10-10). Until the 2026.x provider landed this was set through the API
  # by a terraform_data local-exec; the provider now manages it directly.
  grant_types = ["authorization_code"]

  lifecycle {
    ignore_changes = [client_secret]
  }
}

# The client secret, for the tv-members ExternalSecret (bottom of this file).
# Written once; after a rotation in Authentik, bump data_json_wo_version.
resource "vault_kv_secret_v2" "tv_oidc" {
  mount                = "secret"
  name                 = "generated/tv/oidc"
  data_json_wo         = jsonencode({ client_secret = authentik_provider_oauth2.tv.client_secret })
  data_json_wo_version = 1
  disable_read         = true
}

resource "authentik_application" "tv" {
  # Shown on the Authentik sign-in page and in the user's app list. The slug
  # was f1-stream until the tv rename (2026-11-01); app-access-guard.tf and
  # the access-request policy key on it, and both follow it (the policy is
  # named "<slug>-access-request" by modules/authentik/app_signup).
  name               = "TV"
  slug               = "tv"
  protocol_provider  = authentik_provider_oauth2.tv.id
  meta_launch_url    = "https://tv.viktorbarzin.me"
  policy_engine_mode = "any"
}

# Default-deny: without a binding Authentik lets any authenticated user
# through an OAuth2 application, which is what app-access-bindings.tf closed
# for the other OIDC apps on 2026-07-26.
#
resource "authentik_policy_binding" "tv_home_users" {
  target = authentik_application.tv.uuid
  group  = data.authentik_group.home_users.id
  order  = 0
}

resource "authentik_policy_binding" "tv_admins" {
  target = authentik_application.tv.uuid
  group  = data.authentik_group.home_server_admins.id
  order  = 1
}

resource "authentik_policy_binding" "tv_tv_users" {
  target = authentik_application.tv.uuid
  group  = module.tv_users.group_id
  order  = 2
}

# A person who already has an Authentik account outside these groups and
# scans an unpaired TV's QR (tv ADR-0042, decided 2026-10-18). The
# policy lets that account through the authorize step only for a join state
# (`j.<ref>.<random>`, which /join/<ref> sends), after recording an Access
# request on it (modules/authentik/app_signup). The app sees no member group
# in the ID token and sends the person to /join/pending, signed in to
# nothing, until an admin approves. Without this, Authentik showed such a
# person its access-denied page. app-access-guard.tf accepts this binding by
# the policy's name.
resource "authentik_policy_binding" "tv_access_request" {
  target = authentik_application.tv.uuid
  policy = module.tv_users.existing_account_policy_id
  order  = 3
}

# --- Access requests: TV Users through request-mode sign-up -------------------
#
# tv ADR-0042. An unpaired TV shows a QR that starts this application's
# authorize request. A new person signs up with Google on that path without an
# invite code (stacks/authentik/app-signup.tf), gets an account with no group,
# and lands on pending_url. Someone who already has an account takes the
# tv_access_request binding above instead and reaches the same page
# through the app's callback. A Home Server Admin approves in the app, on an
# Admin TV or on /account, and the app adds the person to TV Users with the
# approver token below, which can add users to that one group and nothing
# else. Every other sign-up path still asks for an invite code.

module "tv_users" {
  source = "../../modules/authentik/app_signup"

  app_slug    = authentik_application.tv.slug
  group_name  = "TV Users"
  mode        = "request"
  pending_url = "https://tv.viktorbarzin.me/join/pending"

  # /join/<ref> starts the authorize request with state j.<ref>.<random>.
  existing_account_state_prefix = "j."

  # A TV sign-up with Google, GitHub or Facebook asks for no passkey: the
  # person signs in with the same provider on the next device (tv plan
  # docs/plans/2026-11-29-new-people-sign-up-in-one-choice.md). Email
  # sign-up still makes one.
  social_passkey = "skip"
}

# --- Trials: TV Trial --------------------------------------------------------
#
# tv ADR 2026-11-02-new-households-start-on-a-trial. A household that signs up
# or signs in from a TV's QR is added to TV Trial by the app and its TV pairs
# at once, so it watches while an admin decides. The app treats a TV Trial
# account as a Member only for 3 days from the start and only while no admin
# has denied it; approval moves the account to TV Users. Terraform declares
# the group but not its members: the app adds and removes them with the
# approver token, which gets add and remove on this one group below.

resource "authentik_group" "tv_trial" {
  name = "TV Trial"

  attributes = jsonencode({
    managed_by = "infra/stacks/tv/members.tf"
    purpose    = "tv households on a 3-day trial while their Access request waits"
  })

  lifecycle {
    ignore_changes = [users]
  }
}

resource "authentik_policy_binding" "tv_tv_trial" {
  target = authentik_application.tv.uuid
  group  = authentik_group.tv_trial.id
  order  = 4
}

resource "authentik_rbac_permission_role" "tv_trial_add" {
  role       = module.tv_users.approver_role_id
  permission = "authentik_core.add_user_to_group"
  model      = "authentik_core.group"
  object_id  = authentik_group.tv_trial.id
}

resource "authentik_rbac_permission_role" "tv_trial_remove" {
  role       = module.tv_users.approver_role_id
  permission = "authentik_core.remove_user_from_group"
  model      = "authentik_core.group"
  object_id  = authentik_group.tv_trial.id
}

# --- Membership check: a read-only service account ---------------------------
#
# The app asks Authentik whether a Member is still in Home Users when the site
# loads and when a TV launches (ADR-0021), and unpairs the TVs of anyone who
# has left. Reading users and their groups is all it needs, granted through a
# role on a group of its own so the account holds nothing else.

resource "authentik_rbac_role" "tv_membership_reader" {
  name = "tv membership reader"
}

resource "authentik_rbac_permission_role" "tv_view_user" {
  role       = authentik_rbac_role.tv_membership_reader.id
  permission = "authentik_core.view_user"
}

resource "authentik_rbac_permission_role" "tv_view_group" {
  role       = authentik_rbac_role.tv_membership_reader.id
  permission = "authentik_core.view_group"
}

resource "authentik_group" "tv_membership_readers" {
  name  = "tv membership readers"
  roles = [authentik_rbac_role.tv_membership_reader.id]
}

resource "authentik_user" "tv" {
  username = "svc-tv"
  name     = "tv (membership check)"
  type     = "service_account"
  path     = "goauthentik.io/service-accounts"
  groups   = [authentik_group.tv_membership_readers.id]

  attributes = jsonencode({
    managed_by = "infra/stacks/tv/members.tf"
    purpose    = "tv reads whether a Member is still in Home Users"
  })
}

# authentik_token is unreadable under Authentik 2026.11 with every provider
# release so far (infra#249); modules/authentik/api_token manages it over
# the REST API. The live token, and its key, carry over unchanged.
module "tv_membership_token" {
  source = "../../modules/authentik/api_token"

  identifier = "svc-tv-membership"
  user       = authentik_user.tv.id
  intent     = "api"
  # Non-expiring, like svc-agent's: a token that lapses on a date nobody is
  # watching would quietly turn every check into "Authentik unreachable".
  description = "tv membership check. Rotate: see modules/authentik/api_token."
}

removed {
  from = authentik_token.tv_membership
  lifecycle {
    destroy = false
  }
}

resource "kubernetes_manifest" "tv_members" {
  field_manager {
    force_conflicts = true
  }
  manifest = {
    apiVersion = "external-secrets.io/v1"
    kind       = "ExternalSecret"
    metadata = {
      name      = "tv-members"
      namespace = kubernetes_namespace.tv.metadata[0].name
      annotations = {
        # A new token in Vault makes ESO sync at once.
        "force-sync" = "${module.tv_membership_token.key_version}/${module.tv_users.approver_token_version}"
      }
    }
    spec = {
      refreshInterval = "1h"
      secretStoreRef = {
        name = "vault-kv"
        kind = "ClusterSecretStore"
      }
      target = {
        name = "tv-members"
        template = {
          type          = "Opaque"
          engineVersion = "v2"
          data = {
            oidc_client_secret       = "{{ .oidc_client_secret }}"
            authentik_api_token      = "{{ .authentik_api_token }}"
            authentik_approver_token = "{{ .authentik_approver_token }}"
          }
        }
      }
      data = [
        { secretKey = "oidc_client_secret", remoteRef = { key = vault_kv_secret_v2.tv_oidc.name, property = "client_secret" } },
        { secretKey = "authentik_api_token", remoteRef = { key = module.tv_membership_token.vault_path, property = module.tv_membership_token.vault_field } },
        { secretKey = "authentik_approver_token", remoteRef = { key = module.tv_users.approver_token_vault_path, property = module.tv_users.approver_token_vault_field } },
      ]
    }
  }
}

removed {
  from = kubernetes_secret.tv_members
  lifecycle {
    destroy = false
  }
}
