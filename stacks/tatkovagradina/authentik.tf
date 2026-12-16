# The shop's Authentik application, groups and tokens are in
# modules/kubernetes/tanstack_app (authentik.tf there); Listmonk's OIDC
# application is in listmonk.tf. The stack configures the provider and looks
# up the people seeded into the groups: Viktor, and Ivan Petrov, who runs the
# shop with his father (admin since 2026-12-16; his account was made on his
# email and added to Tatkova Gradina Users through the API).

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

data "authentik_user" "ivan" {
  username = "vanka7aflamee@gmail.com"
}

# The shop's mailbox, which Ivan's father signs in with (Sign in with Google).
data "authentik_user" "shop" {
  username = "tatkovabiogradina@gmail.com"
}
