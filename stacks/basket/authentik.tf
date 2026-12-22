# The Authentik application, groups and tokens for basket are in
# modules/kubernetes/tanstack_app (authentik.tf there). The stack configures
# the provider and looks up the one person seeded into the groups.

ephemeral "vault_kv_secret_v2" "authentik_tf" {
  mount = "secret"
  name  = "authentik"
}

provider "authentik" {
  url   = "https://authentik.viktorbarzin.me"
  token = ephemeral.vault_kv_secret_v2.authentik_tf.data["tf_api_token"]
}

data "authentik_user" "viktor" {
  username = "vbarzin@gmail.com"
}

# The first agent account: Viktor's homelab agents (basket specs/004-explore
# research R9, plan.md "Infra changes"). It is a service account in Basket
# Agents and gets a 15-minute JWT with the client_credentials grant
# (module "app" grant_types), sending its username and the app password
# below. Basket's guide for agents is docs/agents.md in that repo, also
# served at https://basket.viktorbarzin.me/agents.
#
# The group's users attribute is optional and computed in the provider, and
# the module leaves it unset, so this membership does not drift.
resource "authentik_user" "agent" {
  username = "svc-basket-agent"
  name     = "Basket agent (homelab agents)"
  type     = "service_account"
  path     = "goauthentik.io/service-accounts"
  groups   = [module.app.agents_group_id]

  attributes = jsonencode({
    managed_by = "infra stacks/basket"
    purpose    = "Homelab agents read Basket's /api/v1 and /api/mcp"
  })
}

# The app password, written by curl straight to Vault secret/basket-agent,
# field app_password; it is in no state and no commit. The client id is
# basket and the username is svc-basket-agent. Rotate: see
# modules/authentik/api_token.
module "agent_token" {
  source = "../../modules/authentik/api_token"

  identifier  = "svc-basket-agent"
  user        = authentik_user.agent.id
  intent      = "app_password"
  description = "Basket agent: client_credentials password for client basket. Rotate: see modules/authentik/api_token."
  vault_path  = "basket-agent"
  vault_field = "app_password"
}
