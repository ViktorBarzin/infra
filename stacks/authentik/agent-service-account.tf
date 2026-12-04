# The agent's own Authentik identity, for reaching apps behind forward-auth.
#
# WHY THIS EXISTS. Everything on this estate that matters sits behind the
# Authentik proxy outpost, and until now an agent had no way through it. The
# accounts in Vault do not help: vbarzin@gmail.com's password is correct but
# its only second factor is a WebAuthn passkey with no TOTP and no recovery
# code (checked live 2026-09-19 against default-authentication-flow, which
# answered ak-stage-authenticator-validate offering device_class webauthn and
# nothing else), me@viktorbarzin.me no longer authenticates, and emo's account
# is not ours to drive. A passkey cannot be replayed from a script, so an
# agent debugging f1-stream's /pair or waking the Android emulator was stuck
# asking a person to click.
#
# A service account is the supported answer. authentik's own documentation is
# explicit that user-created service accounts authenticate to FLOWS with an
# app password, while API tokens only reach /api/v3/. Our flow still asks it
# for a second factor, which it answers with TOTP (see "The MFA stage" below).
# The session cookie that falls out is an ordinary
# Authentik session, so the outpost treats this account exactly as it treats a
# person. Nothing here forges a header or steps around the outpost, which is
# what f1-stream audit item 15 closed and what must stay closed.
#
# THE GRANT IS BROAD, DELIBERATELY, AND VIKTOR CHOSE IT (2026-09-19).
# "Home Server Admins" is the unconditional break-glass in
# admin-services-restriction.tf: it is evaluated before the per-host table and
# therefore reaches EVERY forward-auth host, chrome.viktorbarzin.me and its
# live signed-in browser sessions included. The narrower option was a new
# group added to the host table per host, and it was declined because
# f1-stream's /pair checks this exact group name (backend/admin.py:36), so the
# narrow group would have needed an f1-stream code change to widen the pairing
# gate — the wrong thing to widen. The trade recorded: one credential in Vault
# now carries admin reach, so treat its app password as an admin password.
#
# What it does NOT get: the group reads is_superuser=false (checked against
# /api/v3/core/groups/ on 2026-09-19, 3 members), so this account cannot
# administer authentik itself. Its reach is the forward-auth estate, not the
# identity provider.
#
# THE APP PASSWORD IS NOT IN THIS STATE BY DESIGN. The provider generates it
# and `retrieve_key` would put it in the plan output and in state. It is read
# once after apply from /api/v3/core/tokens/<identifier>/view_key/ with the
# existing tf_api_token and written to Vault, which is where the CLI reads it.

data "authentik_group" "home_server_admins" {
  name = "Home Server Admins"
}

resource "authentik_user" "agent" {
  username = "svc-agent"
  name     = "Agent (Claude Code)"
  email    = "svc-agent@viktorbarzin.me"
  type     = "service_account"
  path     = "goauthentik.io/service-accounts"
  groups   = [data.authentik_group.home_server_admins.id]
  roles    = [authentik_rbac_role.agent_impersonation.id]

  attributes = jsonencode({
    # Read by nothing today. Here so whoever finds this account in the UI
    # knows what it is for and who to ask before deleting it.
    managed_by = "infra/stacks/authentik/agent-service-account.tf"
    purpose    = "agent access to apps behind Authentik forward-auth"
  })
}

# authentik_token is unreadable under Authentik 2026.11 with every provider
# release so far (infra#249); modules/authentik/api_token manages it over
# the REST API. The live token, and its key, carry over unchanged.
module "agent_app_password_token" {
  source = "../../modules/authentik/api_token"

  identifier   = "svc-agent-app-password"
  user         = authentik_user.agent.id
  intent       = "app_password"
  retrieve_key = false
  # Non-expiring, like the terraform-infra-stack token beside it. A password
  # that dies on a date nobody is watching turns into an outage during a race
  # weekend, and revoking is a one-line delete here when that is wanted.
  description = "Agent flow login. Rotate: see modules/authentik/api_token."
}

removed {
  from = authentik_token.agent_app_password
  lifecycle {
    destroy = false
  }
}

# --- The MFA stage -------------------------------------------------------------
#
# default-authentication-flow binds default-authentication-mfa-validation at
# order 30 with not_configured_action=configure, so a user holding no
# authenticator is sent to enrol a passkey. svc-agent cannot do that.
#
# svc-agent holds a TOTP device instead, and answers the stage with a code.
# The device is runtime data, like every other user's authenticator, so it is
# not in this file. Its secret is `totp_secret` in Vault secret/authentik-agent,
# beside the app password. `homelab browser --as` reads both. To re-create the
# device, see docs/architecture/authentication.md, "Agent impersonation".
#
# This replaces a policy that was meant to skip the stage for svc-agent by
# name. That policy returned false for svc-agent, as intended, but the flow
# still answered ak-stage-authenticator-webauthn after the password (measured
# 2026-09-22 and again 2026-11-14). svc-agent never finished a flow login
# while it was bound, so removing it changes nothing for any other user, for
# whom it returned true.

# --- Impersonation ---------------------------------------------------------------
#
# Lets an agent see an app as a given user sees it. Viktor decided this in
# docs/plans/2026-09-01-service-identity-and-request-attribution-design.md:
# agents may impersonate any user, with a recorded reason.
#
# POST /api/v3/core/users/<pk>/impersonate/ checks authentik_core.impersonate,
# object-level or global, and finds the target through the user viewset, which
# lists only users the caller may view. So the role holds both, globally.
# Impersonation is session state: it starts only from a signed-in session, never
# from an API token. impersonation_require_reason is on (system-settings.tf), so
# every start writes an impersonation_started event with the reason in it.
#
# What this cannot do: administer authentik. The role grants viewing users and
# impersonating them, and nothing that edits them.
resource "authentik_rbac_role" "agent_impersonation" {
  name = "agent impersonation"
}

# Impersonation is granted per user, for the members of "Agent impersonatable"
# alone (enforced-identity plan, step 7). Until 2026-11-15 the role held
# authentik_core.impersonate globally, so svc-agent could become any of the 25
# users, admins included. Authentik checks the object permission on
# POST /api/v3/core/users/<pk>/impersonate/.
#
# Members: Viktor, whose agents test apps as him; emo, whose Cloud sign-ins
# and apps Viktor's agents set up and test as him (added 2026-11-16); the
# guest account; the Cloud e2e persona (e2e-persona.tf) and Wrongmove's 21
# persona accounts (wrongmove-personas.tf), which are resources in this stack
# and so join by reference, not by the lookup below.
# Only Viktor-tier credentials read svc-agent's login (Vault
# secret/authentik-agent).
locals {
  agent_impersonatable_usernames = ["vbarzin@gmail.com", "emil.barzin@gmail.com", "guest"]
}

data "authentik_user" "agent_impersonatable" {
  for_each = toset(local.agent_impersonatable_usernames)
  username = each.value
}

resource "authentik_group" "agent_impersonatable" {
  name = "Agent impersonatable"
  users = concat(
    [for u in data.authentik_user.agent_impersonatable : u.id],
    [authentik_user.persona.id],
    [for u in authentik_user.wrongmove_persona : u.id],
  )
}

resource "authentik_rbac_permission_role" "agent_impersonate" {
  for_each   = data.authentik_user.agent_impersonatable
  role       = authentik_rbac_role.agent_impersonation.id
  permission = "authentik_core.impersonate"
  model      = "authentik_core.user"
  object_id  = tostring(each.value.pk)
}

resource "authentik_rbac_permission_role" "agent_impersonate_persona" {
  role       = authentik_rbac_role.agent_impersonation.id
  permission = "authentik_core.impersonate"
  model      = "authentik_core.user"
  object_id  = authentik_user.persona.id
}

resource "authentik_rbac_permission_role" "agent_view_user" {
  role       = authentik_rbac_role.agent_impersonation.id
  permission = "authentik_core.view_user"
}
