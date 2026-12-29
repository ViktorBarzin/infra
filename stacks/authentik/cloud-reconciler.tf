# Cloud's reconciler as an Authentik client (Cloud spec 002-app-sign-in,
# infra items 1 and 2; decision D33 in the cloud repo,
# docs/build/full-migration/decisions.md; build decision BD15).
#
# Each Cloud App that is not internal gets its own Authentik application,
# public OAuth2 client and three groups (`<App> Users`, `Admins`, `Agents`),
# made and kept in step by Cloud's reconciler (the cloud repo's
# src/reconciler/app-sign-in.ts). The reconciler also binds those groups
# (disabled) and the shared policies cloud-app-vouched, cloud-app-member and,
# on a public App, cloud-app-any-active (disabled) (app-signup.tf) to each
# application under policy_engine_mode "all", gives each App's provider
# Cloud's scope mapping cloud-app-profile (cloud-app-profile.tf) and the
# authorization flow
# cloud-app-authorization (app-signup.tf; Cloud's
# AUTHENTIK_AUTHORIZATION_FLOW), puts the App's owner in Admins, makes each
# agent service account with its token, removes the request mode approver
# an earlier build made (request mode is refused before any call), and gives
# cloud-inviter's role (cloud-inviter.tf) object rights on each App's groups,
# so the console can add and remove Members as cloud-inviter.
#
# D33: the reconciler holds GLOBAL rights for this. Viktor was offered global
# add rights plus object rights on its own objects only, and declined. The
# role below holds global add, change, delete and view on applications,
# OAuth2 providers, groups, users and policy bindings; add and delete on
# tokens; view and delete on RBAC roles; add_user_to_group and
# remove_user_from_group; and view on certificate key pairs, scope
# mappings, flows and expression policies. Each right names the call that
# needs it below; test_cloud_reconciler.py holds the list to exactly that.
#
# Not held, since Cloud makes no call that needs them (review round 2):
# view_token_key, view_token and change_token (agents get their key in the
# answer of POST /core/users/service_account/), and global add_role and
# change_role (Cloud makes no role: request mode stops before any call, see
# docs/build/sign-in-infra.md in the cloud repo; it holds both only on
# cloud-inviter's role, which Authentik's assign endpoint needs, below).
# Without them a leaked key reads no token's key, Terraform's admin token
# (secret/authentik tf_api_token) included, and cannot add itself to any
# RBAC role but cloud-inviter's.
#
# What a leaked key can do (the risk D33 accepts, read from the 2026.11.1
# source on 2026-12-23):
#   - add any account to any group that is not a superuser group, Home Server
#     Admins included, and remove anyone from any group (core/api/groups.py
#     add_user refuses a superuser group without enable_group_superuser);
#   - change any account's name, email, path and attributes, and so vouch
#     for an email (cloud-apps-active-users trusts attributes and paths);
#   - change or delete any application, OAuth2 provider, group or policy
#     binding, the bindings of flows and stages included (for example the
#     deny stage binding in cloud-inviter.tf);
#   - set any role on any group (global change_group; core/api/groups.py
#     validate_roles), its own group included, so it holds every permission
#     any role holds;
#   - with the assign right below, give cloud-inviter's role any permission,
#     globally, and then join cloud-inviter's group. Through
#     enable_group_superuser that reaches the superuser group. So a leaked key
#     is still equivalent to an Authentik administrator's;
#   - make a service account with a token (add_user, add_token) and delete
#     any account or role.
# Mitigations: the key is alone at Vault secret/cloud/reconciler-authentik,
# field token, which no workload policy names (stacks/vault: the reconciler's
# own policy reads cloud/system and cloud/p-*, not this path). Only the
# reconciler's ExternalSecret copies it, into the file AUTHENTIK_TOKEN_FILE
# (stacks/cloud). Every call the reconciler makes is in Authentik's event log
# under cloud-reconciler. Rotate it as modules/authentik/api_token says: first
# delete the token in Authentik (DELETE /api/v3/core/tokens/cloud-reconciler/),
# then taint module.cloud_reconciler_token.terraform_data.token and apply. The
# module PATCHes a token that exists and keeps its key, so a taint alone leaves
# a leaked key valid. The module writes the new key to the same path
# (docs/runbooks/cloud.md, "The reconciler's Authentik key").
#
# Tokens: Authentik 2026.11.1 makes a token through POST /core/tokens/ for
# the caller itself unless the caller is a superuser (core/api/tokens.py,
# TokenViewSet.perform_create), whatever `user` the request names. The
# reconciler is no superuser, so it mints another account's token only with
# POST /core/users/service_account/ (global add_user and add_token), which
# makes the account and an app_password token together.
#
# The key: modules/authentik/api_token writes it to Vault at
# secret/cloud/reconciler-authentik, field token, a path that holds nothing
# else (the module's `vault kv put` replaces a whole path). Never in
# secret/cloud/system (review round 9): the reconciler image of before spec
# 002 reads that whole entry as a vault_kv_secret_v2 data source (Cloud
# modules/app auth.tf, client_vault_name cloud/system), and OpenTofu keeps a
# data source's data in state, so every Project apply, and a rollback to
# that image later, would write this key into p_<project> state in
# cloud_state. secret/cloud/inviter (cloud-inviter.tf) is kept apart for the
# same reason. test_cloud_reconciler.py (KeyPath) holds this.

locals {
  cloud_reconciler_username = "cloud-reconciler"

  # Global permissions, as app_label.codename. The callers are in the cloud
  # repo's src/reconciler/app-sign-in.ts and app-agents.ts, through
  # authentik.ts. A delete needs view too: Authentik finds the object through
  # the view filter first (rbac/filters.py), else it answers 404.
  cloud_reconciler_global_permissions = toset(concat(
    flatten([
      for model in [
        # Each App's application, client, three groups and policy bindings.
        "authentik_core.application",
        "authentik_providers_oauth2.oauth2provider",
        "authentik_core.group",
        "authentik_policies.policybinding",
        # Owners and agents: find, vouch (path, attributes), make, remove.
        "authentik_core.user",
        ] : [
        for verb in ["add", "change", "delete", "view"] :
        "${split(".", model)[0]}.${verb}_${split(".", model)[1]}"
      ]
    ]),
    [
      # POST /core/users/service_account/ checks add_user and add_token
      # (core/api/users.py) and answers the agent's key.
      "authentik_core.add_token",
      # deleteToken: an agent's token, and an earlier build's approver's.
      # Without view_token it reads 404, which Cloud counts as gone; deleting
      # the account takes its tokens with it.
      "authentik_core.delete_token",
      # objectPermissions (GET /rbac/permissions/assigned_by_roles/) lists
      # the roles that hold rights on each App's groups; deleteRole removes
      # an earlier build's approver role.
      "authentik_rbac.view_role",
      "authentik_rbac.delete_role",
      "authentik_core.add_user_to_group",
      "authentik_core.remove_user_from_group",
      # The provider's signing key, scope mappings and flows, and the shared
      # policies it binds, found by name.
      "authentik_crypto.view_certificatekeypair",
      "authentik_providers_oauth2.view_scopemapping",
      "authentik_flows.view_flow",
      "authentik_policies_expression.view_expressionpolicy",
    ],
  ))

  # Assigning and unassigning object permissions on a role
  # (POST /rbac/permissions/assigned_by_roles/<role>/assign/ and PATCH
  # .../unassign/). Authentik checks them on the role object
  # (rbac/api/rbac_assigned_by_roles.py, rbac/decorators.py), so they can be
  # held on one role.
  #
  # add_role and change_role: in 2026.11.1 permission_required
  # (rbac/decorators.py ActionRequirements.authorize) also runs the view's
  # ObjectPermissions.allows_object (rbac/permissions.py), which maps the
  # method to a model right on the same role: POST (assign) needs add_role,
  # PATCH (unassign) change_role, globally or on the object. Without them
  # every assign answered 403 (alert CloudAuthentikCallsRefused,
  # op=permissions.assign, 2026-12-29). Held on cloud-inviter's role only:
  # change_role there also lets a leaked key rename that role or add a user
  # to it (rbac/api/roles.py add_user), which is no more than the assign
  # right below already gives (see the header).
  cloud_reconciler_role_assign_permissions = toset([
    "assign_role_permissions",
    "unassign_role_permissions",
    "add_role",
    "change_role",
  ])
}

resource "authentik_rbac_role" "cloud_reconciler" {
  name = "cloud reconciler"
}

resource "authentik_rbac_permission_role" "cloud_reconciler_global" {
  for_each   = local.cloud_reconciler_global_permissions
  role       = authentik_rbac_role.cloud_reconciler.id
  permission = each.value
}

# Infra item 2 (T031). Authentik limits the assign right to one role, so the
# reconciler holds it on cloud-inviter's role only, as an object permission,
# not globally: it gives that role view_group, add_user_to_group and
# remove_user_from_group on each App's three groups (BD6).
resource "authentik_rbac_permission_role" "cloud_reconciler_assign_to_inviter" {
  for_each   = local.cloud_reconciler_role_assign_permissions
  role       = authentik_rbac_role.cloud_reconciler.id
  permission = "authentik_rbac.${each.value}"
  model      = "authentik_rbac.role"
  object_id  = authentik_rbac_role.cloud_inviter.id
}

resource "authentik_group" "cloud_reconcilers" {
  name  = "cloud reconcilers"
  roles = [authentik_rbac_role.cloud_reconciler.id]
  # Holds only the service account below, which the user resource adds.
  lifecycle {
    ignore_changes = [users]
  }
}

resource "authentik_user" "cloud_reconciler" {
  username = local.cloud_reconciler_username
  name     = "Cloud (each App's sign-in)"
  type     = "service_account"
  path     = "goauthentik.io/service-accounts"
  groups   = [authentik_group.cloud_reconcilers.id]

  attributes = jsonencode({
    managed_by = "infra/stacks/authentik/cloud-reconciler.tf"
    purpose    = "Cloud's reconciler makes and keeps each Cloud App's Authentik application, client, groups, bindings, approver and agents (D33)"
  })
}

# authentik_token is unreadable under Authentik 2026.11 with every provider
# release so far (infra#249); modules/authentik/api_token manages it over
# the REST API.
module "cloud_reconciler_token" {
  source = "../../modules/authentik/api_token"

  identifier = local.cloud_reconciler_username
  user       = authentik_user.cloud_reconciler.id
  intent     = "api"
  # Non-expiring, like cloud-inviter's: a token that lapses on a date nobody
  # watches stops every App's sign-in changes.
  description = "Cloud's reconciler: each App's Authentik objects (D33). Rotate: see modules/authentik/api_token."
  # Its own path, never cloud/system (see the top of this file). Only the
  # reconciler's ExternalSecret reads it (stacks/cloud, AUTHENTIK_TOKEN_FILE).
  vault_path  = "cloud/reconciler-authentik"
  vault_field = "token"
}
