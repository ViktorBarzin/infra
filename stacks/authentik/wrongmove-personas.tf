# Wrongmove's persona accounts: the test hunters that the quality loop's
# persona rounds sign in as on the live site (realestate-crawler
# docs/quality/README.md, bead wm-quality-persona-accounts). Before the
# cutover of 2026-12-02 the rounds ran against a mock Authentik with the same
# usernames (web/scripts/persona/accounts.ts); these are the real accounts.
#
#   persona-01 .. persona-20  members: Wrongmove Users and Wrongmove Agents.
#   persona-request-test      in no Wrongmove group, for the dry run of the
#                             owner's approval runbook (wm-gateb-approval-runbook).
#
# They are not people. Their Person ids (the hashed_user_id sub the app keys
# a hunter on) go in realestate-crawler web/quality/excluded-persons.json, so
# the survey and the Gate B report leave them out.
#
# Sign-in: by impersonation, `homelab browser as persona-04 --format
# playwright`, which svc-agent may do only for the members of "Agent
# impersonatable" (agent-service-account.tf). Each account also has a random
# password, in Vault secret/wrongmove-personas (one key per username), for a
# client that signs in through the flow itself. The password is in this
# state, as cloud-apps.tf's client secret is.
#
# They live in this stack, not in stacks/real-estate-crawler, because the
# impersonation grant and the "Agent impersonatable" group are here: looking
# the users up from this stack while another stack creates them would fail
# this stack's plan until that other apply had run.
#
# Membership of the Wrongmove groups is set when an account is created and
# is then the app's to change: the owner approves and removes members inside
# the app, which is why module.wrongmove ignores its users group's members
# (stacks/real-estate-crawler). So `groups` is ignored after create, as in
# e2e-persona.tf; "Agent impersonatable" adds itself from the group's side.
#
# Rollback: delete this file and its lines in agent-service-account.tf and
# stacks/vault, then apply. The accounts, their sessions and the Vault entry
# go; the app keeps their rows until a persona reset deletes them.

locals {
  wrongmove_persona_members = [for i in range(1, 21) : format("persona-%02d", i)]
  wrongmove_persona_usernames = concat(
    local.wrongmove_persona_members,
    ["persona-request-test"],
  )
}

# Owned by module.wrongmove in stacks/real-estate-crawler.
data "authentik_group" "wrongmove_users" {
  name          = "Wrongmove Users"
  include_users = false
}

data "authentik_group" "wrongmove_agents" {
  name          = "Wrongmove Agents"
  include_users = false
}

resource "random_password" "wrongmove_persona" {
  for_each = toset(local.wrongmove_persona_usernames)
  length   = 32
  special  = false
}

resource "authentik_user" "wrongmove_persona" {
  for_each = toset(local.wrongmove_persona_usernames)

  username = each.value
  name     = "Wrongmove ${each.value}"
  # example.com is reserved, so no persona can match a person's legacy
  # Wrongmove account. Nobody vouches for it, so the app sees it unverified.
  email    = "${each.value}@example.com"
  type     = "internal"
  path     = "users"
  password = random_password.wrongmove_persona[each.value].result

  groups = contains(local.wrongmove_persona_members, each.value) ? [
    data.authentik_group.wrongmove_users.id,
    data.authentik_group.wrongmove_agents.id,
  ] : []

  attributes = jsonencode({
    managed_by = "infra/stacks/authentik/wrongmove-personas.tf"
    purpose    = "Wrongmove persona round test account; not a person"
  })

  lifecycle {
    ignore_changes = [groups]
  }
}

resource "authentik_rbac_permission_role" "agent_impersonate_wrongmove_persona" {
  for_each   = authentik_user.wrongmove_persona
  role       = authentik_rbac_role.agent_impersonation.id
  permission = "authentik_core.impersonate"
  model      = "authentik_core.user"
  object_id  = each.value.id
}

# CI writes it through the ci policy (stacks/vault/main.tf). Write-only, so
# this resource keeps no copy in state; the passwords stay in state through
# random_password and authentik_user.password, which has no write-only form
# (Residual secrets, ADR-0046). A changed password reaches Vault only when
# data_json_wo_version changes: bump it after tainting a random_password.
resource "vault_kv_secret_v2" "wrongmove_personas" {
  mount = "secret"
  name  = "wrongmove-personas"
  data_json_wo = jsonencode({
    for username in local.wrongmove_persona_usernames :
    username => random_password.wrongmove_persona[username].result
  })
  data_json_wo_version = 1
  disable_read         = true
}
