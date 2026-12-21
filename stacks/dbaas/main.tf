# =============================================================================
# DBaaS Stack — MySQL + PostgreSQL + pgAdmin
# =============================================================================

variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }
variable "prod" {
  type    = bool
  default = false
}

# Secrets are ephemeral reads, so the state holds none of them (ADR-0046).
# They reach only provisioners; the module's Kubernetes Secrets come from
# Vault through ExternalSecrets (modules/dbaas/external_secrets.tf).
ephemeral "vault_kv_secret_v2" "platform" {
  mount = "secret"
  name  = "platform"
}

# Personal/app-user secrets (forgejo, roundcubemail and freshrss MySQL passwords live here,
# not under secret/platform, to match the "secret/viktor as the go-to personal
# vault" convention documented in .claude/CLAUDE.md).
# secret/viktor holds a null value, and the vault 5.13 ephemeral
# vault_kv_secret_v2 cannot open such a path ("cannot construct attr.Type from
# <nil>"). vault_generic_secret on the data path can; its data_json is the
# secret's data.
ephemeral "vault_generic_secret" "viktor" {
  path = "secret/data/viktor"
}

locals {
  viktor = jsondecode(ephemeral.vault_generic_secret.viktor.data_json)
}

module "dbaas" {
  source                       = "./modules/dbaas"
  prod                         = var.prod
  tls_secret_name              = var.tls_secret_name
  nfs_server                   = var.nfs_server
  dbaas_root_password          = ephemeral.vault_kv_secret_v2.platform.data["dbaas_root_password"]
  mysql_forgejo_password       = local.viktor["mysql_forgejo_password"]
  mysql_roundcubemail_password = local.viktor["mysql_roundcubemail_password"]
  mysql_freshrss_password      = local.viktor["mysql_freshrss_password"]
  pg_ha_london_password        = local.viktor["pg_ha_london_password"]
  pg_inbox_password            = local.viktor["pg_inbox_password"]
  kube_config_path             = var.kube_config_path
  tier                         = local.tiers.cluster
}
