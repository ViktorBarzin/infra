# =============================================================================
# Mailserver Stack — docker-mailserver
# =============================================================================

variable "tls_secret_name" { type = string }
variable "nfs_server" { type = string }
variable "mysql_host" { type = string }
variable "postgresql_host" { type = string }
variable "redis_host" { type = string }

module "mailserver" {
  source          = "./modules/mailserver"
  tls_secret_name = var.tls_secret_name
  nfs_server      = var.nfs_server
  mysql_host      = var.mysql_host
  postgresql_host = var.postgresql_host
  redis_host      = var.redis_host
  tier            = local.tiers.edge
}

# ADR-0046: these Secrets are now written by ExternalSecrets that adopted
# them, and the des_key is a generated secret in Vault. Forget the old
# resources without deleting the live Secrets.
removed {
  from = module.mailserver.kubernetes_secret.opendkim_key
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.mailserver.kubernetes_secret.roundcube_des_key
  lifecycle {
    destroy = false
  }
}

removed {
  from = module.mailserver.random_password.roundcube_des_key
  lifecycle {
    destroy = false
  }
}
