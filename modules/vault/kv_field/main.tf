# One field of a KV v2 secret, read into the state on its own (ADR-0046).
#
# data "vault_kv_secret_v2" saves every key of the path in the state. An
# ephemeral read saves none, but its value cannot go into a for_each or a
# normal argument. When a stack needs one field that is not a Secret value in
# such a place (the k8s_users map in secret/platform, for example), this
# module reads that field with the vault CLI, and the state holds only it.
#
# Use it only for a field that is not a Secret value: the state saves what it
# returns. A Secret value goes through an ExternalSecret or an ephemeral read
# (docs/agents/secrets.md, "Secrets in stacks"). The one exception is a
# Residual secret that the state holds anyway (stacks/backup-mx: cloud-init
# values that OCI returns in the instance's user_data); wrap it in sensitive().

terraform {
  required_providers {
    external = {
      source  = "hashicorp/external"
      version = "~> 2.4"
    }
  }
}

data "external" "field" {
  program = ["bash", "${path.module}/read-field.sh"]
  query = {
    mount = var.mount
    path  = var.path
    field = var.field
  }
}
