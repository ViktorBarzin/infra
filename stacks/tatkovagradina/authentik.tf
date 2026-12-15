# The shop's Authentik application, groups and tokens are in
# modules/kubernetes/tanstack_app (authentik.tf there); Listmonk's OIDC
# application is in listmonk.tf. The stack configures the provider and looks
# up the one person seeded into the groups.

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
