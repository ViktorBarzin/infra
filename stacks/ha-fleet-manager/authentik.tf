# The Authentik application, groups and tokens of the fleet manager are in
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

# The other fleet admins, by Authentik username. The list lives in Vault, not
# here, because this repo is public and the usernames are people's emails.
# They are not a Secret value, and a for_each cannot take an ephemeral read,
# so kv_field reads just this field (docs/agents/secrets.md).
module "app_admins" {
  source = "../../modules/vault/kv_field"
  path   = "ha-fleet/_app_admins"
  field  = "usernames"
}

data "authentik_user" "fleet_admin" {
  for_each = toset(jsondecode(module.app_admins.value))
  username = each.value
}

locals {
  fleet_admin_pks = concat([data.authentik_user.viktor.id], [for u in data.authentik_user.fleet_admin : u.id])
}
