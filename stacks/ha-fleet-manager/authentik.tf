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
data "vault_kv_secret_v2" "app_admins" {
  mount = "secret"
  name  = "ha-fleet/_app_admins"
}

data "authentik_user" "fleet_admin" {
  for_each = toset(nonsensitive(jsondecode(data.vault_kv_secret_v2.app_admins.data["usernames"])))
  username = each.value
}

locals {
  fleet_admin_pks = concat([data.authentik_user.viktor.id], [for u in data.authentik_user.fleet_admin : u.id])
}
