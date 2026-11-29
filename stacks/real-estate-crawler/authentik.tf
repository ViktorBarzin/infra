# Authentik groups for the new Wrongmove app (TypeScript rebuild on the
# default stack, realestate-crawler docs/plans/2026-11-29-market-launch.md).
#
# This branch merges at cutover. The old app's hand-made OAuth2 provider
# ("Provider for wrongmove", client_id 5AJKRgcd...) and application (slug
# wrongmove) were adopted on 2026-11-14 and are deleted here: the
# tanstack_app module creates its own confidential provider and an
# application with the same slug, so the old ones have to go. Deleting the
# application also deletes its "Wrongmove Users" binding server-side; the
# authentik stack stops managing that binding in the same commit
# (app-access-bindings.tf).
#
# Checked 2026-11-29 before deleting the provider: no OAuth2 provider lists
# it in jwt_federation_providers, and the Google source does not reference
# providers at all. The provider's jwt_federation_sources entry let Google
# tokens be exchanged for this client; no code in realestate-crawler uses
# that exchange. The catch-all provider keeps its own federation entry.
#
# The groups below are standalone until the module call ("wrongmove",
# modules/kubernetes/tanstack_app) lands on this branch. When it does, the
# module creates the same three groups, so that change replaces each resource
# here with its module address:
#   authentik_group.wrongmove_users   -> module.wrongmove.module.signup.authentik_group.users
#   authentik_group.wrongmove_admins  -> module.wrongmove.authentik_group.admins
#   authentik_group.wrongmove_agents  -> module.wrongmove.authentik_group.agents[0]
# and points the import block at the module's users group.

data "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

provider "authentik" {
  url   = "https://authentik.viktorbarzin.me"
  token = data.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
}

locals {
  # Authentik user pk of the app's owner. The only Wrongmove admin until
  # launch: admins approve sign-up requests inside the app.
  wrongmove_owner_pk = 12
}

# The existing members group, made by hand in the Authentik UI. Imported, not
# created, so today's members keep access to the new app.
import {
  to = authentik_group.wrongmove_users
  id = "476c6949-a235-4329-b281-0f8c6f0ba44d"
}

resource "authentik_group" "wrongmove_users" {
  name = "Wrongmove Users"

  # The live group is a child of "Allow Login Users"; the import drops that
  # parent. Its only effect (checked 2026-11-29: one policy binding in all of
  # Authentik names that group) is Vault OIDC login with the default policy
  # (stacks/authentik/vault-authz-binding.tf). People the owner approves into
  # a public app must not get a Vault login. Two of today's four members lose
  # it; the other two keep it through other groups. The module's users group
  # has no parent either, so this is where it would end up anyway.

  lifecycle {
    # Membership is runtime state: the owner approves people in the app. An
    # empty users list here would remove every member on the first apply.
    ignore_changes = [users]
  }
}

# Approve sign-up requests inside the app. Membership is authoritative.
resource "authentik_group" "wrongmove_admins" {
  name  = "Wrongmove Admins"
  users = [local.wrongmove_owner_pk]
}

# Non-human clients: the service accounts that run the e2e checks and the
# persona rounds on the live site.
resource "authentik_group" "wrongmove_agents" {
  name = "Wrongmove Agents"
}

# The new provider sends this mapping for scope `email` in place of
# Authentik's managed scope-email, which sends email_verified false for
# everyone. It sends email_verified true only for an account whose email
# something vouched for: a social source enrolled it, the passkey sign-up
# verified it, or an Operator added it to Cloud Email Vouched (rules in
# stacks/cloud/email_claim.tf, the stack that owns the mapping). Old
# accounts get their data back only on a verified email (wm-legacy-claim).
# The module call passes local.wrongmove_email_scope_mapping_id as
# email_scope_mapping_id.
data "authentik_property_mapping_provider_scope" "email_vouched" {
  name = "cloud: email (verified when vouched for)"
}

locals {
  wrongmove_email_scope_mapping_id = data.authentik_property_mapping_provider_scope.email_vouched.id
}
