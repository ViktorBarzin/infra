# Cloud's reconciler as an Authentik client (Cloud spec 002-app-sign-in,
# infra items 1 and 2; decision D33 in the cloud repo,
# docs/build/full-migration/decisions.md; build decision BD15).
#
# Each Cloud App that is not internal gets its own Authentik application,
# public OAuth2 client and three groups (`<App> Users`, `Admins`, `Agents`),
# made and kept in step by Cloud's reconciler (the cloud repo's
# src/reconciler/app-sign-in.ts). The reconciler also binds those groups and
# the shared policies cloud-app-join and cloud-app-any-active (app-signup.tf)
# to each application, puts the App's owner in Admins, makes the request
# mode approver and each agent service account with their tokens, and gives
# cloud-inviter's role (cloud-inviter.tf) object rights on each App's groups,
# so the console can add and remove Members as cloud-inviter.
#
# D33: the reconciler holds GLOBAL rights for this. Viktor was offered global
# add rights plus object rights on its own objects only, and declined. The
# role below holds global add, change, delete and view on applications,
# OAuth2 providers, groups, users, tokens, policy bindings and RBAC roles,
# view_token_key, add_user_to_group and remove_user_from_group, and view on
# certificate key pairs, scope mappings, flows and expression policies.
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
#   - add itself to any RBAC role (rbac/api/roles.py add_user needs only
#     change_role) and set any role on any group (core/api/groups.py
#     validate_roles), so it holds every permission any role holds;
#   - with the assign right below, give cloud-inviter's role, or a role it
#     made, any permission, globally, and then join that role. Through
#     enable_group_superuser that reaches the superuser group. So a leaked key
#     is equivalent to an Authentik administrator's;
#   - read the key of every token through its global view_token_key,
#     Terraform's own admin token (secret/authentik tf_api_token) included.
# Mitigations: the key is in Vault secret/cloud/system, which
# only the reconciler reads (stacks/vault cloud_policies.tf), and every call
# the reconciler makes is in Authentik's event log under cloud-reconciler.
# Rotate it as modules/authentik/api_token says (taint
# module.cloud_reconciler_token.terraform_data.token), then bump
# vault_kv_secret_v2.cloud_system's data_json_wo_version (cloud-apps.tf).
#
# Tokens: Authentik 2026.11.1 makes a token through POST /core/tokens/ for
# the caller itself unless the caller is a superuser (core/api/tokens.py,
# TokenViewSet.perform_create), whatever `user` the request names. The
# reconciler is no superuser, so it mints another account's token only with
# POST /core/users/service_account/ (global add_user and add_token), which
# makes the account and an app_password token together.
#
# The key: modules/authentik/api_token writes it to Vault at the module's
# default path, secret/generated/authentik/tokens/cloud-reconciler, field
# key. That module's `vault kv put` replaces a whole path, so it never points
# at cloud/system; cloud-apps.tf merges the key into secret/cloud/system as
# authentik_token, where the reconciler reads it (AUTHENTIK_TOKEN_FILE).

locals {
  cloud_reconciler_username = "cloud-reconciler"

  # Global permissions, as app_label.codename.
  cloud_reconciler_global_permissions = toset(concat(
    flatten([
      for model in [
        "authentik_core.application",
        "authentik_providers_oauth2.oauth2provider",
        "authentik_core.group",
        "authentik_core.user",
        "authentik_core.token",
        "authentik_policies.policybinding",
        "authentik_rbac.role",
        ] : [
        for verb in ["add", "change", "delete", "view"] :
        "${split(".", model)[0]}.${verb}_${split(".", model)[1]}"
      ]
    ]),
    [
      # Reads the request mode approver's key once (plan.md step 3). The
      # service_account endpoint returns the key in its answer, so once the
      # reconciler mints through it this right can go (see above).
      "authentik_core.view_token_key",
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
  cloud_reconciler_role_assign_permissions = toset([
    "assign_role_permissions",
    "unassign_role_permissions",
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

# The roles the reconciler makes itself (each request mode App's approver
# role, which holds object add_user_to_group on that App's Users group) need
# the same right, and they do not exist when this applies. Authentik's
# initial permissions give the reconciler's role these permissions on each
# role it creates, and on no other (rbac/middleware.py,
# InitialPermissionsMiddleware; rbac/permissions.py,
# assign_initial_permissions).
data "authentik_rbac_permission" "cloud_reconciler_role_assign" {
  for_each = local.cloud_reconciler_role_assign_permissions
  codename = each.value
}

resource "authentik_rbac_initial_permissions" "cloud_reconciler_roles" {
  name        = "cloud reconciler: roles it creates"
  role        = authentik_rbac_role.cloud_reconciler.id
  permissions = [for p in sort(tolist(local.cloud_reconciler_role_assign_permissions)) : tonumber(data.authentik_rbac_permission.cloud_reconciler_role_assign[p].id)]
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
  # Default path, generated/authentik/tokens/cloud-reconciler, field key.
  # cloud-apps.tf copies it into secret/cloud/system as authentik_token.
}
